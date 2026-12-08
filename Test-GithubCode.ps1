#requires -Version 5.1
[CmdletBinding()]
param([Parameter(DontShow)][switch]$IsolatedProcess)

# Tests replace module configuration and input functions. Keep those changes in a
# child process even when this script fails or is run from an interactive window.
if (-not $IsolatedProcess) {
    Write-Host 'Running local tests in a separate PowerShell process. These do not test the live github/Codex connection.'
    & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File $PSCommandPath -IsolatedProcess
    if ($LASTEXITCODE -ne 0) { throw "Local relay tests failed (exit code $LASTEXITCODE). Your current AskCode/GetCode session has not been changed." }
    return
}

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'GithubCode.psm1') -Force
$module = Get-Module GithubCode
function Check([bool]$Value, [string]$Name) { if (-not $Value) { throw "FAILED: $Name" }; Write-Host "PASS: $Name" }
function Reject([scriptblock]$Action, [string]$Pattern, [string]$Name) {
    $caught = $false
    try { & $Action | Out-Null } catch { $caught = $_.Exception.Message -match $Pattern; if (-not $caught) { throw } }
    Check $caught $Name
}
function TestGit([string]$Directory, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $result = @(& git.exe -C $Directory @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Test Git failed: $result" }
    return (($result | ForEach-Object { $_.ToString() }) -join "`n").Trim()
}
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('code relay tests ' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($testRoot)
$hub = Join-Path $testRoot 'hub.git'; $bootstrap = Join-Path $testRoot 'bootstrap'
$null = TestGit $testRoot @('init', '--bare', '--initial-branch=codex-relay', $hub)
$null = TestGit $testRoot @('clone', '--quiet', $hub, $bootstrap)
[IO.File]::WriteAllText((Join-Path $bootstrap 'README.txt'), 'Synthetic relay tests only.')
$null = TestGit $bootstrap @('add', 'README.txt')
$null = TestGit $bootstrap @('-c','user.name=Test','-c','user.email=test@example.invalid','-c','commit.gpgsign=false','commit','-qm','Initialize')
$null = TestGit $bootstrap @('push','--quiet','origin','codex-relay')
$password = Join-Path $testRoot 'password.txt'
$secret = 'Synthetic relay password ' + [char]0x96EA
[IO.File]::WriteAllText($password, $secret, [Text.UTF8Encoding]::new($false))
$clientState = Join-Path $testRoot 'client state'; $workerState = Join-Path $testRoot 'worker state'
$profile = Join-Path $testRoot 'profiles\client.ps1'
$client = Install-GithubCode -RepositoryPath $bootstrap -PasswordFile $password -StateDirectory $clientState -ProfilePath $profile
$null = Install-GithubCode -RepositoryPath $bootstrap -PasswordFile $password -StateDirectory $clientState -ProfilePath $profile
Check (([regex]::Matches([IO.File]::ReadAllText($profile), '# BEGIN Github Code')).Count -eq 1) 'Profile setup is idempotent'
Check (-not ([IO.File]::ReadAllText($profile).Contains($secret))) 'Profile stores no password'

$fake = Join-Path $testRoot 'Fake Codex.exe'
Add-Type -OutputAssembly $fake -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Threading;
public class FakeCodex {
  public static int Main(string[] args) {
    Console.InputEncoding = new UTF8Encoding(false);
    Console.OutputEncoding = new UTF8Encoding(false);
    string prompt = Console.In.ReadToEnd();
    string output = args[Array.IndexOf(args, "-o") + 1];
    int resume = Array.IndexOf(args, "resume");
    string session = resume < 0 ? Guid.NewGuid().ToString() : args[resume + 1];
    string root = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(output), "..", ".."));
    File.AppendAllText(Path.Combine(root, "fake-invocations.txt"), session + "|" + String.Join("|", args) + "\n");
    Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + session + "\"}");
    if (prompt.Contains("SIMULATE_FAILURE")) { Console.Error.WriteLine("Synthetic failure"); return 7; }
    if (prompt.Contains("SIMULATE_TIMEOUT")) Thread.Sleep(6000);
    else if (prompt.Contains("SIMULATE_SLOW")) Thread.Sleep(3000);
    if (prompt.Contains("SIMULATE_WRITE")) File.WriteAllText(Path.Combine(Environment.CurrentDirectory, "generated.txt"), "Write mode verified", new UTF8Encoding(false));
    string question = prompt.Substring(prompt.IndexOf("The user's question follows:") + "The user's question follows:".Length).TrimStart('\r','\n');
    File.WriteAllText(output, "fake-answer:" + question, new UTF8Encoding(false));
    Console.WriteLine("{\"type\":\"turn.completed\"}");
    return 0;
  }
}
'@
$worker = Install-GithubCode -RepositoryPath $bootstrap -PasswordFile $password -StateDirectory $workerState -ProfilePath (Join-Path $testRoot 'profiles\worker.ps1') -Workspace $bootstrap -CodexPath $fake
$cfg = Get-Content $worker -Raw | ConvertFrom-Json
$cfg.pollSeconds = 1; $cfg.timeoutSeconds = 30
& $module { param($path,$value) Write-CodeJson $path $value } $worker $cfg
Set-CodeConfigPath $client
function Snapshot {
    & $module { $c=Get-CodeConfig; Read-CodeSnapshot (Get-CodeRepository $c 'client') $c }
}
function WorkerJob {
    & $module { param($path,$scriptPath,$directory) New-CodeProcess "$PSHOME\powershell.exe" @('-NoProfile','-File',$scriptPath,'-ConfigPath',$path,'-Once') $directory } $worker (Join-Path $PSScriptRoot 'CodeWorker.ps1') $testRoot
}
function FinishJob($Job) {
    try {
        if (-not $Job.Process.WaitForExit(120000)) { & $module { param($p) Stop-CodeProcess $p } $Job.Process; throw 'Test worker timed out.' }
        if ($Job.Process.ExitCode -ne 0) { throw "Worker failed: $($Job.Err.Result) $($Job.Out.Result)" }
    } finally { $Job.Process.Dispose() }
}
function RunWorker { $job=WorkerJob; FinishJob $job }
function Invocations { if (Test-Path "$workerState\fake-invocations.txt") { return @(Get-Content "$workerState\fake-invocations.txt").Count }; return 0 }
Check ((GetCode) -like 'No question*') 'Empty relay is clear'
Reject { AskCode -Write 'Not supported by old host yet' } 'updated host worker' 'Write mode requires a capable worker'
$question = 'SIMULATE_SLOW literal $() "quotes" \slashes ' + [char]0x96EA + "`r`nsecond line"
AskCode $question
$request = (Snapshot).Request
Check ((GetCode) -like '*no recent worker heartbeat*') 'Queued request reports unavailable worker'
Reject { AskCode 'Do not overwrite this request' } 'already queued' 'Second question cannot overwrite pending work'
Check ((Snapshot).Request.id -eq $request.id) 'Pending request ID preserved'
$job = WorkerJob
$working = $false
for ($i=0; $i -lt 20; $i++) { if ((GetCode) -eq 'Codex is still working.') { $working=$true; break }; Start-Sleep -Milliseconds 250 }
Check $working 'GetCode reports active work'
FinishJob $job
Check ((GetCode) -ceq ('fake-answer:'+$question)) 'Literal multiline Unicode travels through stdin and reply'
Check ((Invocations) -eq 1) 'One request executes once'
$argsLine = Get-Content "$workerState\fake-invocations.txt" -Raw
Check ($argsLine.Contains('--sandbox|read-only') -and $argsLine.Contains('--ignore-user-config') -and $argsLine.Contains('approval_policy="never"') -and $argsLine.Contains('windows.sandbox="elevated"')) 'Read-only, Windows sandbox, and unattended settings reach the executable intact'
$raw = TestGit $clientState @('--git-dir', (Join-Path $clientState 'client.git'), 'show', 'refs/remotes/origin/codex-relay:request.txt')
Check ($raw.StartsWith('CODE1:') -and -not $raw.Contains('SIMULATE_SLOW')) 'Remote request text is encrypted'
$session = (Get-Content "$workerState\worker-state.json" -Raw | ConvertFrom-Json).sessionId
RunWorker
Check ((Invocations) -eq 1) 'Restart does not rerun a completed request'

