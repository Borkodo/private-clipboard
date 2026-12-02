#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$TargetRepo = (Get-Location).Path,
    [string]$ExpectedBranch = 'geoserver-oauth',
    [ValidateSet('auto', 'main', 'release35')][string]$Variant = 'auto',
    [switch]$Apply,
    [switch]$Continue,
    [switch]$Abort
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (@($Apply, $Continue, $Abort | Where-Object { $_ }).Count -gt 1) { throw 'Choose only one of -Apply, -Continue or -Abort.' }
$repo = (Resolve-Path -LiteralPath $TargetRepo).Path.TrimEnd('\', '/')
function Git([string[]]$Arguments, [switch]$AllowFailure) {
    $ErrorActionPreference = 'Continue'
    $output = @(& git.exe -C $repo @Arguments 2>&1)
    $script:GitExit = $LASTEXITCODE
    $message = ($output | ForEach-Object { $_.ToString() }) -join "`n"
    if ($script:GitExit -ne 0 -and -not $AllowFailure) { throw "git $($Arguments -join ' ') failed:`n$message" }
    return $message.Trim()
}
$top = [IO.Path]::GetFullPath((Git @('rev-parse', '--show-toplevel'))).TrimEnd('\', '/')
if ($top -ne $repo) { throw "TargetRepo must be the repository root: $top" }
$branch = Git @('branch', '--show-current')
if (-not $branch -or $branch -ne $ExpectedBranch) {
    throw "Current branch is '$branch'; expected '$ExpectedBranch'. Switch to the intended backup branch first. Use -ExpectedBranch only if its actual name differs."
}
$statePath = Git @('rev-parse', '--git-path', 'geoserver-upgrade-transfer.json')
if (-not [IO.Path]::IsPathRooted($statePath)) { $statePath = Join-Path $repo $statePath }
$manifest = Get-Content -LiteralPath "$PSScriptRoot\manifest.json" -Raw | ConvertFrom-Json

function Assert-LegacyConfig {
    $security = Join-Path $repo 'data\security\config.xml'
    [xml]$config = Get-Content -LiteralPath $security -Raw
    if ($config.SelectNodes("//filter[normalize-space(text())='gx']").Count -gt 0) {
        throw 'This backup still uses gx in its security chains. Resolve that authentication migration before importing; no settings have been disabled.'
    }
    if (-not (Test-Path "$repo\data\security\filter\webgate\config.xml")) { throw 'The expected WebGate configuration is missing.' }
    $gx = Join-Path $repo $manifest.deletePath
    if (Test-Path -LiteralPath $gx) {
        [xml]$old = Get-Content -LiteralPath $gx -Raw
        if ($old.DocumentElement.LocalName -ne 'geoaxisOauth2Authentication') { throw 'The gx file is different from the obsolete OAuth configuration; review it manually.' }
    }
}
function Assert-Result {
    foreach ($relative in $manifest.allowedPaths) {
        $file = Join-Path $repo $relative
        if ((Test-Path -LiteralPath $file) -and (Select-String -LiteralPath $file -Pattern '^<<<<<<< |^=======$|^>>>>>>> ' -Quiet)) {
            throw "Unresolved conflict markers remain in $relative. Edit and git add that file before -Continue."
        }
    }
    [xml]$pom = Get-Content "$repo\pom.xml" -Raw
    if ($pom.project.properties.geoserverVersion -ne '3.0.2') { throw 'Root POM is not set to 3.0.2.' }
    [xml]$module = Get-Content "$repo\geoserver-3.0.2\src\community\security\webgate\pom.xml" -Raw
    if ($module.project.parent.version -ne '3.0.2') { throw 'WebGate parent version is incorrect.' }
    [xml]$web = Get-Content "$repo\install\WEB-INF\web.xml" -Raw
    if ($web.DocumentElement.version -ne '6.1' -or $web.OuterXml -notmatch 'org.geoserver.filters.RemoteIpFilter') { throw 'The Servlet 6.1/Remote IP descriptor changes are missing.' }
    $ci = Get-Content "$repo\.gitlab-ci.yml" -Raw
    if ($ci -match 'cd\s+geoserver-(?!3\.0\.2/)[^/\s]+/src' -or $ci -notmatch 'geoserver-3\.0\.2/src') { throw 'The CI source path is incorrect.' }
    foreach ($file in @('install/create-war.sh', 'install/create-war.bat')) {
        if ((Get-Content (Join-Path $repo $file) -Raw) -notmatch 'VERSION=3\.0\.2') { throw "$file is not updated." }
    }
    foreach ($file in @('install/patch_new_libs.sh', 'install/patch_rm_libs.sh')) {
        $active = @(Get-Content (Join-Path $repo $file) | Where-Object { $_ -notmatch '^\s*#' -and $_ -match 'postgresql-' })
        if ($active.Count -gt 0) { throw "$file still replaces PostgreSQL. Review it before committing; 3.0.2 already supplies 42.7.14." }
    }
}
function Finish-Import($State) {
    $conflicts = Git @('diff', '--name-only', '--diff-filter=U')
    if ($conflicts) { throw "Resolve and git add these conflicts, then rerun with -Continue:`n$conflicts" }
    if ((Git @('rev-parse', 'HEAD')) -ne $State.originalHead) { throw 'HEAD changed since import began. Inspect the branch before continuing.' }
    Assert-Result
    Assert-LegacyConfig
    if (Test-Path -LiteralPath (Join-Path $repo $manifest.deletePath)) {
        $null = Git @('rm', '--', $manifest.deletePath)
    }
    $staged = (Git @('-c', 'core.quotePath=false', 'diff', '--cached', '--name-only', '--no-renames')) -split "`n"
    foreach ($path in $staged) {
        if ($path -and -not $path.StartsWith('geoserver-3.0.2/') -and $path -notin $manifest.allowedPaths) {
            throw "Unrelated staged file detected: $path. Unstage it before using -Continue."
        }
    }
    # --no-commit keeps all imported work in one local commit on the backup branch.
    $null = Git @('cherry-pick', '--quit') -AllowFailure
    $null = Git @('commit', '-m', 'Upgrade GeoServer to 3.0.2 with WebGate', '-m',
        "Imported source and integration from 5efe11587 and 13aadc18f. Transfer variant: $($State.variant). Local baseline validation: 25 targeted tests and 23 database-free package/runtime checks. Protected GitLab and live integration validation remain required.",
        '-m', "GeoServer-Transfer: $($manifest.bundleSha256)")
    Remove-Item -LiteralPath $statePath
    Write-Host "Upgrade committed on $branch`: $(Git @('rev-parse', '--short', 'HEAD'))"
    Write-Host "Recovery branch: $($State.backupBranch)"
    Write-Host 'Nothing has been pushed or deployed. Follow HANDOFF.txt to build/test and then push the intended branch.'
}

if ($Continue -or $Abort) {
    if (-not (Test-Path -LiteralPath $statePath)) { throw 'No unfinished import was recorded for this checkout.' }
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    if ($state.branch -ne $branch) { throw 'The saved import belongs to a different branch.' }
    if ($Continue -and (Git @('rev-parse', 'HEAD')) -ne $state.originalHead) {
        $parent = Git @('rev-parse', 'HEAD^')
        $message = Git @('log', '-1', '--format=%B')
        if ($parent -eq $state.originalHead -and $message.Contains("GeoServer-Transfer: $($manifest.bundleSha256)")) {
            Remove-Item -LiteralPath $statePath
            Write-Host "The upgrade commit already completed: $(Git @('rev-parse', '--short', 'HEAD')). Cleared its saved import state."
            return
        }
    }
    if ($Abort) {
        if ((Git @('rev-parse', 'HEAD')) -ne $state.originalHead) { throw 'HEAD changed; abort refused. Use the recovery branch for manual review.' }
        # --merge preserves unrelated unstaged work or refuses rather than overwriting it.
        $null = Git @('cherry-pick', '--quit') -AllowFailure
        $null = Git @('reset', '--merge', $state.originalHead)
        Remove-Item -LiteralPath $statePath
        Write-Host "Import aborted. Original commit: $($state.originalHead). No untracked files were cleaned."
        return
    }
    Finish-Import $state
    return
}
if (Test-Path -LiteralPath $statePath) { throw 'An unfinished import exists. Use -Continue or -Abort; see RECOVERY.txt.' }
foreach ($marker in @('MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply', 'sequencer')) {
    $path = Git @('rev-parse', '--git-path', $marker)
    if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $repo $path }
    if (Test-Path -LiteralPath $path) { throw "Finish the existing Git operation before importing ($marker)." }
}
$dirty = Git @('status', '--porcelain', '--untracked-files=all')
if ($dirty) { throw "Save, commit or explicitly stash your current work first. The importer will not overwrite it:`n$dirty" }
[xml]$pom = Get-Content "$repo\pom.xml" -Raw
if ($pom.project.properties.geoserverVersion -ne '3.0.0') { throw 'This importer expects the 3.0.0 backup. It refuses a different or already upgraded baseline.' }
Assert-LegacyConfig
$null = Git @('var', 'GIT_AUTHOR_IDENT')
foreach ($property in $manifest.legacyModule.PSObject.Properties) {
    $actual = Git @('rev-parse', "HEAD:$($property.Name)") -AllowFailure
    if ($script:GitExit -ne 0 -or $actual -notin $property.Value) { throw "The old WebGate module has unreviewed changes: $($property.Name). See RECOVERY.txt before carrying them into 3.0.2." }
}
$oldFiles = (Git @('ls-files', '--', 'geoserver-3.0.0/src/community/security/webgate')) -split "`n"
foreach ($file in $oldFiles) {
    if ($file -notin $manifest.legacyModule.PSObject.Properties.Name) { throw "Additional old WebGate file needs review: $file" }
}
$choice = $null; $best = -1
foreach ($candidate in $manifest.variants) {
    if ($Variant -ne 'auto' -and $candidate.name -ne $Variant) { continue }
    $score = 0
    foreach ($match in $candidate.matches) {
        $actual = Git @('rev-parse', "HEAD:$($match.path)") -AllowFailure
        if ($script:GitExit -eq 0 -and $actual -eq $match.blob) {
            if ($match.path -eq '.gitlab-ci.yml') { $score += 5 } else { $score++ }
        }
    }
    if ($score -gt $best) { $choice = $candidate; $best = $score }
}
Write-Host "Target: $repo"
Write-Host "Branch: $branch; selected baseline: $($choice.name); matching score: $best"
Write-Host 'Import uses a three-way merge to preserve changes in this backup. It will add the 3.0.2 source and commit the upgrade once.'
foreach ($part in $manifest.parts) {
    if ([IO.Path]::GetFileName($part.name) -ne $part.name) { throw 'Invalid chunk name in manifest.' }
    $path = Join-Path $PSScriptRoot $part.name
    if ((Get-Item -LiteralPath $path).Length -ne $part.bytes -or (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -ne $part.sha256) { throw "Transfer chunk is missing or corrupt: $($part.name). Re-pull the transfer branch." }
}
Write-Host 'All four transfer chunks passed SHA-256 verification.'
if (-not $Apply) { Write-Host 'Preflight passed. Run the same command with -Apply to import and commit.'; return }

$assembled = Join-Path $PSScriptRoot 'assembled'
New-Item -ItemType Directory -Force -Path $assembled | Out-Null
$bundle = Join-Path $assembled 'upgrade.bundle'
if (-not (Test-Path -LiteralPath $bundle) -or (Get-FileHash -LiteralPath $bundle -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest.bundleSha256) {
    $stream = [IO.File]::Create("$bundle.tmp")
    try {
        foreach ($part in $manifest.parts) {
            $chunkStream = [IO.File]::OpenRead((Join-Path $PSScriptRoot $part.name))
            try { $chunkStream.CopyTo($stream) } finally { $chunkStream.Dispose() }
        }
    } finally { $stream.Dispose() }
    if ((Get-FileHash -LiteralPath "$bundle.tmp" -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest.bundleSha256) { throw 'Reassembled bundle checksum failed.' }
    Move-Item -LiteralPath "$bundle.tmp" -Destination $bundle -Force
}
$null = Git @('bundle', 'verify', $bundle)
$ref = "refs/geoserver-transfer/$($choice.name)"
$null = Git @('fetch', '--quiet', '--no-tags', $bundle, "$($choice.ref):$ref")
if ((Git @('rev-parse', $ref)) -ne $choice.commit) { throw 'Imported commit does not match the manifest.' }
$backup = 'backup/geoserver-3.0.2-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
$original = Git @('rev-parse', 'HEAD')
$null = Git @('branch', $backup, $original)
$state = [ordered]@{ branch = $branch; originalHead = $original; backupBranch = $backup; variant = $choice.name; payload = $choice.commit }
$state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
Write-Host "Recovery branch created: $backup"
$result = Git @('cherry-pick', '--strategy-option=renormalize', '--no-commit', $choice.commit) -AllowFailure
if ($script:GitExit -ne 0) {
    Write-Host $result
    throw 'Import stopped for review. Your original commit is on the recovery branch. See RECOVERY.txt, then use -Continue or -Abort.'
}
Finish-Import ([pscustomobject]$state)
