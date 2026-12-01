#requires -Version 5.1
Set-StrictMode -Version Latest

$script:ClipRepository = $null
$script:ClipBranch = 'main'
$script:ClipKey = $null
$script:ClipPasswordFile = $null
$script:ClipMarker = 'PSENC1:'
$script:ClipMaxBytes = 1MB

function Invoke-ClipGit {
    param([string]$Path, [string[]]$GitArguments)
    # Windows PowerShell wraps native stderr in ErrorRecord objects even on success.
    $ErrorActionPreference = 'Continue'
    $output = @(& git --no-pager -C $Path @GitArguments 2>&1)
    $exitCode = $LASTEXITCODE
    $message = ($output | ForEach-Object { $_.ToString() }) -join "`n"
    if ($exitCode -ne 0) { throw "Git failed ($exitCode): $message" }
    return $message
}

function Initialize-GithubClipboard {
    [CmdletBinding()]
    param(
        [string]$RepositoryPath = $PSScriptRoot,
        [string]$Branch = 'main',
        [string]$PasswordFile,
        [switch]$Quiet
    )
    $null = Get-Command git -ErrorAction Stop
    $resolved = (Resolve-Path -LiteralPath $RepositoryPath -ErrorAction Stop).ProviderPath
    $top = Invoke-ClipGit $resolved @('rev-parse', '--show-toplevel')
    if ([IO.Path]::GetFullPath($top).TrimEnd('\', '/') -ne $resolved.TrimEnd('\', '/')) {
        throw 'RepositoryPath must be the root of the dedicated clipboard clone.'
    }
    $null = Invoke-ClipGit $resolved @('check-ref-format', '--branch', $Branch)
    $null = Invoke-ClipGit $resolved @('remote', 'get-url', 'origin')
    $script:ClipRepository = $resolved
    $script:ClipBranch = $Branch
    $script:ClipPasswordFile = if ([string]::IsNullOrWhiteSpace($PasswordFile)) { $null } else {
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PasswordFile)
    }
    if (-not $Quiet) { Write-Host "Clipboard repository ready: $resolved ($Branch)" }
}

function Set-GithubClipboardKey {
    [CmdletBinding(DefaultParameterSetName = 'Prompt')]
    param(
        [Parameter(ParameterSetName = 'Prompt')]
        [Security.SecureString]$Passphrase,
        [Parameter(Mandatory, ParameterSetName = 'Existing')]
        [switch]$UseExistingPasteKey
    )
    if ($UseExistingPasteKey) {
        $existing = Get-Variable PasteKey -Scope Global -ErrorAction SilentlyContinue
        if ($null -eq $existing -or [string]::IsNullOrEmpty([string]$existing.Value)) {
            throw 'No existing global PasteKey was found. Run Set-GithubClipboardKey to enter a passphrase.'
        }
        $Passphrase = ConvertTo-SecureString -String ([string]$existing.Value) -AsPlainText -Force
    } elseif ($null -eq $Passphrase) {
        $Passphrase = Read-Host 'Shared clipboard encryption passphrase (same on both computers)' -AsSecureString
    }
    if ($Passphrase.Length -eq 0) { throw 'The encryption passphrase must not be empty.' }
    $script:ClipPasswordFile = $null
    if ($null -ne $script:ClipKey) { $script:ClipKey.Dispose() }
    $script:ClipKey = $Passphrase.Copy()
    Write-Host 'Encryption key set for this PowerShell session.'
}

