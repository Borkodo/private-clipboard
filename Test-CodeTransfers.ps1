#requires -Version 5.1
[CmdletBinding()]
param([Parameter(DontShow)][switch]$IsolatedProcess)
if (-not $IsolatedProcess) {
    & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File $PSCommandPath -IsolatedProcess
    if ($LASTEXITCODE -ne 0) { throw 'Code transfer tests failed.' }
    return
}
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'GithubCode.psm1') -Force
$module=Get-Module GithubCode
function Check($Value,[string]$Name) { if (-not $Value) { throw "FAILED: $Name" }; Write-Host "PASS: $Name" }
function Git([string]$Path,[string[]]$Arguments) { & $module { param($p,$a) (Invoke-CodeGit $p $a).Text } $Path $Arguments }
function Save([string]$Path,[string]$Text) { [IO.File]::WriteAllText($Path,$Text,[Text.UTF8Encoding]::new($false)) }
$temp=Join-Path ([IO.Path]::GetTempPath()) ('Code write tests ' + [guid]::NewGuid().ToString('N'))
$workspace=Join-Path $temp 'SMAPS'; $target=Join-Path $temp 'destination'; $relay=Join-Path $temp 'clipboard'; $run=Join-Path $temp 'run'
foreach ($p in @($temp,$workspace,$target,$relay,$run)) { $null=[IO.Directory]::CreateDirectory($p) }
$hub=Join-Path $temp 'remote.git'
$null=Git $temp @('init','--bare','--quiet',$hub)
$projectA=Join-Path $workspace 'project-a'; $projectB=Join-Path $workspace 'project-b'
foreach ($p in @($projectA,$projectB,$relay)) {
    $null=[IO.Directory]::CreateDirectory($p)
    $null=Git $p @('init','--quiet','--initial-branch=release_3.5')
    Save (Join-Path $p 'code.txt') "original`n"
    Save (Join-Path $p 'personal.txt') "original personal file`n"
    Save (Join-Path $p 'delete.txt') "delete me`n"
    $null=Git $p @('add','.'); $null=Git $p @('commit','--quiet','-m','Baseline')
    $null=Git $target @('clone','--quiet',$p,(Join-Path $target (Split-Path $p -Leaf)))
}
Save (Join-Path $projectA 'personal.txt') "Pre-existing user edit; exclude it`n"
Save (Join-Path $projectA 'untracked-existing.txt') "Pre-existing untracked file; exclude it`n"
$config=[pscustomobject]@{workspace=$workspace;relayRepository=$relay;origin=$hub}
$indexHash=(Get-FileHash -LiteralPath (Join-Path $projectA '.git\index')).Hash
$context=& $module { param($c,$r) New-CodeWriteContext $c $r $null } $config $run
Check (@($context.projects).Count -eq 3) 'Discover all workspace projects and the additional relay checkout'
Check ((Get-FileHash -LiteralPath (Join-Path $projectA '.git\index')).Hash -eq $indexHash) 'Snapshot preserves real Git index'
Save (Join-Path $projectA 'code.txt') "updated A`n"
Save (Join-Path $projectA '.gitignore') "untracked-existing.txt`n"
Save (Join-Path $projectB 'code.txt') "updated B`n"
Save (Join-Path $relay 'code.txt') "updated relay code`n"
Save (Join-Path $projectA ('new-' + [char]0x96EA + '.txt')) ('Unicode ' + [char]0x96EA)
[IO.File]::WriteAllBytes((Join-Path $projectB 'binary.dat'),[byte[]]@(0,255,1,128,0,3))
Remove-Item -LiteralPath (Join-Path $projectA 'delete.txt')
$id=[guid]::NewGuid().ToString('N')
$answer=& $module { param($c,$r,$i) Publish-CodeChanges $c $r $i $null } $config $run $id
Check ($answer -like '*Published changes:*') 'Publish a task branch to the configured transfer remote'
$result=Get-Content (Join-Path $run 'transfer-result.json') -Raw | ConvertFrom-Json
$package=Join-Path $temp 'download'
$null=Git $temp @('clone','--quiet','--single-branch','--branch',$result.branch,$hub,$package)
Check ((Git $package @('rev-list','--count','HEAD')) -eq '1') 'Transfer branch carries no original project history'
$patches=Get-ChildItem -LiteralPath $package -Filter '*.patch' | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }
Check (-not (($patches -join "`n") -match 'Pre-existing|personal.txt|diff --git a/untracked-existing')) 'Existing tracked and untracked edits stay excluded even when ignore rules change'
$targetHash=(Get-FileHash -LiteralPath (Join-Path $target 'project-a\code.txt')).Hash
& (Join-Path $package 'Apply-CodeChanges.ps1') -Workspace $target -Check
Check ((Get-FileHash -LiteralPath (Join-Path $target 'project-a\code.txt')).Hash -eq $targetHash) '-Check does not change destination files'
& (Join-Path $package 'Apply-CodeChanges.ps1') -Workspace $target
Check ([IO.File]::ReadAllText((Join-Path $target 'project-a\code.txt')).TrimEnd("`r`n") -eq 'updated A') 'Apply changes to first project'
Check ([IO.File]::ReadAllText((Join-Path $target 'project-b\code.txt')).TrimEnd("`r`n") -eq 'updated B') 'Apply changes to second project'
Check ([IO.File]::ReadAllText((Join-Path $target 'clipboard\code.txt')).TrimEnd("`r`n") -eq 'updated relay code') 'Apply changes to relay project'
Check (-not (Test-Path -LiteralPath (Join-Path $target 'project-a\delete.txt'))) 'Deleted files are transferred'
Check ((Get-FileHash -LiteralPath (Join-Path $projectB 'binary.dat')).Hash -eq (Get-FileHash -LiteralPath (Join-Path $target 'project-b\binary.dat')).Hash) 'Binary data survives patch transfer'
Check ([IO.File]::ReadAllText((Join-Path $target ('project-a\new-' + [char]0x96EA + '.txt'))) -eq ('Unicode ' + [char]0x96EA)) 'Unicode filenames and text survive patch transfer'
Check ((Git $projectA @('branch','--show-current')) -eq 'release_3.5') 'Source branch is preserved'
Check ((Get-FileHash -LiteralPath (Join-Path $projectA '.git\index')).Hash -eq $indexHash) 'Publication does not stage source changes'
$repeat=& $module { param($c,$r,$i) Publish-CodeChanges $c $r $i $null } $config $run $id
Check ($repeat -eq $answer) 'Publishing a completed request again is idempotent'

