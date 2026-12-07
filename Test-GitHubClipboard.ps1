#requires -Version 5.1
[CmdletBinding()]
param([Parameter(DontShow)][switch]$IsolatedProcess)

# Test repositories, passwords, and mocked clipboard functions must not replace
# the caller's live clipboard configuration, including after a failed test.
if (-not $IsolatedProcess) {
    Write-Host 'Running local clipboard tests in a separate PowerShell process.'
    & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File $PSCommandPath -IsolatedProcess
    if ($LASTEXITCODE -ne 0) { throw "Local clipboard tests failed (exit code $LASTEXITCODE). Your current clipboard session has not been changed." }
    return
}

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
Initialize-GithubClipboard -RepositoryPath $first
Assert-Throws { SendClipGithub -Text 'synthetic' } 'Set-GithubClipboardKey' 'Key must be configured'
Set-GithubClipboardKey -Passphrase $key
Assert-Throws { GetClipGithub -AsText } 'Git failed' 'No payload before first send'
Assert-Throws { SendClipGithub -Text '   ' } 'empty' 'Empty clipboard rejected'
Assert-Throws { SendClipGithub -Text ('x' * (1MB + 1)) } 'limit' 'Oversized payload rejected'

$original = 'Unicode: ' + [char]0x96EA + [char]0x00E9 + "`r`nsecond line`ntrailing spaces  `r`n"
SendClipGithub -Text $original
Assert-Equal $original (GetClipGithub -AsText) 'Multiline Unicode round trip'
$stored = [IO.File]::ReadAllText((Join-Path $first 'clipboard.txt'))
Assert-Equal $true ($stored.StartsWith('PSENC1:') -and -not $stored.Contains('second line')) 'Only encrypted text stored'

Initialize-GithubClipboard -RepositoryPath $second
Assert-Equal $original (GetClipGithub -AsText) 'Second clone receives first send'
SendClipGithub -Text 'Synthetic reply from second clone'
Initialize-GithubClipboard -RepositoryPath $first
Assert-Equal 'Synthetic reply from second clone' (GetClipGithub -AsText) 'Reverse direction round trip'
SendClipGithub -Text 'Synthetic follow-up from first clone'

$wrongKey = ConvertTo-SecureString 'A deliberately different test passphrase' -AsPlainText -Force
Set-GithubClipboardKey -Passphrase $wrongKey
Assert-Throws { GetClipGithub -AsText } 'Integrity check failed' 'Wrong key rejected'
Set-GithubClipboardKey -Passphrase $key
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
Assert-Throws { SendClipGithub -Text 'Must not send' } 'uncommitted' 'Dirty clone protected'
# Exact synthetic file created immediately above; no recursive cleanup.
[IO.File]::Delete($dirtyFile)

$null = Invoke-TestGit $first @('remote', 'set-url', '--push', 'origin', (Join-Path $testRoot 'missing-remote.git'))
Assert-Throws { SendClipGithub -Text 'Synthetic pending message' } 'Send did not complete' 'Push failure reported'
Assert-Equal '1' (Invoke-TestGit $first @('rev-list', '--count', 'origin/main..HEAD')) 'Failed send preserves local commit'
Assert-Throws { SendClipGithub -Text 'Must not overwrite pending send' } 'unpublished' 'Pending commit protected'
Initialize-GithubClipboard -RepositoryPath $second
Assert-Equal 'Synthetic follow-up from first clone' (GetClipGithub -AsText) 'Failed push does not change remote message'
$null = Invoke-TestGit $first @('config', '--unset-all', 'remote.origin.pushurl')
$null = Invoke-TestGit $first @('push', 'origin', 'main')
Assert-Equal 'Synthetic pending message' (GetClipGithub -AsText) 'Normal retry delivers pending message'