& $module {
    $script:FakeClipboard = 'clipboard question'
    function script:Get-Clipboard { param([switch]$Raw); $script:FakeClipboard }
    function script:Set-Clipboard { param([string]$Value); $script:FakeClipboard = $Value }
    function script:Read-Host { param([string]$Prompt); 'keyboard question' }
}
AskCode
RunWorker
Check ((GetCode) -ceq 'fake-answer:keyboard question') 'No-argument AskCode reads keyboard prompt'
Check ((Get-Content "$workerState\worker-state.json" -Raw | ConvertFrom-Json).sessionId -eq $session) 'Follow-up resumes explicit relay session'
AskCode -Clipboard -New
RunWorker
Check ((GetCode) -ceq 'fake-answer:clipboard question') 'Optional clipboard input works without changing the clipboard relay'
Check ((Get-Content "$workerState\worker-state.json" -Raw | ConvertFrom-Json).sessionId -ne $session) '-New creates a separate session'
$null = GetCode -Copy
Check ((& $module { $script:FakeClipboard }) -ceq 'fake-answer:clipboard question') 'Explicit -Copy copies only the final answer'
$file = Join-Path $testRoot 'question.txt'
[IO.File]::WriteAllText($file, 'file question')
AskCode -File $file
RunWorker
Check ((GetCode) -ceq 'fake-answer:file question') 'Text file input works'
[IO.File]::WriteAllText($password, 'Wrong synthetic key')
Reject { GetCode } 'Integrity check failed' 'Wrong encryption password is rejected'
[IO.File]::WriteAllText($password, $secret, [Text.UTF8Encoding]::new($false))