function Install-GithubClipboard {
    [CmdletBinding()]
    param(
        [string]$RepositoryPath = $PSScriptRoot,
        [string]$Branch = 'main',
        [string]$PasswordFile = (Join-Path $env:USERPROFILE '.github-clipboard\password.txt'),
        [string]$ProfilePath = $PROFILE.CurrentUserAllHosts
    )
    $resolved = (Resolve-Path -LiteralPath $RepositoryPath -ErrorAction Stop).ProviderPath
    $passwordPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PasswordFile)
    $profilePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ProfilePath)
    $repositoryPrefix = $resolved.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if ($passwordPath -eq $resolved -or $passwordPath.StartsWith($repositoryPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The password file must be outside the Git repository.'
    }
    if ($passwordPath -eq $profilePath) { throw 'The password and profile files must have different paths.' }
    Initialize-GithubClipboard -RepositoryPath $resolved -Branch $Branch -PasswordFile $passwordPath -Quiet
    $gitDirectory = Split-Path -Parent (Get-Command git -CommandType Application -ErrorAction Stop).Source
    $modulePath = Join-Path $PSScriptRoot 'GitHubClipboard.psm1'
    $beginMarker = '# BEGIN Github clipboard'
    $endMarker = '# END Github clipboard'
    $block = @(
        $beginMarker
        'if (-not (Get-Command git -ErrorAction SilentlyContinue)) {'
        ('    $env:Path += '';{0}''' -f $gitDirectory.Replace("'", "''"))
        '}'
        ("Import-Module '{0}'" -f $modulePath.Replace("'", "''"))
        ("Initialize-GithubClipboard -RepositoryPath '{0}' -Branch '{1}' -PasswordFile '{2}' -Quiet" -f
            $resolved.Replace("'", "''"), $Branch.Replace("'", "''"), $passwordPath.Replace("'", "''"))
        $endMarker
    ) -join "`r`n"
    $contents = if (Test-Path -LiteralPath $profilePath) { [IO.File]::ReadAllText($profilePath) } else { '' }
    $begin = $contents.IndexOf($beginMarker, [StringComparison]::Ordinal)
    $end = $contents.IndexOf($endMarker, [StringComparison]::Ordinal)
    if ($begin -ge 0 -or $end -ge 0) {
        if ($begin -lt 0 -or $end -lt $begin -or
            $contents.IndexOf($beginMarker, $begin + $beginMarker.Length, [StringComparison]::Ordinal) -ge 0 -or
            $contents.IndexOf($endMarker, $end + $endMarker.Length, [StringComparison]::Ordinal) -ge 0) {
            throw 'The existing Github clipboard profile block is incomplete or duplicated. Review it before installing.'
        }
        $contents = $contents.Substring(0, $begin) + $block + $contents.Substring($end + $endMarker.Length)
    } else {
        if ($contents.Length -gt 0 -and -not $contents.EndsWith("`n")) { $contents += "`r`n" }
        $contents += "`r`n" + $block + "`r`n"
    }
    $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $passwordPath))
    $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $profilePath))
    if (-not (Test-Path -LiteralPath $passwordPath)) {
        [IO.File]::WriteAllText($passwordPath, '', (New-Object Text.UTF8Encoding($false)))
    }
    # A BOM preserves non-ASCII paths when Windows PowerShell 5.1 reads the profile.
    [IO.File]::WriteAllText($profilePath, $contents, (New-Object Text.UTF8Encoding($true)))
    Write-Host "Commands installed for this session and future PowerShell windows."
    Write-Host "Plaintext password file: $passwordPath"
    Write-Host 'Save the same password on both computers. Changes apply on the next send or receive.'
    return [PSCustomObject]@{ PasswordFile = $passwordPath; ProfilePath = $profilePath; RepositoryPath = $resolved }
}

function Read-ClipPasswordFile {
    if (-not (Test-Path -LiteralPath $script:ClipPasswordFile -PathType Leaf)) {
        throw "Password file is missing: $($script:ClipPasswordFile)"
    }
    $plain = [IO.File]::ReadAllText($script:ClipPasswordFile).TrimEnd([char[]]"`r`n")
    if ([string]::IsNullOrWhiteSpace($plain) -or $plain.Contains("`r") -or $plain.Contains("`n")) {
        throw "Save a nonempty, single-line password in $($script:ClipPasswordFile)"
    }
    $replacement = ConvertTo-SecureString -String $plain -AsPlainText -Force
    if ($null -ne $script:ClipKey) { $script:ClipKey.Dispose() }
    $script:ClipKey = $replacement
}

