# Git snapshots and transfer packages for explicit AskCode -Write requests.
function Test-CodePathWithin([string]$Path, [string]$Root) {
    $p = [IO.Path]::GetFullPath($Path).TrimEnd('\','/')
    $r = [IO.Path]::GetFullPath($Root).TrimEnd('\','/')
    return ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith($r + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))
}
function Test-CodeWriteRequest($Request) {
    $present = if ($Request -is [Collections.IDictionary]) { $Request.Contains('write') } else { $null -ne $Request.PSObject.Properties['write'] }
    if (-not $present) { return $false } # Requests from older clients remain read-only.
    if ($Request.write -isnot [bool]) { throw 'Invalid request write flag.' }
    return $Request.write
}
function Get-CodeProjectRepositories($Config) {
    $queue = [Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($Config.workspace)
    $found = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    while ($queue.Count) {
        $path = $queue.Dequeue()
        if (Test-Path -LiteralPath (Join-Path $path '.git')) {
            $root = (Invoke-CodeGit $path @('rev-parse', '--show-toplevel')).Text
            $null = $found.Add([IO.Path]::GetFullPath($root))
            continue
        }
        foreach ($child in (Get-ChildItem -LiteralPath $path -Directory -Force -ErrorAction Stop)) {
            if ($child.Name -in @('.git','.local-checks','.code-relay','node_modules','target','dist','build','bin','obj','.vs','.m2')) { continue }
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $queue.Enqueue($child.FullName)
        }
    }
    if ($Config.PSObject.Properties['relayRepository'] -and $Config.relayRepository) { $null = $found.Add([IO.Path]::GetFullPath($Config.relayRepository)) }
    return @($found | Sort-Object)
}
function New-CodeTreeSnapshot([string]$Repository, [string]$Run, [string]$SeedIndex = '', [string]$SaveIndex = '') {
    $index = Join-Path $Run ('snapshot-index-' + [guid]::NewGuid().ToString('N'))
    $environment = @{ GIT_INDEX_FILE = $index }
    try {
        $sourceIndex = if ($SeedIndex) { $SeedIndex } else { (Invoke-CodeGit $Repository @('rev-parse','--path-format=absolute','--git-path','index')).Text }
        if (Test-Path -LiteralPath $sourceIndex) { Copy-Item -LiteralPath $sourceIndex -Destination $index }
        else { $null = Invoke-CodeGit $Repository @('read-tree', 'HEAD') -Environment $environment }
        $null = Invoke-CodeGit $Repository @('add', '-A', '--', '.') -Environment $environment
        $tree = (Invoke-CodeGit $Repository @('write-tree') -Environment $environment).Text
        if ($SaveIndex) { Copy-Item -LiteralPath $index -Destination $SaveIndex }
        return $tree
    } finally {
        foreach ($file in @($index, ($index + '.lock'))) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file } }
    }
}
function New-CodeWriteContext($Config, [string]$Run, [scriptblock]$Progress) {
    $projects = @()
    foreach ($path in (Get-CodeProjectRepositories $Config)) {
        if ($Progress) { & $Progress }
        $head = (Invoke-CodeGit $path @('rev-parse', 'HEAD')).Text
        $branch = (Invoke-CodeGit $path @('branch', '--show-current')).Text
        $relative = if (Test-CodePathWithin $path $Config.workspace) { $path.Substring($Config.workspace.TrimEnd('\','/').Length).TrimStart('\','/').Replace('\','/') } else { Split-Path $path -Leaf }
        if (-not $relative) { $relative = '.' }
        $baselineIndex = Join-Path $Run ('baseline-' + $projects.Count + '.index')
        $projects += [pscustomobject]@{ path=$path; relativePath=$relative; head=$head; branch=$branch; index=$baselineIndex; before=(New-CodeTreeSnapshot $path $Run '' $baselineIndex) }
    }
    $context = [pscustomobject]@{ projects=$projects; workspace=$Config.workspace }
    Write-CodeJson (Join-Path $Run 'write-context.json') $context
    return $context
}
function Split-CodePatch([string]$Path, [int]$ChunkBytes = 40MB) {
    $stream = [IO.File]::OpenRead($Path)
    $parts = @(); $number = 0
    try {
        if ($stream.Length -le $ChunkBytes) { return @([pscustomobject]@{ file=(Split-Path $Path -Leaf); sha256=(Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }) }
        $buffer = New-Object byte[] 1MB
        while ($stream.Position -lt $stream.Length) {
            $partPath = $Path + ('.part{0:D3}' -f (++$number))
            $part = [IO.File]::Create($partPath)
            try {
                $remaining = $ChunkBytes
                while ($remaining -gt 0 -and $stream.Position -lt $stream.Length) {
                    $count = $stream.Read($buffer, 0, [Math]::Min($buffer.Length,$remaining))
                    $part.Write($buffer,0,$count); $remaining -= $count
                }
            } finally { $part.Dispose() }
            $parts += [pscustomobject]@{ file=(Split-Path $partPath -Leaf); sha256=(Get-FileHash -LiteralPath $partPath -Algorithm SHA256).Hash }
        }
    } finally { $stream.Dispose() }
    Remove-Item -LiteralPath $Path
    return $parts
}
function Publish-CodeChanges($Config, [string]$Run, [string]$RequestId, [scriptblock]$Progress) {
    $resultPath = Join-Path $Run 'transfer-result.json'
    if (Test-Path -LiteralPath $resultPath) {
        $result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
    } else {
        $context = Get-Content -LiteralPath (Join-Path $Run 'write-context.json') -Raw | ConvertFrom-Json
        $package = Join-Path $Run 'transfer'
        $null = [IO.Directory]::CreateDirectory($package)
        $entries = @(); $i = 0
        foreach ($project in $context.projects) {
            if ($Progress) { & $Progress }
            $head = (Invoke-CodeGit $project.path @('rev-parse','HEAD')).Text
            $branch = (Invoke-CodeGit $project.path @('branch','--show-current')).Text
            if ($head -ne $project.head -or $branch -ne $project.branch) { throw "Branch/HEAD changed during the write request in $($project.relativePath). Local edits are preserved; automatic publication stopped." }
            $seed = if ($project.PSObject.Properties['index']) { $project.index } else { '' }
            $after = New-CodeTreeSnapshot $project.path $Run $seed
            if ($after -eq $project.before) { continue }
            $patchName = 'change-{0:D3}.patch' -f (++$i)
            $patchPath = Join-Path $package $patchName
            $null = Invoke-CodeGit $project.path @('diff','--binary','--full-index','--no-ext-diff','--no-textconv','--no-renames',"--output=$patchPath",$project.before,$after,'--')
            $stat = (Invoke-CodeGit $project.path @('diff','--stat',$project.before,$after,'--')).Text
            $entries += [pscustomobject]@{ repository=$project.relativePath; baseBranch=$project.branch; baseCommit=$project.head; patch=$patchName; parts=@(Split-CodePatch $patchPath); stat=$stat }
        }
        $taskBranch = 'codex/changes-' + $RequestId
        if ($entries.Count -eq 0) {
            $result = [pscustomobject]@{ branch=''; commit=''; directory=$package; repositories=@(); published=$false }
        } else {
            [IO.File]::WriteAllText((Join-Path $package '.gitattributes'), "* -text`n", [Text.UTF8Encoding]::new($false))
            Write-CodeJson (Join-Path $package 'changes.json') @{ version=1; requestId=$RequestId; projects=$entries }
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Apply-CodeChanges.ps1') -Destination (Join-Path $package 'Apply-CodeChanges.ps1')
            $lines = @(('Codex changes: ' + $RequestId), '', 'These patches contain changes made during one AskCode -Write request.',
                'Use a separate checkout of this transfer branch. On the destination computer:',
                '  .\Apply-CodeChanges.ps1 -Workspace D:\path\to\SMAPS -Check',
                '  .\Apply-CodeChanges.ps1 -Workspace D:\path\to\SMAPS',
                'The script applies changes to your currently selected project branches. Review and commit them there.',
                'Use -RepositoryPath D:\path\to\repo instead of -Workspace for a package containing one repository.',
                'Existing edits at request start are excluded; newer concurrent edits can be included, so avoid editing the same files during the request.',
                'Only Git project changes are packaged. Ignored files and files outside Git projects are not included.', '')
            foreach ($entry in $entries) { $lines += @("Repository: $($entry.repository)","Source branch: $($entry.baseBranch)","Source commit: $($entry.baseCommit)",$entry.stat,'') }
            [IO.File]::WriteAllText((Join-Path $package 'README.txt'), ($lines -join "`r`n"), [Text.UTF8Encoding]::new($false))
            if (-not (Test-Path -LiteralPath (Join-Path $package '.git'))) { $null = Invoke-CodeGit $package @('init','--quiet',"--initial-branch=$taskBranch") }
            # The package contains only generated transfer files and its own Git metadata.
            $null = Invoke-CodeGit $package @('add','-A','--','.')
            $existingCommit = Invoke-CodeGit $package @('rev-parse','--verify','HEAD') -AllowFailure
            $difference = Invoke-CodeGit $package @('diff','--cached','--quiet') -AllowFailure
            if ($existingCommit.ExitCode -ne 0 -or $difference.ExitCode -ne 0) { $null = Invoke-CodeGit $package @('commit','--quiet','-m',"Changes for Codex request $RequestId") }
            $commit = (Invoke-CodeGit $package @('rev-parse','HEAD')).Text
            $result = [pscustomobject]@{ branch=$taskBranch; commit=$commit; directory=$package; repositories=@($entries | ForEach-Object { $_.repository }); published=$false }
        }
        Write-CodeJson $resultPath $result
    }
    if ($result.branch -and -not $result.published) {
        if ($Progress) { & $Progress }
        # No source repository remote is used. An immutable transfer branch is pushed
        # to the existing clipboard remote, with no source history or force push.
        $remote = Invoke-CodeGit $result.directory @('ls-remote',$Config.origin,"refs/heads/$($result.branch)")
        if ($remote.Text) {
            if (($remote.Text -split '\s+')[0] -ne $result.commit) { throw 'Transfer branch already exists with a different commit.' }
        } else {
            $null = Invoke-CodeGit $result.directory @('push','--quiet',$Config.origin,"$($result.commit):refs/heads/$($result.branch)")
        }
        $result.published = $true
        Write-CodeJson $resultPath $result
    }
    if (-not $result.branch) { return 'No Git project file changes were detected; no transfer branch was created.' }
    return @"
Published changes: $($result.branch)
Repositories: $($result.repositories -join ', ')
Local edits remain in the SMAPS working folders. Existing project branches were not switched or committed.
To download on the other computer, use its clipboard clone's origin URL:
  git clone --single-branch --branch $($result.branch) <clipboard-origin-url> codex-$($RequestId.Substring(0,8))
Then run Apply-CodeChanges.ps1 from that folder with -Workspace <your-SMAPS-folder>.
See README.txt for checking, applying, and committing the changes.
"@
}
