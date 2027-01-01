[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $ArchivePath,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string] $ExpectedSha256,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $ExpectedSourceCommit,
    [Parameter(Mandatory)][string] $ExpectedVersion,
    [string] $ExtractedModuleRoot
)
. "$PSScriptRoot/Distribution.Common.ps1"
Assert-DistVersion $ExpectedVersion
Assert-DistLocalPath $ArchivePath
$null=Get-DistPathFacts $ArchivePath
$stream=[IO.FileStream]::new($ArchivePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read); $zip=$null
try {
    if ($stream.Length -gt 1073741824 -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant() -cne $ExpectedSha256) { throw 'Independently supplied distribution digest differs.' }
    $stream.Position=0; $zip=[IO.Compression.ZipArchive]::new($stream,[IO.Compression.ZipArchiveMode]::Read,$true)
    if ($zip.Entries.Count -gt 20000) { throw 'Distribution entry count exceeds bound.' }
    $entries=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal); $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $zip.Entries) {
        Assert-DistName $entry.FullName
        if (-not $seen.Add($entry.FullName) -or $entry.ExternalAttributes -ne 0) { throw 'Unexpected distribution entry.' }
        $entries[$entry.FullName]=$entry
    }
    if (-not $entries.ContainsKey('distribution.json') -or -not $entries.ContainsKey('source.commit')) { throw 'Missing distribution identity.' }
    $record=Read-DistJson (Read-DistEntry $entries['distribution.json'] 4194304)
    $fields=@('distributionFormat','formatVersion','sourceCommit','moduleVersion','files','inventorySha256','sourceFiles','sourceInventorySha256','toolchain','reproducibility')
    Assert-DistFields $record $fields
    Assert-DistFields $record.toolchain @('powershell','dotnetRuntime','git')
    foreach ($name in @('powershell','dotnetRuntime','git')) { if ($record.toolchain[$name] -isnot [string] -or $record.toolchain[$name].Length -gt 128) { throw 'Invalid recorded toolchain.' } }
    if ($record.files -isnot [array] -or $record.sourceFiles -isnot [array] -or $record.reproducibility -isnot [string] -or $record.reproducibility.Length -gt 1024) { throw 'Invalid distribution field types.' }
    if ($record.distributionFormat -cne 'clc-toolkit-distribution' -or $record.formatVersion -isnot [long] -and $record.formatVersion -isnot [int] -or $record.formatVersion -ne 4 -or
        $record.sourceCommit -cne $ExpectedSourceCommit -or $record.moduleVersion -cne $ExpectedVersion -or
        [Text.Encoding]::ASCII.GetString((Read-DistEntry $entries['source.commit'] 40)) -cne $ExpectedSourceCommit) { throw 'Distribution identity differs.' }
    Assert-DistInventory $record.files; Assert-DistInventory $record.sourceFiles
    $moduleName='Clc.Deployment'
    if ((Get-DistInventoryHash $record.files) -cne $record.inventorySha256 -or (Get-DistInventoryHash $record.sourceFiles) -cne $record.sourceInventorySha256 -or $entries.Count -ne $record.files.Count+2) { throw 'Distribution inventory differs.' }
    foreach ($file in $record.files) {
        if ($file.path -cnotmatch ('^('+[regex]::Escape($moduleName)+'\.ps[dm]1|compatibility\.json|Private/ReleaseTag\.cs|(Private|Public)/[A-Za-z0-9.-]+\.ps1)$')) { throw 'Unexpected module runtime file.' }
        $name=$moduleName+'/'+$file.path
        if (-not $entries.ContainsKey($name)) { throw 'Missing module file.' }
        $bytes=Read-DistEntry $entries[$name]
        if ($bytes.Length -ne $file.length -or (Get-DistHash $bytes) -cne $file.sha256) { throw 'Module bytes differ.' }
        $sourceFile=@($record.sourceFiles | Where-Object { $_.path -ceq ('src/'+$name) })
        # The output manifest is version-stamped; all substantive module files remain source-exact.
        if ($sourceFile.Count -ne 1 -or ($file.path -cne ($moduleName+'.psd1') -and ($sourceFile[0].length -ne $file.length -or $sourceFile[0].sha256 -cne $file.sha256))) { throw 'Module/source inventory differs.' }
    }
    $policyName="$moduleName/compatibility.json"
    if (!$entries.ContainsKey($policyName)) { throw 'Missing toolkit compatibility declaration.' }
    $compatibility=Read-DistCompatibility (Read-DistEntry $entries[$policyName] 4194304)
    $moduleManifest=[Text.UTF8Encoding]::new($false,$true).GetString((Read-DistEntry $entries[$moduleName+'/'+$moduleName+'.psd1']))
    if ((Get-DistModuleVersion $moduleManifest) -cne $ExpectedVersion) { throw 'Module manifest version differs from distribution identity.' }
    if ($ExtractedModuleRoot) {
        if ([IO.Path]::GetFileName($ExtractedModuleRoot) -cne $moduleName) { throw 'Extracted module name differs from distribution format.' }
        $null=Get-DistPathFacts $ExtractedModuleRoot -Directory
        $allowedDirectories=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($file in $record.files) {
            $parent=[IO.Path]::GetDirectoryName($file.path.Replace('/','\'))
            while ($parent) { $null=$allowedDirectories.Add($parent); $parent=[IO.Path]::GetDirectoryName($parent) }
        }
        $queue=[Collections.Generic.Queue[string]]::new(); $queue.Enqueue($ExtractedModuleRoot); $walkCount=0
        while ($queue.Count) {
            foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($queue.Dequeue())) {
                $walkCount++; if ($walkCount -gt 20000) { throw 'Extracted tree exceeds bound.' }
                $isDirectory=([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::Directory) -ne 0
                $null=Get-DistPathFacts $path -Directory:$isDirectory
                if ($isDirectory) {
                    if (-not $allowedDirectories.Contains($path.Substring($ExtractedModuleRoot.Length+1))) { throw 'Unexpected extracted directory.' }
                    $queue.Enqueue($path)
                }
            }
        }
        $extracted=@(Get-ChildItem -LiteralPath $ExtractedModuleRoot -Recurse -File -Force)
        if ($extracted.Count -ne $record.files.Count) { throw 'Extracted inventory count differs.' }
        foreach ($file in $extracted) {
            $null=Get-DistPathFacts $file.FullName
            $name=$file.FullName.Substring($ExtractedModuleRoot.Length+1).Replace('\','/')
            $expected=@($record.files | Where-Object { $_.path -ceq $name })
            if ($expected.Count -ne 1 -or $file.Length -ne $expected[0].length -or (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expected[0].sha256) { throw 'Extracted file differs.' }
        }
    }
    [pscustomobject]@{integrityVerified=$true;authenticatedByThisCheck=$false;sourceCommit=$record.sourceCommit;moduleVersion=$record.moduleVersion;
        distributionSha256=$ExpectedSha256;inventorySha256=$record.inventorySha256;sourceInventorySha256=$record.sourceInventorySha256;fileCount=$record.files.Count;formatVersion=$record.formatVersion;moduleName=$moduleName;compatibility=$compatibility}
} finally { if ($null -ne $zip) { $zip.Dispose() }; $stream.Dispose() }