function Assert-ClipReady {
    if ($null -eq $script:ClipRepository) { throw 'Run Initialize-GithubClipboard first.' }
    if ($null -ne $script:ClipPasswordFile) { Read-ClipPasswordFile }
    if ($null -eq $script:ClipKey) { throw 'Run Set-GithubClipboardKey first.' }
}

function Get-ClipPassphrase {
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($script:ClipKey)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function New-ClipRandomBytes {
    param([int]$Count)
    $bytes = New-Object byte[] $Count
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ,$bytes
}

function Get-ClipDerivedKeys {
    param([string]$Passphrase, [byte[]]$Salt)
    # Same KDF and authenticated-encryption construction as the existing clipboard helpers.
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes(
        $Passphrase, $Salt, 200000, [Security.Cryptography.HashAlgorithmName]::SHA256)
    try { $bytes = $kdf.GetBytes(64) } finally { $kdf.Dispose() }
    return @{ Encryption = [byte[]]$bytes[0..31]; Authentication = [byte[]]$bytes[32..63] }
}

function Get-ClipTag {
    param([byte[]]$Key, [byte[]]$Salt, [byte[]]$IV, [byte[]]$Ciphertext)
    $iterations = [BitConverter]::GetBytes([uint32]200000)
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($iterations) }
    [byte[]]$data = [Text.Encoding]::ASCII.GetBytes('v1') + $Salt + $IV + $iterations + $Ciphertext
    $hmac = New-Object Security.Cryptography.HMACSHA256(, $Key)
    try { return ,$hmac.ComputeHash($data) } finally { $hmac.Dispose() }
}

function Protect-ClipText {
    param([string]$Text)
    $salt = New-ClipRandomBytes 16
    $iv = New-ClipRandomBytes 16
    $keys = Get-ClipDerivedKeys (Get-ClipPassphrase) $salt
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        $aes.Key = $keys.Encryption; $aes.IV = $iv
        $encryptor = $aes.CreateEncryptor()
        try {
            $plain = [Text.Encoding]::UTF8.GetBytes($Text)
            $cipher = $encryptor.TransformFinalBlock($plain, 0, $plain.Length)
        } finally { $encryptor.Dispose() }
    } finally { $aes.Dispose() }
    $tag = Get-ClipTag $keys.Authentication $salt $iv $cipher
    $json = @{
        v = 1; i = 200000
        s = [Convert]::ToBase64String($salt)
        n = [Convert]::ToBase64String($iv)
        c = [Convert]::ToBase64String($cipher)
        t = [Convert]::ToBase64String($tag)
    } | ConvertTo-Json -Compress
    return $script:ClipMarker + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
}

function Unprotect-ClipText {
    param([string]$Payload)
    if ($Payload.Length -gt 2MB -or -not $Payload.StartsWith($script:ClipMarker)) {
        throw 'The remote clipboard file is not a supported encrypted payload.'
    }
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Payload.Substring($script:ClipMarker.Length)))
    $data = $json | ConvertFrom-Json -ErrorAction Stop
    if ($data.v -ne 1 -or $data.i -ne 200000) { throw 'Unsupported encryption version or KDF parameters.' }
    [byte[]]$salt = [Convert]::FromBase64String($data.s)
    [byte[]]$iv = [Convert]::FromBase64String($data.n)
    [byte[]]$cipher = [Convert]::FromBase64String($data.c)
    [byte[]]$tag = [Convert]::FromBase64String($data.t)
    if ($salt.Length -ne 16 -or $iv.Length -ne 16 -or $tag.Length -ne 32 -or
        $cipher.Length -eq 0 -or $cipher.Length % 16 -ne 0 -or $cipher.Length -gt ($script:ClipMaxBytes + 16)) {
        throw 'Invalid encrypted payload dimensions.'
    }
    $keys = Get-ClipDerivedKeys (Get-ClipPassphrase) $salt
    $expected = Get-ClipTag $keys.Authentication $salt $iv $cipher
    $difference = 0
    for ($index = 0; $index -lt $tag.Length; $index++) {
        $difference = $difference -bor ($tag[$index] -bxor $expected[$index])
    }
    if ($difference -ne 0) { throw 'Integrity check failed: the passphrase is different or the payload was changed.' }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'
        $aes.Key = $keys.Encryption; $aes.IV = $iv
        $decryptor = $aes.CreateDecryptor()
        try { $plain = $decryptor.TransformFinalBlock($cipher, 0, $cipher.Length) }
        finally { $decryptor.Dispose() }
    } finally { $aes.Dispose() }
    return [Text.Encoding]::UTF8.GetString($plain)
}

