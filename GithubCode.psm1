#requires -Version 5.1
Set-StrictMode -Version Latest
$script:CodeConfigPath = Join-Path $env:USERPROFILE '.github-code\config.json'
$script:ClipPasswordFile = $null
$script:ClipKey = $null
$script:ClipMarker = 'CODE1:'
$script:ClipMaxBytes = 1MB
. (Join-Path $PSScriptRoot 'RelayCrypto.ps1')
. (Join-Path $PSScriptRoot 'CodeTransfers.ps1')

function Quote-CodeArgument([string]$Value) {
    '"' + [regex]::Replace([regex]::Replace($Value, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
}
function New-CodeProcess([string]$Executable, [string[]]$Arguments, [string]$Directory, [hashtable]$Environment = @{}) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Executable
    $info.Arguments = ($Arguments | ForEach-Object { Quote-CodeArgument $_ }) -join ' '
    $info.WorkingDirectory = $Directory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($name in $Environment.Keys) { $info.EnvironmentVariables[$name] = [string]$Environment[$name] }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw "Could not start $Executable" }
    [pscustomobject]@{ Process = $process; Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync() }
}
function Stop-CodeProcess($Process) {
    if (-not $Process.HasExited) {
        # Kill only the subprocess tree launched by this worker.
        & "$env:WINDIR\System32\taskkill.exe" /PID $Process.Id /T /F 2>&1 | Out-Null
        $null = $Process.WaitForExit(10000)
    }
}
function Invoke-CodeGit([string]$Repository, [string[]]$Arguments, [string]$InputText = '', [hashtable]$Environment = @{}, [switch]$AllowFailure) {
    $git = (Get-Command git.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $settings = @{ GIT_TERMINAL_PROMPT = '0'; GCM_INTERACTIVE = 'never'; GIT_AUTHOR_NAME = 'Code Relay'; GIT_COMMITTER_NAME = 'Code Relay'; GIT_AUTHOR_EMAIL = 'code-relay@localhost'; GIT_COMMITTER_EMAIL = 'code-relay@localhost' }
    foreach ($key in $Environment.Keys) { $settings[$key] = $Environment[$key] }
    $args = @('-c', "safe.directory=$($Repository.Replace('\','/'))", '-c', 'commit.gpgsign=false', '-C', $Repository) + $Arguments
    $job = New-CodeProcess $git $args $Repository $settings
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($InputText)
        $job.Process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $job.Process.StandardInput.Close()
        if (-not $job.Process.WaitForExit(60000)) { Stop-CodeProcess $job.Process; throw 'Git connection timed out. Check github connectivity and stored credentials.' }
        $output = $job.Out.Result.Trim()
        $errorText = $job.Err.Result.Trim()
        $code = $job.Process.ExitCode
        if ($code -ne 0 -and -not $AllowFailure) { throw "Git failed ($code): $errorText $output" }
        [pscustomobject]@{ ExitCode = $code; Text = $output; ErrorText = $errorText }
    } finally { $job.Process.Dispose() }
}
function Write-CodeJson([string]$Path, $Value) {
    $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) } else { [IO.File]::Move($temp, $Path) }
}
function Get-CodeConfig {
    if (-not (Test-Path -LiteralPath $script:CodeConfigPath)) { throw 'Run .\Setup-Code.ps1 once in your clipboard clone.' }
    $config = Get-Content -LiteralPath $script:CodeConfigPath -Raw | ConvertFrom-Json
    if (-not $config.PSObject.Properties['relayRepository']) { $config | Add-Member NoteProperty relayRepository $PSScriptRoot }
    if ($config.branch -ne 'codex-relay') { throw 'The Code relay must use its separate codex-relay branch.' }
    $script:ClipPasswordFile = $config.passwordFile
    Read-ClipPasswordFile
    return $config
}
function Get-CodeRepository($Config, [string]$Role) {
    $path = Join-Path $Config.stateDirectory "$Role.git"
    if (-not (Test-Path -LiteralPath $path)) {
        $null = [IO.Directory]::CreateDirectory($Config.stateDirectory)
        $null = Invoke-CodeGit $Config.stateDirectory @('clone', '--quiet', '--bare', '--single-branch', '--branch', $Config.branch, $Config.origin, $path)
    }
    return $path
}
function Read-CodeRecord([string]$Repository, [string]$Commit, [string]$File) {
    $exists = Invoke-CodeGit $Repository @('cat-file', '-e', "${Commit}:$File") -AllowFailure
    if ($exists.ExitCode -ne 0) { return $null }
    $payload = (Invoke-CodeGit $Repository @('show', "${Commit}:$File")).Text
    $value = (Unprotect-ClipText $payload) | ConvertFrom-Json
    if ($value.v -ne 1 -or $value.kind -ne $File.Replace('.txt', '')) { throw "Unexpected Code relay record: $File" }
    return $value
}
function Read-CodeSnapshot([string]$Repository, $Config) {
    $ref = 'refs/remotes/origin/' + $Config.branch
    $null = Invoke-CodeGit $Repository @('fetch', '--quiet', 'origin', "refs/heads/$($Config.branch):$ref")
    $parent = (Invoke-CodeGit $Repository @('rev-parse', $ref)).Text
    [pscustomobject]@{ Parent = $parent; Request = (Read-CodeRecord $Repository $parent 'request.txt'); Response = (Read-CodeRecord $Repository $parent 'response.txt'); Worker = (Read-CodeRecord $Repository $parent 'worker.txt') }
}
function Publish-CodeRecords([string]$Repository, $Config, [hashtable]$Records, [scriptblock]$Guard) {
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $snapshot = Read-CodeSnapshot $Repository $Config
        if ($Records.ContainsKey('request.txt') -and $snapshot.Request -and $snapshot.Request.id -eq $Records['request.txt'].id) {
            if ($snapshot.Request.text -cne $Records['request.txt'].text) { throw 'Request ID collision.' }
            return # A previous push succeeded but its acknowledgement was lost.
        }
        if ($Records.ContainsKey('worker.txt') -and $snapshot.Worker -and
            $snapshot.Worker.workerId -ne $Records['worker.txt'].workerId -and $snapshot.Worker.status -ne 'offline' -and
            ([DateTime]::UtcNow - [DateTime]::Parse($snapshot.Worker.seen).ToUniversalTime()).TotalSeconds -lt 180) {
            throw 'Another host has a recent Code worker heartbeat. Only one host should run this relay.'
        }
        if ($Guard) { & $Guard $snapshot }
        $index = Join-Path $Config.stateDirectory ('index-' + [guid]::NewGuid().ToString('N'))
        $environment = @{ GIT_INDEX_FILE = $index }
        try {
            $null = Invoke-CodeGit $Repository @('read-tree', $snapshot.Parent) -Environment $environment
            foreach ($file in $Records.Keys) {
                if ($file -notin @('request.txt', 'response.txt', 'worker.txt')) { throw 'Unexpected relay file.' }
                $json = $Records[$file] | ConvertTo-Json -Compress -Depth 12
                if ([Text.Encoding]::UTF8.GetByteCount($json) -gt $script:ClipMaxBytes) { throw 'Code relay record exceeds 1 MiB.' }
                $payload = Protect-ClipText $json
                $blob = (Invoke-CodeGit $Repository @('hash-object', '-w', '--stdin') -InputText $payload).Text
                $null = Invoke-CodeGit $Repository @('update-index', '--add', '--cacheinfo', "100644,$blob,$file") -Environment $environment
            }
            $tree = (Invoke-CodeGit $Repository @('write-tree') -Environment $environment).Text
            $commit = (Invoke-CodeGit $Repository @('commit-tree', $tree, '-p', $snapshot.Parent, '-m', 'Update encrypted Code relay')).Text
            $push = Invoke-CodeGit $Repository @('push', '--quiet', 'origin', "${commit}:refs/heads/$($Config.branch)") -AllowFailure
            if ($push.ExitCode -eq 0) { return }
            if ($attempt -eq 4) { throw "Could not publish Code relay update: $($push.ErrorText)" }
            Start-Sleep -Milliseconds 250
        } finally { if (Test-Path -LiteralPath $index) { Remove-Item -LiteralPath $index } }
    }
}
function Test-CodeFinished($Snapshot) {
    return ($null -eq $Snapshot.Request -or ($null -ne $Snapshot.Response -and $Snapshot.Response.id -eq $Snapshot.Request.id -and $Snapshot.Response.status -in @('done', 'error')))
}
function AskCode {
    [CmdletBinding(DefaultParameterSetName = 'Text')]
    param(
        [Parameter(Position = 0, ParameterSetName = 'Text')][string]$Text,
        [Parameter(Mandatory, ParameterSetName = 'Clipboard')][switch]$Clipboard,
        [Parameter(Mandatory, ParameterSetName = 'File')][string]$File,
        [switch]$New,
        [switch]$Write
    )
    if ($Clipboard) { $Text = Get-Clipboard -Raw }
    elseif ($PSCmdlet.ParameterSetName -eq 'File') { $Text = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $File).Path) }
    elseif (-not $PSBoundParameters.ContainsKey('Text')) { $Text = Read-Host 'Question (use -Clipboard or -File for multiple lines)' }
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'Question is empty.' }
    if ([Text.Encoding]::UTF8.GetByteCount($Text) -gt 64KB) { throw 'Question exceeds 64 KiB. Send a smaller excerpt.' }
    $config = Get-CodeConfig
    $repository = Get-CodeRepository $config 'client'
    $request = @{ v = 1; kind = 'request'; id = [guid]::NewGuid().ToString('N'); text = $Text; new = [bool]$New; write = [bool]$Write; created = [DateTime]::UtcNow.ToString('o') }
    Publish-CodeRecords $repository $config @{ 'request.txt' = $request } {
        param($snapshot)
        if (-not (Test-CodeFinished $snapshot)) { throw 'A question is already queued or running. Use GetCode before sending another.' }
        if ($Write -and (-not $snapshot.Worker -or -not $snapshot.Worker.PSObject.Properties['capabilities'] -or 'write-v1' -notin $snapshot.Worker.capabilities)) { throw 'Start the updated host worker before sending AskCode -Write.' }
    }
    $mode = if ($Write) { 'Write task' } else { 'Question' }
    Write-Host "$mode sent ($($request.id.Substring(0,8))). Run GetCode to check the answer."
}
function GetCode {
    [CmdletBinding()]
    param([switch]$Wait, [switch]$Copy, [ValidateRange(1,7200)][int]$TimeoutSeconds = 1800)
    $config = Get-CodeConfig
    $repository = Get-CodeRepository $config 'client'
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $previous = ''
    do {
        $snapshot = Read-CodeSnapshot $repository $config
        if ($null -eq $snapshot.Request) { return 'No question has been sent. Use AskCode first.' }
        $response = $snapshot.Response
        if ($null -ne $response -and $response.id -eq $snapshot.Request.id) {
            if ($response.status -eq 'done') { if ($Copy) { Set-Clipboard -Value $response.text }; return $response.text }
            if ($response.status -eq 'error') { return "Codex could not finish: $($response.text)" }
        }
        $recent = $null -ne $snapshot.Worker -and $snapshot.Worker.status -ne 'offline' -and ([DateTime]::UtcNow - [DateTime]::Parse($snapshot.Worker.seen).ToUniversalTime()).TotalSeconds -lt 180
        if (-not $recent) { $message = 'Question pending; no recent worker heartbeat. Check that this computer and Start-CodeWorker are running.' }
        elseif ($null -ne $response -and $response.id -eq $snapshot.Request.id -and $response.status -eq 'working') { $message = 'Codex is still working.' }
        else { $message = 'Question queued; Codex will pick it up shortly.' }
        if (-not $Wait) { return $message }
        if ($message -ne $previous) { Write-Host $message; $previous = $message }
        if ([DateTime]::UtcNow -ge $deadline) { return 'Still pending. Run GetCode again later.' }
        Start-Sleep -Seconds 5
    } while ($true)
}

