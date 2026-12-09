#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Destination = (Join-Path $PSScriptRoot 'geoserver-3.0.2-offline'),
    [switch]$AssembleOnly
)
$ErrorActionPreference = 'Stop'
$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'transfer-manifest.json') -Raw | ConvertFrom-Json
if ($manifest.version -ne 1 -or $manifest.archive -ne 'geoserver-3.0.2-offline.zip') { throw 'Unsupported transfer manifest.' }
$zipPath = Join-Path $PSScriptRoot $manifest.archive
if (Test-Path -LiteralPath $zipPath) {
    if ((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash -ine $manifest.sha256) { throw 'An existing ZIP has a different checksum. Move it aside before retrying.' }
    Write-Host 'Existing ZIP checksum verified.'
} else {
    $partial = $zipPath + '.assembling'
    $outputFile = [IO.File]::Create($partial)
    try {
        foreach ($part in $manifest.parts) {
            if ([IO.Path]::GetFileName($part.file) -cne $part.file) { throw 'Invalid part filename.' }
            $path = Join-Path $PSScriptRoot $part.file
            if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $part.sha256) { throw "Checksum mismatch: $($part.file)" }
            $inputFile = [IO.File]::OpenRead($path)
            try { $inputFile.CopyTo($outputFile) } finally { $inputFile.Dispose() }
            Write-Host "Joined $($part.file)"
        }
    } finally { $outputFile.Dispose() }
    if ((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -ine $manifest.sha256) { throw 'Combined ZIP checksum does not match.' }
    [IO.File]::Move($partial,$zipPath)
}
Write-Host "Verified ZIP: $zipPath"
if ($AssembleOnly) { return }
$destinationPath = [IO.Path]::GetFullPath($Destination)
if (Test-Path -LiteralPath $destinationPath) {
    if (@(Get-ChildItem -LiteralPath $destinationPath -Force).Count) { throw 'Choose a new or empty extraction directory.' }
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::ExtractToDirectory($zipPath,$destinationPath)
Write-Host "Extracted: $destinationPath"
Write-Host 'Run Build-Offline.ps1 in that folder with -ProjectRoot <your upgraded checkout> -JavaHome <your JDK 21 folder>.'