# Exercise the no-argument commands with module-local fake clipboard functions.
# The actual Windows clipboard remains untouched.
& $module {
    $script:FakeClipboard = "Synthetic clipboard input`r`nwith trailing newline`r`n"
    function script:Get-Clipboard { param([switch]$Raw, $ErrorAction); return $script:FakeClipboard }
    function script:Set-Clipboard { param([string]$Value, $ErrorAction); $script:FakeClipboard = $Value }
}
SendClipGithub
& $module { $script:FakeClipboard = 'Synthetic previous clipboard contents' }
$clipboardReceived = GetClipGithub
Assert-Equal "Synthetic clipboard input`r`nwith trailing newline`r`n" $clipboardReceived 'No-argument send reads clipboard'
Assert-Equal $clipboardReceived (& $module { $script:FakeClipboard }) 'No-argument receive sets clipboard'
Set-GithubClipboardKey -Passphrase $wrongKey
Assert-Throws { GetClipGithub } 'Integrity check failed' 'Failed receive rejects wrong key before copying'
Assert-Equal $clipboardReceived (& $module { $script:FakeClipboard }) 'Failed receive preserves clipboard'

$profileFolder = Join-Path $testRoot 'profiles'
$null = [IO.Directory]::CreateDirectory($profileFolder)
$testProfile = Join-Path $profileFolder 'profile.ps1'
$testPassword = Join-Path $testRoot 'local-settings\password.txt'
$profilePrefix = '$global:ClipboardTestExistingProfile = ''preserved''' + "`r`n"
[IO.File]::WriteAllText($testProfile, $profilePrefix, (New-Object Text.UTF8Encoding($true)))
$null = Install-GithubClipboard -RepositoryPath $second -PasswordFile $testPassword -ProfilePath $testProfile
Assert-Equal '' ([IO.File]::ReadAllText($testPassword)) 'Setup creates an empty password file'
Assert-Throws { SendClipGithub -Text 'Do not send with an empty key' } 'nonempty, single-line' 'Empty password file does not reuse the session key'
$savedSecret = 'Synthetic persistent passphrase ' + [char]0x96EA
[IO.File]::WriteAllText($testPassword, $savedSecret + "`r`n", (New-Object Text.UTF8Encoding($true)))
SendClipGithub -Text 'Synthetic persistent-key message'
$null = Install-GithubClipboard -RepositoryPath $second -PasswordFile $testPassword -ProfilePath $testProfile
$profileContents = [IO.File]::ReadAllText($testProfile)
Assert-Equal 1 ([regex]::Matches($profileContents, '# BEGIN Github clipboard').Count) 'Repeated setup keeps one profile block'
Assert-Equal $true ($profileContents.StartsWith($profilePrefix)) 'Existing profile content preserved'
Assert-Equal $false ($profileContents.Contains($savedSecret)) 'Profile contains only the password path'
Assert-Equal $savedSecret ([IO.File]::ReadAllText($testPassword).TrimEnd([char[]]"`r`n")) 'Repeated setup preserves the password'
Assert-Equal 'SendClipGithub' (Get-Command SendClipGithub).Name 'Send command uses preferred casing'
Assert-Equal 'GetClipGithub' (Get-Command GetClipGithub).Name 'Receive command uses preferred casing'

$startupTest = Join-Path $testRoot 'startup-test.ps1'
[IO.File]::WriteAllText($startupTest, ". `$args[0]`r`nGetClipGithub -AsText`r`n", (New-Object Text.UTF8Encoding($false)))
$startupText = & powershell.exe -NoProfile -File $startupTest $testProfile
if ($LASTEXITCODE -ne 0) { throw 'Fresh PowerShell profile test failed' }
Assert-Equal 'Synthetic persistent-key message' $startupText 'Fresh PowerShell session loads the saved key and commands'

[IO.File]::WriteAllText($testPassword, 'Synthetic changed persistent passphrase', (New-Object Text.UTF8Encoding($false)))
SendClipGithub -Text 'Synthetic message after a password edit'
$startupText = & powershell.exe -NoProfile -File $startupTest $testProfile
if ($LASTEXITCODE -ne 0) { throw 'Fresh PowerShell changed-key test failed' }
Assert-Equal 'Synthetic message after a password edit' $startupText 'Password edits apply without reopening the sending session'
Assert-Equal '' (Invoke-TestGit $second @('status', '--porcelain')) 'Persistent password never dirties the Git clone'
Assert-Throws { Install-GithubClipboard -RepositoryPath $second -PasswordFile (Join-Path $second 'password.txt') -ProfilePath $testProfile } 'outside the Git repository' 'Password cannot be installed inside the clone'

Write-Host "All tests passed. Synthetic test repositories retained at: $testRoot"