function Install-GithubCode {
    [CmdletBinding()]
    param([string]$RepositoryPath = $PSScriptRoot, [string]$PasswordFile = "$env:USERPROFILE\.github-clipboard\password.txt",
        [string]$StateDirectory = "$env:USERPROFILE\.github-code", [string]$ProfilePath = $PROFILE.CurrentUserAllHosts,
        [string]$Workspace, [string]$CodexPath)
    $root = (Resolve-Path -LiteralPath $RepositoryPath).Path
    $origin = (Invoke-CodeGit $root @('remote', 'get-url', 'origin')).Text
    if ($origin -match '^https?://[^/]*@') { throw 'Use a remote URL without embedded credentials.' }
    $state = [IO.Path]::GetFullPath($StateDirectory)
    if ($state.StartsWith($root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or $state -eq $root) { throw 'Code state must be outside the Git checkout.' }
    $password = [IO.Path]::GetFullPath($PasswordFile)
    if (-not (Test-Path -LiteralPath $password)) { throw 'Set up the existing shared clipboard password file first.' }
    $path = Join-Path $state 'config.json'
    $config = @{ origin = $origin; branch = 'codex-relay'; relayRepository = $root; stateDirectory = $state; passwordFile = $password; workspace = ''; codexPath = ''; pollSeconds = 10; timeoutSeconds = 1800 }
    if (Test-Path -LiteralPath $path) {
        $existing = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $config.workspace = $existing.workspace; $config.codexPath = $existing.codexPath
    }
    if ($Workspace) { $config.workspace = (Resolve-Path -LiteralPath $Workspace).Path }
    if ($CodexPath) { $config.codexPath = (Resolve-Path -LiteralPath $CodexPath).Path }
    Write-CodeJson $path $config
    $script:CodeConfigPath = $path
    $begin = '# BEGIN Github Code'; $end = '# END Github Code'
    $module = Join-Path $PSScriptRoot 'GithubCode.psm1'
    $gitDirectory = Split-Path (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source
    $block = @($begin, 'if (-not (Get-Command git.exe -ErrorAction SilentlyContinue)) {',
        ("    `$env:Path += ';{0}'" -f $gitDirectory.Replace("'", "''")), '}',
        ("Import-Module '{0}'" -f $module.Replace("'", "''")),
        ("Set-CodeConfigPath '{0}'" -f $path.Replace("'", "''")), $end) -join "`r`n"
    $profile = [IO.Path]::GetFullPath($ProfilePath)
    $contents = if (Test-Path -LiteralPath $profile) { [IO.File]::ReadAllText($profile) } else { '' }
    $a = $contents.IndexOf($begin); $b = $contents.IndexOf($end)
    if ($a -ge 0 -or $b -ge 0) {
        if ($a -lt 0 -or $b -lt $a -or $contents.IndexOf($begin,$a+$begin.Length) -ge 0 -or $contents.IndexOf($end,$b+$end.Length) -ge 0) { throw 'Existing Github Code profile block is incomplete or duplicated.' }
        $contents = $contents.Substring(0,$a) + $block + $contents.Substring($b+$end.Length)
    } else { $contents += "`r`n$block`r`n" }
    $null = [IO.Directory]::CreateDirectory((Split-Path $profile))
    [IO.File]::WriteAllText($profile, $contents, [Text.UTF8Encoding]::new($true))
    Write-Host 'AskCode and GetCode are installed for this session and future PowerShell windows.'
    return $path
}
function Set-CodeConfigPath([string]$Path) { $script:CodeConfigPath = [IO.Path]::GetFullPath($Path) }
function Get-CodeWorker {
    $config = Get-CodeConfig
    $pidPath = Join-Path $config.stateDirectory 'worker-process.json'
    if (-not (Test-Path -LiteralPath $pidPath)) { return $null }
    $record = Get-Content -LiteralPath $pidPath -Raw | ConvertFrom-Json
    $process = Get-Process -Id $record.pid -ErrorAction SilentlyContinue
    if ($process -and $process.StartTime.ToUniversalTime().Ticks.ToString() -eq $record.startTicks) { return $process }
    return $null
}
function Start-CodeWorker {
    [CmdletBinding()]
    param()
    $config = Get-CodeConfig
    if (-not $config.workspace -or -not $config.codexPath) { throw 'Run Setup-Code.ps1 -Worker -Workspace <local repository> on the Codex computer first.' }
    $active = Get-CodeWorker
    if ($active) { Write-Host "Code worker is already running (PID $($active.Id))."; return }
    $stop = Join-Path $config.stateDirectory 'stop-worker'
    if (Test-Path -LiteralPath $stop) { Remove-Item -LiteralPath $stop }
    $args = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'CodeWorker.ps1'), '-ConfigPath', $script:CodeConfigPath)
    $process = Start-Process -FilePath "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -PassThru -ArgumentList (($args | ForEach-Object { Quote-CodeArgument $_ }) -join ' ') `
        -RedirectStandardOutput (Join-Path $config.stateDirectory 'worker-stdout.log') -RedirectStandardError (Join-Path $config.stateDirectory 'worker-stderr.log')
    Write-CodeJson (Join-Path $config.stateDirectory 'worker-process.json') @{ pid = $process.Id; startTicks = $process.StartTime.ToUniversalTime().Ticks.ToString() }
    Write-Host "Code worker started in the background (PID $($process.Id)). Workspace: $($config.workspace)"
}
function Stop-CodeWorker {
    $config = Get-CodeConfig
    [IO.File]::WriteAllText((Join-Path $config.stateDirectory 'stop-worker'), 'stop')
    Write-Host 'Stop requested. The worker will stop its own Codex job and exit.'
}