function Update-ClipRemote {
    $refspec = 'refs/heads/{0}:refs/remotes/origin/{0}' -f $script:ClipBranch
    $null = Invoke-ClipGit $script:ClipRepository @('fetch', '--quiet', 'origin', $refspec)
}

function SendClipGithub {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text)
    Assert-ClipReady
    if (-not $PSBoundParameters.ContainsKey('Text')) { $Text = Get-Clipboard -Raw -ErrorAction Stop }
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'Clipboard/text is empty.' }
    if ([Text.Encoding]::UTF8.GetByteCount($Text) -gt $script:ClipMaxBytes) { throw 'Text exceeds the 1 MiB limit.' }
    $branch = Invoke-ClipGit $script:ClipRepository @('branch', '--show-current')
    if ($branch -ne $script:ClipBranch) { throw "Switch the clipboard clone to '$($script:ClipBranch)' first." }
    $status = Invoke-ClipGit $script:ClipRepository @('status', '--porcelain', '--untracked-files=all')
    if (-not [string]::IsNullOrWhiteSpace($status)) { throw 'The clipboard clone has uncommitted files. Commit or move them before sending.' }
    Update-ClipRemote
    $remoteRef = 'origin/' + $script:ClipBranch
    $ahead = Invoke-ClipGit $script:ClipRepository @('rev-list', '--count', ($remoteRef + '..HEAD'))
    if ([int]$ahead -gt 0) { throw 'The clipboard clone has unpublished commits. Resolve/push those before sending again; no force-push is performed.' }
    $null = Invoke-ClipGit $script:ClipRepository @('merge', '--ff-only', '--no-edit', $remoteRef)
    $destination = Join-Path $script:ClipRepository 'clipboard.txt'
    if (Test-Path -LiteralPath $destination) {
        $item = Get-Item -LiteralPath $destination -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'clipboard.txt must be a regular file.'
        }
    }
    $payload = Protect-ClipText $Text
    [IO.File]::WriteAllText($destination, $payload, (New-Object Text.UTF8Encoding($false)))
    $null = Invoke-ClipGit $script:ClipRepository @('add', '--', 'clipboard.txt')
    $null = Invoke-ClipGit $script:ClipRepository @(
        '-c', 'user.name=Clipboard Relay', '-c', 'user.email=clipboard@localhost',
        '-c', 'commit.gpgsign=false', 'commit', '--quiet', '--only', '-m', 'Update encrypted clipboard', '--', 'clipboard.txt')
    try {
        $null = Invoke-ClipGit $script:ClipRepository @('push', '--quiet', 'origin', ('HEAD:refs/heads/' + $script:ClipBranch))
    } catch {
        throw "Send did not complete. The encrypted commit remains locally; no force-push was attempted. $($_.Exception.Message)"
    }
    Write-Host 'Encrypted clipboard sent to GitHub.'
}

function GetClipGithub {
    [CmdletBinding()]
    param([switch]$AsText)
    Assert-ClipReady
    Update-ClipRemote
    $reference = 'origin/{0}:clipboard.txt' -f $script:ClipBranch
    $payload = Invoke-ClipGit $script:ClipRepository @('show', $reference)
    $text = Unprotect-ClipText $payload
    if (-not $AsText) { Set-Clipboard -Value $text -ErrorAction Stop }
    return $text
}

$ExecutionContext.SessionState.Module.OnRemove = {
    if ($null -ne $script:ClipKey) { $script:ClipKey.Dispose() }
}

Export-ModuleMember -Function Initialize-GithubClipboard, Set-GithubClipboardKey, Install-GithubClipboard, SendClipGithub, GetClipGithub
