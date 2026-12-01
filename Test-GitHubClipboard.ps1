#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'GitHubClipboard.psm1') -Force

function Invoke-TestGit([string]$Path, [string[]]$GitArguments) {
    $ErrorActionPreference = 'Continue'
    $output = @(& git -C $Path @GitArguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "Test Git failed: $output" }
    return ($output | ForEach-Object { $_.ToString() }) -join "`n"
}
function Assert-Equal($Expected, $Actual, [string]$Name) {
    if ($Expected -cne $Actual) { throw "FAILED: $Name" }
    Write-Host "PASS: $Name"
}
function Assert-Throws([scriptblock]$Action, [string]$Pattern, [string]$Name) {
    $caught = $false
    try { & $Action | Out-Null } catch {
        $caught = $true
        if ($_.Exception.Message -notmatch $Pattern) { throw "Unexpected failure in ${Name}: $($_.Exception.Message)" }
    }
    if (-not $caught) { throw "FAILED: $Name did not reject the operation" }
    Write-Host "PASS: $Name"
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('github-clipboard-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $testRoot
$hub = Join-Path $testRoot 'hub.git'
$first = Join-Path $testRoot 'first'
$second = Join-Path $testRoot 'second'
$null = Invoke-TestGit $testRoot @('init', '--bare', '--initial-branch=main', $hub)
$null = Invoke-TestGit $testRoot @('clone', $hub, $first)
[IO.File]::WriteAllText((Join-Path $first 'README.md'), 'Synthetic test repository.')
$null = Invoke-TestGit $first @('add', 'README.md')
$null = Invoke-TestGit $first @('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '-m', 'Initialize test')
$null = Invoke-TestGit $first @('push', 'origin', 'main')
$null = Invoke-TestGit $testRoot @('clone', $hub, $second)
$key = ConvertTo-SecureString 'Synthetic test passphrase only; never use for real data' -AsPlainText -Force
Initialize-GitHubClipboard -RepositoryPath $first
Assert-Throws { SendClipGitHub -Text 'synthetic' } 'Set-GitHubClipboardKey' 'Key must be configured'
Set-GitHubClipboardKey -Passphrase $key
Assert-Throws { GetClipGitHub -AsText } 'Git failed' 'No payload before first send'
Assert-Throws { SendClipGitHub -Text '   ' } 'empty' 'Empty clipboard rejected'
Assert-Throws { SendClipGitHub -Text ('x' * (1MB + 1)) } 'limit' 'Oversized payload rejected'

$original = 'Unicode: ' + [char]0x96EA + [char]0x00E9 + "`r`nsecond line`ntrailing spaces  `r`n"
SendClipGitHub -Text $original
Assert-Equal $original (GetClipGitHub -AsText) 'Multiline Unicode round trip'
$stored = [IO.File]::ReadAllText((Join-Path $first 'clipboard.txt'))
Assert-Equal $true ($stored.StartsWith('PSENC1:') -and -not $stored.Contains('second line')) 'Only encrypted text stored'

Initialize-GitHubClipboard -RepositoryPath $second
Assert-Equal $original (GetClipGitHub -AsText) 'Second clone receives first send'
SendClipGitHub -Text 'Synthetic reply from second clone'
Initialize-GitHubClipboard -RepositoryPath $first
Assert-Equal 'Synthetic reply from second clone' (GetClipGitHub -AsText) 'Reverse direction round trip'
SendClipGitHub -Text 'Synthetic follow-up from first clone'

$wrongKey = ConvertTo-SecureString 'A deliberately different test passphrase' -AsPlainText -Force
Set-GitHubClipboardKey -Passphrase $wrongKey
Assert-Throws { GetClipGitHub -AsText } 'Integrity check failed' 'Wrong key rejected'
Set-GitHubClipboardKey -Passphrase $key
$module = Get-Module GitHubClipboard
& $module {
    $valid = Protect-ClipText 'Synthetic tamper check'
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($valid.Substring($script:ClipMarker.Length))) | ConvertFrom-Json
    $tag = [Convert]::FromBase64String($json.t)
    $tag[0] = $tag[0] -bxor 1
    $json.t = [Convert]::ToBase64String($tag)
    $bad = $script:ClipMarker + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($json | ConvertTo-Json -Compress)))
    $rejected = $false
    try { $null = Unprotect-ClipText $bad } catch {
        if ($_.Exception.Message -notmatch 'Integrity check failed') { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'FAILED: tampered data accepted' }
}
Write-Host 'PASS: Tampered payload rejected'

$dirtyFile = Join-Path $first 'local-note.txt'
[IO.File]::WriteAllText($dirtyFile, 'Synthetic uncommitted file')
Assert-Throws { SendClipGitHub -Text 'Must not send' } 'uncommitted' 'Dirty clone protected'
# Exact synthetic file created immediately above; no recursive cleanup.
[IO.File]::Delete($dirtyFile)

$null = Invoke-TestGit $first @('remote', 'set-url', '--push', 'origin', (Join-Path $testRoot 'missing-remote.git'))
Assert-Throws { SendClipGitHub -Text 'Synthetic pending message' } 'Send did not complete' 'Push failure reported'
Assert-Equal '1' (Invoke-TestGit $first @('rev-list', '--count', 'origin/main..HEAD')) 'Failed send preserves local commit'
Assert-Throws { SendClipGitHub -Text 'Must not overwrite pending send' } 'unpublished' 'Pending commit protected'
Initialize-GitHubClipboard -RepositoryPath $second
Assert-Equal 'Synthetic follow-up from first clone' (GetClipGitHub -AsText) 'Failed push does not change remote message'
$null = Invoke-TestGit $first @('config', '--unset-all', 'remote.origin.pushurl')
$null = Invoke-TestGit $first @('push', 'origin', 'main')
Assert-Equal 'Synthetic pending message' (GetClipGitHub -AsText) 'Normal retry delivers pending message'

# Exercise the no-argument commands with module-local fake clipboard functions.
# The actual Windows clipboard remains untouched.
& $module {
    $script:FakeClipboard = "Synthetic clipboard input`r`nwith trailing newline`r`n"
    function script:Get-Clipboard { param([switch]$Raw, $ErrorAction); return $script:FakeClipboard }
    function script:Set-Clipboard { param([string]$Value, $ErrorAction); $script:FakeClipboard = $Value }
}
SendClipGitHub
& $module { $script:FakeClipboard = 'Synthetic previous clipboard contents' }
$clipboardReceived = GetClipGitHub
Assert-Equal "Synthetic clipboard input`r`nwith trailing newline`r`n" $clipboardReceived 'No-argument send reads clipboard'
Assert-Equal $clipboardReceived (& $module { $script:FakeClipboard }) 'No-argument receive sets clipboard'
Set-GitHubClipboardKey -Passphrase $wrongKey
Assert-Throws { GetClipGitHub } 'Integrity check failed' 'Failed receive rejects wrong key before copying'
Assert-Equal $clipboardReceived (& $module { $script:FakeClipboard }) 'Failed receive preserves clipboard'

Write-Host "All tests passed. Synthetic test repositories retained at: $testRoot"
