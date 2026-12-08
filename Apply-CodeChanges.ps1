#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Workspace')]
param(
    [Parameter(Mandatory,ParameterSetName='Workspace')][string]$Workspace,
    [Parameter(Mandatory,ParameterSetName='Repository')][string]$RepositoryPath,
    [switch]$Check
)
$ErrorActionPreference = 'Stop'
function Invoke-ApplyGit([string]$Directory, [string[]]$Arguments) {
    $output = & git.exe -C $Directory @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Git failed in ${Directory}: $output" }
    return ($output -join "`n")
}
$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'changes.json') -Raw | ConvertFrom-Json
if ($manifest.version -ne 1) { throw 'Unsupported changes manifest.' }
if ($RepositoryPath -and @($manifest.projects).Count -ne 1) { throw '-RepositoryPath requires a package containing exactly one repository.' }
$root = [IO.Path]::GetFullPath($(if ($RepositoryPath) { $RepositoryPath } else { $Workspace })).TrimEnd('\','/')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('codex-apply-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($temp)
$prepared = @(); $index = 0
try {
    foreach ($entry in $manifest.projects) {
        $target = if ($RepositoryPath) { $root } else { [IO.Path]::GetFullPath((Join-Path $root $entry.repository)) }
        if (-not ($target.Equals($root,[StringComparison]::OrdinalIgnoreCase) -or $target.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase))) { throw 'Repository path is outside the requested destination.' }
        $actualRoot = [IO.Path]::GetFullPath((Invoke-ApplyGit $target @('rev-parse','--show-toplevel'))).TrimEnd('\','/')
        if (-not $actualRoot.Equals($target,[StringComparison]::OrdinalIgnoreCase)) { throw "Destination is not a repository root: $target" }
        $patch = Join-Path $temp ('change-' + (++$index) + '.patch')
        $joined = [IO.File]::Create($patch)
        try {
            foreach ($part in $entry.parts) {
                if ([IO.Path]::GetFileName($part.file) -cne $part.file) { throw 'Invalid patch part filename.' }
                $partPath = Join-Path $PSScriptRoot $part.file
                if ((Get-FileHash -LiteralPath $partPath -Algorithm SHA256).Hash -cne $part.sha256) { throw "Patch checksum mismatch: $($part.file)" }
                $inputFile = [IO.File]::OpenRead($partPath)
                try { $inputFile.CopyTo($joined) } finally { $inputFile.Dispose() }
            }
        } finally { $joined.Dispose() }
        $null = Invoke-ApplyGit $target @('apply','--check','--whitespace=nowarn',$patch)
        $prepared += @{ target=$target; patch=$patch; repository=$entry.repository }
        Write-Host "Checked: $($entry.repository)"
    }
    if ($Check) { Write-Host 'All patches apply. No files changed.'; return }
    foreach ($entry in $prepared) {
        $null = Invoke-ApplyGit $entry.target @('apply','--whitespace=nowarn',$entry.patch)
        Write-Host "Applied: $($entry.repository). Review git diff and commit on your selected branch."
    }
} finally {
    # Delete only files this invocation created; never remove destination files.
    foreach ($item in (Get-ChildItem -LiteralPath $temp -File)) { Remove-Item -LiteralPath $item.FullName }
    Remove-Item -LiteralPath $temp
}