AskCode 'SIMULATE_FAILURE'
RunWorker
Check ((GetCode) -like '*code 7*') 'Codex failure is terminal and visible'
AskCode 'SIMULATE_TIMEOUT'
$cfg.timeoutSeconds = 2
& $module { param($path,$value) Write-CodeJson $path $value } $worker $cfg
RunWorker
Check ((GetCode) -like '*time limit*') 'Timed-out Codex process is stopped and reported'
$cfg.timeoutSeconds = 30
& $module { param($path,$value) Write-CodeJson $path $value } $worker $cfg
AskCode 'Interrupted request'
$request = (Snapshot).Request
$state = Get-Content "$workerState\worker-state.json" -Raw | ConvertFrom-Json
$state.active = [pscustomobject]@{ id=$request.id; pid=0; startTicks='' }; $state.lastHandled=$request.id
& $module { param($path,$value) Write-CodeJson $path $value } "$workerState\worker-state.json" $state
$before = Invocations
RunWorker
Check ((GetCode) -like '*restarted*') 'Interrupted request gets an explicit error after restart'
Check ((Invocations) -eq $before) 'Interrupted request is not automatically executed twice'

# Simulate a successful reply push followed by a crash before checkpoint cleanup.
$delivered = (Snapshot).Response
AskCode 'Question after delivered reply'
$state = Get-Content "$workerState\worker-state.json" -Raw | ConvertFrom-Json
$state.pending = $delivered
& $module { param($path,$value) Write-CodeJson $path $value } "$workerState\worker-state.json" $state
RunWorker
Check ((Invocations) -eq $before) 'Already delivered pending reply is acknowledged without another run'
RunWorker
Check ((GetCode) -ceq 'fake-answer:Question after delivered reply') 'New request survives completed-reply recovery'

# Force another publisher to move the remote between snapshot and push.
& $module {
    $config=Get-CodeConfig; $repo=Get-CodeRepository $config 'client'; $other=Get-CodeRepository $config 'contender'
    $script:Injected=$false
    $req=@{v=1;kind='request';id=[guid]::NewGuid().ToString('N');text='race request';new=$false;created=[DateTime]::UtcNow.ToString('o')}
    Publish-CodeRecords $repo $config @{'request.txt'=$req} {
        param($snapshot)
        if (-not $script:Injected) {
            $script:Injected=$true
            Publish-CodeRecords $other $config @{'worker.txt'=@{v=1;kind='worker';workerId='synthetic-racer';status='offline';seen=[DateTime]::UtcNow.ToString('o')}} $null
        }
    }
    $snapshot=Read-CodeSnapshot $repo $config
    if ($snapshot.Request.text -ne 'race request' -or $snapshot.Worker.workerId -ne 'synthetic-racer') { throw 'Concurrent update was lost.' }
}
Write-Host 'PASS: rejected non-fast-forward push retries without losing concurrent record'
RunWorker
Check ((GetCode) -ceq 'fake-answer:race request') 'Request remains executable after push race'
AskCode -Write -New 'SIMULATE_WRITE'
Check ((Snapshot).Request.write -eq $true) 'Write authorization is explicit in request envelope'
RunWorker
Check ((GetCode) -like '*Published changes: codex/changes-*') 'Write request edits and publishes a transfer branch'
Check ([IO.File]::ReadAllText((Join-Path $bootstrap 'generated.txt')) -eq 'Write mode verified') 'Write request changes project file'
$lastInvocation = Get-Content "$workerState\fake-invocations.txt" | Select-Object -Last 1
Check ($lastInvocation.Contains('--sandbox|workspace-write') -and $lastInvocation.Contains('--skip-git-repo-check')) 'Write mode uses workspace-write and supports a non-Git workspace root'
AskCode 'Read-only follow-up'
RunWorker
$lastInvocation = Get-Content "$workerState\fake-invocations.txt" | Select-Object -Last 1
Check ($lastInvocation.Contains('--sandbox|read-only')) 'Follow-up without -Write returns to read-only'
Reject { & $module { Test-CodeWriteRequest ([pscustomobject]@{write='true'}) } } 'Invalid request write' 'String write flags cannot grant write mode'
Write-Host "All Code relay tests passed. Synthetic data retained at $testRoot"
