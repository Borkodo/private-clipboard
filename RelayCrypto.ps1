# Shared authenticated text encryption; dot-sourced into separate module scopes.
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
