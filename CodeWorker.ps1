#requires -Version 5.1
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ConfigPath, [switch]$Once)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'GithubCode.psm1') -Force
Set-CodeConfigPath $ConfigPath
Invoke-CodeWorker -Once:$Once
