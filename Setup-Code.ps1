#requires -Version 5.1
[CmdletBinding()]
param([switch]$Worker, [string]$Workspace)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'GithubCode.psm1') -Force -Global
$options = @{}
if ($Worker) {
    if (-not $Workspace) { throw 'Specify -Workspace <local repository> when installing the worker.' }
    $options.Workspace = $Workspace
    $options.CodexPath = (Get-Command codex.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}
$null = Install-GithubCode @options
if ($Worker) { Start-CodeWorker }