function New-CodeHeartbeat($State, [string]$Status) {
    @{ v = 1; kind = 'worker'; workerId = $State.workerId; seen = [DateTime]::UtcNow.ToString('o'); status = $Status; capabilities = @('write-v1') }
}
function Start-CodeModel($Config, $State, $Request, [scriptblock]$Progress) {
    $run = Join-Path $Config.stateDirectory ('runs\' + $Request.id)
    $null = [IO.Directory]::CreateDirectory($run)
    $answer = Join-Path $run 'answer.txt'
    $write = Test-CodeWriteRequest $Request
    $sandbox = if ($write) { 'workspace-write' } else { 'read-only' }
    $args = @('exec', '--ignore-user-config', '--sandbox', $sandbox, '-c', 'approval_policy="never"', '-c', 'windows.sandbox="elevated"', '--json', '--color', 'never', '--skip-git-repo-check', '-C', $Config.workspace)
    if ($write) {
        $null = New-CodeWriteContext $Config $run $Progress
        if (-not (Test-CodePathWithin $Config.relayRepository $Config.workspace)) { $args += @('--add-dir', $Config.relayRepository) }
    }
    if ($State.sessionId -and -not $Request.new) { $args += @('resume', $State.sessionId) }
    $args += @('-o', $answer, '-')
    $modeInstructions = if ($write) { @'
This request explicitly enables WRITE mode. Edit files needed for the task inside
the configured workspace and relay repository. Inspect existing edits first and preserve
them. Run relevant tests using project-local caches/output when needed. Do not change
Git branches, commit, push, or edit Git metadata: the host will automatically publish
patches for this request on a new codex/changes-* branch in the clipboard remote.
Only changes inside existing Git projects are packaged; ignored files and loose files
outside Git projects are not included. Do not create extra worktrees or nested repos.
Avoid editing these same files from another session until this request finishes.
Report the files changed, test results, and anything still unresolved. Do not claim a
branch was published: the host will append the actual publication result.
'@ } else { @'
This request is READ-ONLY, including when earlier requests allowed writing. Explain,
inspect code, and suggest commands or patches; do not modify files or publish changes.
'@ }
    $prompt = @"
You are answering a request sent by the user through an encrypted text relay.
The workspace is $($Config.workspace). It may contain multiple separate Git projects.
The relay repository is $($Config.relayRepository). Use this conversation for follow-ups.
$modeInstructions
Do not deploy, contact protected organizational GitLab servers, or application databases.
The protected computer's live files are not available; rely on supplied logs and local files.
Do not open password files, credential stores, SSH private keys, or unrelated personal
files. GeoServer upgrade notes are in upgrade-geoserver-3.0.2/install/upgrade-3.0.2.txt
when the workspace is SMAPS. Check each project's current branch before reasoning about it.
Answer directly and include useful next steps. The user's question follows:

"@ + $Request.text
    $job = New-CodeProcess $Config.codexPath $args $Config.workspace
    $job | Add-Member NoteProperty Run $run
    $job | Add-Member NoteProperty Answer $answer
    $job | Add-Member NoteProperty Started ([DateTime]::UtcNow)
    $job | Add-Member NoteProperty Write $write
    $bytes = [Text.Encoding]::UTF8.GetBytes($prompt)
    $job.Process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $job.Process.StandardInput.Close()
    return $job
}
function Complete-CodeModel($Job, $RequestId, $Config, [scriptblock]$Progress) {
    $stdout = $Job.Out.Result; $stderr = $Job.Err.Result
    [IO.File]::WriteAllText((Join-Path $Job.Run 'events.jsonl'), $stdout, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $Job.Run 'stderr.log'), $stderr, [Text.UTF8Encoding]::new($false))
    $session = ''
    foreach ($line in ($stdout -split "`n")) {
        try { $event = $line | ConvertFrom-Json; if ($event.type -eq 'thread.started') { $session = $event.thread_id } } catch { }
    }
    $status = 'done'
    if ($Job.Process.ExitCode -ne 0) { $status = 'error'; $text = "Codex exited with code $($Job.Process.ExitCode). The worker saved diagnostic logs on the host. Try a new question after checking the host's Codex login/connection." }
    elseif (-not (Test-Path -LiteralPath $Job.Answer)) { $status = 'error'; $text = 'Codex did not produce a final answer. Try the question again.' }
    else { $text = [IO.File]::ReadAllText($Job.Answer); if ([string]::IsNullOrWhiteSpace($text)) { $status = 'error'; $text = 'Codex returned an empty answer.' } }
    if ($text.Length -gt 150000) { $text = $text.Substring(0,150000) + "`n[Answer truncated by relay; ask for a shorter section.]" }
    if ($Job.Write) {
        try { $text += "`n`n" + (Publish-CodeChanges $Config $Job.Run $RequestId $Progress) }
        catch {
            $status = 'error'
            [IO.File]::AppendAllText((Join-Path $Job.Run 'publication-error.log'), ([DateTime]::UtcNow.ToString('o') + ' ' + $_.Exception.Message + "`n"))
            $text += "`n`nThe local edits were preserved, but publishing the transfer branch failed: $($_.Exception.Message) Run Publish-CodeResult -RequestId $RequestId on the host to retry publication without rerunning Codex."
        }
    }
    [pscustomobject]@{ Session = $session; Response = @{ v = 1; kind = 'response'; id = $RequestId; status = $status; text = $text; finished = [DateTime]::UtcNow.ToString('o') } }
}
function Invoke-CodeWorker {
    [CmdletBinding()]
    param([switch]$Once)
    $config = Get-CodeConfig
    if (-not $config.workspace -or -not (Test-Path -LiteralPath $config.codexPath)) { throw 'Worker workspace/Codex executable is not configured.' }
    $null = [IO.Directory]::CreateDirectory($config.stateDirectory)
    $lockPath = Join-Path $config.stateDirectory 'worker.lock'
    try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') } catch { throw 'Another Code worker already owns this state directory.' }
    $statePath = Join-Path $config.stateDirectory 'worker-state.json'
    $state = if (Test-Path -LiteralPath $statePath) { Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } else {
        [pscustomobject]@{ workerId = [guid]::NewGuid().ToString('N'); sessionId = ''; lastHandled = ''; active = $null; pending = $null }
    }
    $job = $null; $repository = $null; $lastBeat = [DateTime]::MinValue; $handled = $false
    $progressClock = [ref]$lastBeat
    $reportProgress = {
        if (([DateTime]::UtcNow - $progressClock.Value).TotalSeconds -ge 45) {
            Publish-CodeRecords $repository $config @{ 'worker.txt' = (New-CodeHeartbeat $state 'working') } $null
            $progressClock.Value = [DateTime]::UtcNow
        }
    }
    try {
        if ($state.active) {
            if ($state.active.pid) {
                $orphan = Get-Process -Id $state.active.pid -ErrorAction SilentlyContinue
                if ($orphan -and $orphan.StartTime.ToUniversalTime().Ticks.ToString() -eq $state.active.startTicks) { Stop-CodeProcess $orphan }
            }
            $state.pending = @{ v = 1; kind = 'response'; id = $state.active.id; status = 'error'; text = 'The host worker restarted while this request was in progress. It was not run again automatically. Send the question again when ready.'; finished = [DateTime]::UtcNow.ToString('o') }
            $state.active = $null
            Write-CodeJson $statePath $state
        }
        while ($true) {
            $stopping = Test-Path -LiteralPath (Join-Path $config.stateDirectory 'stop-worker')
            if ($stopping -and $job) {
                Stop-CodeProcess $job.Process
                $state.pending = @{ v = 1; kind = 'response'; id = $state.active.id; status = 'error'; text = 'The host worker was stopped. Send the question again after it restarts.'; finished = [DateTime]::UtcNow.ToString('o') }
                $job.Process.Dispose(); $job = $null; $state.active = $null
                Write-CodeJson $statePath $state
            }
            try {
                Read-ClipPasswordFile
                if (-not $repository) { $repository = Get-CodeRepository $config 'worker' }
                if ($job -and (([DateTime]::UtcNow - $job.Started).TotalSeconds -gt $config.timeoutSeconds)) {
                    Stop-CodeProcess $job.Process
                    $state.pending = @{ v = 1; kind = 'response'; id = $state.active.id; status = 'error'; text = 'The request exceeded the worker time limit. Try a smaller question.'; finished = [DateTime]::UtcNow.ToString('o') }
                    $job.Process.Dispose(); $job = $null; $state.active = $null
                    Write-CodeJson $statePath $state
                }
                if ($job -and $job.Process.HasExited) {
                    $done = Complete-CodeModel $job $state.active.id $config $reportProgress
                    if ($done.Session -and $done.Response.status -eq 'done') { $state.sessionId = $done.Session }
                    $state.pending = $done.Response
                    $job.Process.Dispose(); $job = $null; $state.active = $null
                    Write-CodeJson $statePath $state
                }
                if ($state.pending) {
                    $replyId = $state.pending.id
                    $delivered = Read-CodeSnapshot $repository $config
                    if (-not ($delivered.Response -and $delivered.Response.id -eq $replyId -and
                        $delivered.Response.status -eq $state.pending.status -and $delivered.Response.text -ceq $state.pending.text)) {
                        Publish-CodeRecords $repository $config @{ 'response.txt' = $state.pending; 'worker.txt' = (New-CodeHeartbeat $state 'ready') } {
                            param($snapshot)
                            if (-not $snapshot.Request -or $snapshot.Request.id -ne $replyId) { throw 'Pending response no longer matches the remote request; inspect the relay state.' }
                        }
                    }
                    $state.lastHandled = $replyId; $state.pending = $null
                    Write-CodeJson $statePath $state
                    $lastBeat = [DateTime]::UtcNow; $handled = $true
                }
                if ($stopping -or ($Once -and $handled)) { break }
                $snapshot = Read-CodeSnapshot $repository $config
                if ($snapshot.Worker -and $snapshot.Worker.workerId -ne $state.workerId -and $snapshot.Worker.status -ne 'offline' -and ([DateTime]::UtcNow - [DateTime]::Parse($snapshot.Worker.seen).ToUniversalTime()).TotalSeconds -lt 180) { throw 'Another host has a recent Code worker heartbeat. Only one host should run this relay.' }
                if (-not $job -and $snapshot.Request -and $snapshot.Request.id -ne $state.lastHandled) {
                    if (Test-CodeFinished $snapshot) { $state.lastHandled = $snapshot.Request.id; Write-CodeJson $statePath $state }
                    else {
                        $request = $snapshot.Request
                        if ($request.id -notmatch '^[a-f0-9]{32}$' -or $request.text -isnot [string] -or [Text.Encoding]::UTF8.GetByteCount($request.text) -gt 64KB -or $request.new -isnot [bool]) { throw 'Invalid request envelope.' }
                        $null = Test-CodeWriteRequest $request
                        $state.lastHandled = $request.id
                        $state.active = [pscustomobject]@{ id = $request.id; pid = 0; startTicks = '' }
                        Write-CodeJson $statePath $state
                        Publish-CodeRecords $repository $config @{ 'response.txt' = @{ v = 1; kind = 'response'; id = $request.id; status = 'working'; text = ''; started = [DateTime]::UtcNow.ToString('o') }; 'worker.txt' = (New-CodeHeartbeat $state 'working') } {
                            param($latest)
                            if (-not $latest.Request -or $latest.Request.id -ne $request.id) { throw 'Request changed before the worker could claim it.' }
                        }
                        try { $job = Start-CodeModel $config $state $request $reportProgress } catch {
                            $state.pending = @{ v = 1; kind = 'response'; id = $request.id; status = 'error'; text = 'The host could not prepare the workspace or start Codex. Check its worker log and Codex installation.'; finished = [DateTime]::UtcNow.ToString('o') }
                            $state.active = $null; Write-CodeJson $statePath $state
                            throw
                        }
                        $state.active.pid = $job.Process.Id; $state.active.startTicks = $job.Process.StartTime.ToUniversalTime().Ticks.ToString()
                        Write-CodeJson $statePath $state
                        $lastBeat = [DateTime]::UtcNow
                    }
                }
                if (([DateTime]::UtcNow - $lastBeat).TotalSeconds -ge 60) {
                    $status = if ($job) { 'working' } else { 'ready' }
                    Publish-CodeRecords $repository $config @{ 'worker.txt' = (New-CodeHeartbeat $state $status) } $null
                    $lastBeat = [DateTime]::UtcNow
                }
                if ($Once -and -not $job -and -not $state.pending -and -not $state.active) { break }
            } catch {
                [IO.File]::AppendAllText((Join-Path $config.stateDirectory 'worker-errors.log'), ([DateTime]::UtcNow.ToString('o') + ' ' + $_.Exception.Message + "`n"))
                if ($state.active -and -not $job -and -not $state.pending) {
                    $state.pending = @{ v = 1; kind = 'response'; id = $state.active.id; status = 'error'; text = 'The worker could not claim or start this request. It was not retried automatically; send it again when the connection is restored.'; finished = [DateTime]::UtcNow.ToString('o') }
                    $state.active = $null
                    Write-CodeJson $statePath $state
                }
                if ($stopping) { break }
                if ($Once) { throw }
            }
            for ($i = 0; $i -lt $config.pollSeconds; $i++) {
                if (Test-Path -LiteralPath (Join-Path $config.stateDirectory 'stop-worker')) { break }
                if ($job -and $job.Process.HasExited) { break }
                Start-Sleep -Seconds 1
            }
        }
    } finally {
        if ($job) { Stop-CodeProcess $job.Process; $job.Process.Dispose() }
        if ($repository) { try { Publish-CodeRecords $repository $config @{ 'worker.txt' = (New-CodeHeartbeat $state 'offline') } $null } catch { } }
        $lock.Dispose()
    }
}
function Publish-CodeResult {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$RequestId)
    $config = Get-CodeConfig
    $state = Get-Content -LiteralPath (Join-Path $config.stateDirectory 'worker-state.json') -Raw | ConvertFrom-Json
    if ($state.active -or $state.pending) { throw 'Wait until the worker finishes its current request before retrying publication.' }
    Publish-CodeChanges $config (Join-Path $config.stateDirectory ('runs\' + $RequestId)) $RequestId $null
}
$ExecutionContext.SessionState.Module.OnRemove = { if ($null -ne $script:ClipKey) { $script:ClipKey.Dispose() } }
Export-ModuleMember -Function AskCode, GetCode, Install-GithubCode, Set-CodeConfigPath, Start-CodeWorker, Stop-CodeWorker, Get-CodeWorker, Invoke-CodeWorker, Publish-CodeResult