$run2=Join-Path $temp 'retry-run'; $null=[IO.Directory]::CreateDirectory($run2)
$null=& $module { param($c,$r) New-CodeWriteContext $c $r $null } $config $run2
Save (Join-Path $projectA 'code.txt') "retry version`n"
$config.origin=Join-Path $temp 'unavailable.git'; $retryId=[guid]::NewGuid().ToString('N'); $failed=$false
try { & $module { param($c,$r,$i) Publish-CodeChanges $c $r $i $null } $config $run2 $retryId } catch { $failed=$true }
Check $failed 'Connection failure leaves an unpublished saved package'
$saved=Get-Content (Join-Path $run2 'transfer-result.json') -Raw | ConvertFrom-Json
Save (Join-Path $projectA 'code.txt') "Later user edit; must not enter retry`n"
$config.origin=$hub
$null=& $module { param($c,$r,$i) Publish-CodeChanges $c $r $i $null } $config $run2 $retryId
$retried=Get-Content (Join-Path $run2 'transfer-result.json') -Raw | ConvertFrom-Json
Check ($saved.commit -eq $retried.commit -and $retried.published) 'Retry publishes the saved package without capturing later edits'

$large=Join-Path $temp 'chunk.patch'; [IO.File]::WriteAllBytes($large,[byte[]](0..255)); $originalHash=(Get-FileHash $large).Hash
$parts=@(& $module { param($p) Split-CodePatch $p 80 } $large)
Check ($parts.Count -eq 4 -and -not (Test-Path $large)) 'Large patches are split into bounded parts'
$joined=Join-Path $temp 'joined.patch'; $stream=[IO.File]::Create($joined)
try { foreach ($part in $parts) { $bytes=[IO.File]::ReadAllBytes((Join-Path $temp $part.file)); $stream.Write($bytes,0,$bytes.Length) } } finally { $stream.Dispose() }
Check ((Get-FileHash $joined).Hash -eq $originalHash) 'Patch chunks reassemble exactly'
$run3=Join-Path $temp 'unchanged-run'; $null=[IO.Directory]::CreateDirectory($run3)
$null=& $module { param($c,$r) New-CodeWriteContext $c $r $null } $config $run3
$unchanged=& $module { param($c,$r,$i) Publish-CodeChanges $c $r $i $null } $config $run3 ([guid]::NewGuid().ToString('N'))
Check ($unchanged -like 'No Git project file changes*') 'No changes produces no transfer branch'
Write-Host "All Code transfer tests passed. Synthetic data: $temp"
