#requires -Version 5.1
[CmdletBinding()]
param([switch]$NoEdit)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'GitHubClipboard.psm1') -Force -Global
$installation = Install-GithubClipboard
if (-not $NoEdit) {
    # Interactive setup: the user edits only the local plaintext password file.
    & notepad.exe $installation.PasswordFile
}
