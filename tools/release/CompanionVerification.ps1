# Inspect release.zip itself. A custom producer need not use the conventional build.
function Assert-ClcCompanionPackage([string] $Path,[string] $Version,[string] $Revision) {
    $companion=Get-DistNuGetPackageIdentity $Path
    if ($companion.id -cne 'Clc.Deployment.AspNetCore' -or $companion.version -cne $Version -or
        $companion.repositoryCommit -cne $Revision -or $companion.repositoryUrl -cne 'https://github.com/clcdpc/clc-deployment') {
        throw 'Select the companion built from the reviewed toolkit revision.'
    }
}

function Get-ClcApplicationFramework($Assets,$Locks) {
    # The application publish selects one framework. Lock keys use NuGet's
    # normalized name, while project and RID targets use its evaluated alias.
    $restore=$Assets['project']?['restore']
    $aliases=@(${restore}?['originalTargetFrameworks'])
    if ($aliases.Count -ne 1 -or -not $aliases[0]) {
        throw 'Expected one evaluated application restore framework in project.assets.json.'
    }
    $alias=$aliases[0]
    $spec=$restore['frameworks']?[$alias]
    $project=$Assets.project['frameworks']?[$alias]
    $ridTarget=$Assets['targets']?["$alias/win-x64"]
    if (-not $spec -or -not $project -or -not $spec['framework'] -or $spec['targetAlias'] -cne $alias -or
        $project['targetAlias'] -cne $alias -or $project['framework'] -cne $spec.framework -or $null -eq $ridTarget) {
        throw 'Missing or contradictory application restore framework or win-x64 target. Restore the selected application again.'
    }
    $dependencies=$Locks['dependencies']?[$spec.framework]
    if ($null -eq $dependencies) { throw "Missing application lock framework $($spec.framework). Regenerate the selected lock." }
    return @{dependencies=$dependencies;requests=$project['dependencies'];target=$ridTarget}
}

function Read-ClcApplicationRestore($Qualified,$DotnetPath) {
    if (-not $Qualified.ContainsKey('lockPath')) { return }
    if (-not [IO.File]::Exists($Qualified.assets)) {
        throw 'Application restore evidence is missing. Supply the selected project.assets.json with -ProjectAssetsPath.'
    }
    # Resolve the lock from the actual restore, without evaluating the project again.
    $sdk=Import-ClcNuGetProjectModel $DotnetPath $Qualified.sdkVersion
    $bytes=[IO.File]::ReadAllBytes($Qualified.assets)
    $stream=[IO.MemoryStream]::new($bytes,$false)
    try { $model=[NuGet.ProjectModel.LockFileFormat]::new().Read($stream,$Qualified.assets) }
    finally { $stream.Dispose() }
    $spec=$model.PackageSpec
    if (-not $spec -or -not [IO.Path]::IsPathFullyQualified($spec.FilePath)) {
        throw 'Missing application project path in project.assets.json. Restore the selected application again.'
    }
    $selected=[NuGet.ProjectModel.PackagesLockFileUtilities]::GetNuGetLockFilePath($spec)
    if (-not [string]::Equals([IO.Path]::GetFullPath($selected),[IO.Path]::GetFullPath($Qualified.lockPath),[StringComparison]::OrdinalIgnoreCase)) {
        throw "The selected application lock is '$([IO.Path]::GetFileName($selected))'. Supply -DependencyLockPath and -ProjectAssetsPath from the same restore."
    }
    # Hash and parse one snapshot, including any whitespace in the producer's lock.
    $stream=Open-DistEvidenceFile $Qualified.lockPath
    try {
        $lockBytes=[byte[]]::new($stream.Length)
        $stream.ReadExactly($lockBytes)
    } finally { $stream.Dispose() }
    $digest=Get-DistHash $lockBytes
    if ($Qualified.ContainsKey('lockHash') -and $Qualified.lockHash -cne $digest) {
        throw 'Application lock SHA-256 changed during qualification. Repeat the locked restore, publish and qualification.'
    }
    $text=[Text.UTF8Encoding]::new($false,$true).GetString($lockBytes).TrimStart([char]0xFEFF)
    $assets=[Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -AsHashtable
    $framework=Get-ClcApplicationFramework $assets ($text | ConvertFrom-Json -AsHashtable)

    # Let the producer SDK project the saved restore into NuGet's lock model.
    # Model equality checks requests, resolved versions and content hashes.
    $null=[Reflection.Assembly]::LoadFrom((Join-Path $sdk 'NuGet.Commands.dll'))
    $expected=[NuGet.Commands.PackagesLockFileBuilder]::new().CreateNuGetLockFile($model)
    $actual=[NuGet.ProjectModel.PackagesLockFileFormat]::Parse($text,$Qualified.lockPath)
    if (-not $expected.Equals($actual)) {
        throw 'Application lock dependencies differ from project.assets.json. Supply the lock and assets from the same locked release restore and repeat qualification.'
    }
    return @{sdk=$sdk;assets=$assets;framework=$framework;lockHash=$digest}
}

function Assert-ClcArchiveDependencies($ArchivePath,$Qualified,$Revision,$Restore) {
    $zip=[IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $assembly=[IO.Path]::GetFileNameWithoutExtension($Qualified.entryPoint)
        $json=$zip.GetEntry("application/$assembly.deps.json")
        if (-not $json) { throw 'Missing packaged application dependencies.' }
        $deps=[Text.Encoding]::UTF8.GetString((Read-DistEntry $json)) | ConvertFrom-Json -AsHashtable
        $runtime=$deps.runtimeTarget.name
        if ($runtime -cne '.NETCoreApp,Version=v10.0/win-x64') { throw 'Expected .NET 10 win-x64 publish dependencies.' }
        if (-not $Qualified.ContainsKey('lockPath')) {
            Write-Host 'Companion checks NOT RUN. No application lock supplied to establish dependency consistency, DLL bytes or toolkit revision.'
            return
        }
        $assets=$Restore.assets
        $id='Clc.Deployment.AspNetCore'
        $framework=$Restore.framework
        $package=$framework.dependencies[$id]
        $request=$framework['requests']?[$id]
        $dll=$zip.GetEntry("application/$id.dll")
        $target=$deps.targets[$runtime]
        if (-not $package) {
            if ($dll -or $request -or $deps.libraries.Keys -like "$id/*" -or $target.Keys -like "$id/*" -or $framework.target.Keys -like "$id/*") {
                throw 'Companion dependency missing from the application lock.'
            }
            Write-Host 'No companion dependency selected. Companion DLL and source checks NOT RUN.'
            return
        }
        $version=$package.resolved
        Assert-DistVersion $version
        $key="$id/$version"
        $asset="lib/net10.0/$id.dll"
        $relative=$key.ToLowerInvariant()
        $library=$deps.libraries[$key]
        $restored=$assets.libraries[$key]
        $selected=$framework.target[$key]
        $application=@($target.Values | Where-Object { $_['runtime']?[$Qualified.entryPoint] })
        if ($package.type -cne 'Direct' -or $package.requested -cne "[$version, $version]" -or
            -not $request -or $request.version -cne $package.requested -or
            $application.Count -ne 1 -or $application[0]['dependencies']?[$id] -cne $version -or
            -not $restored -or $restored.type -cne 'package' -or $restored.path -cne $relative -or
            $restored.sha512 -cne $package.contentHash -or -not $selected -or -not $selected['runtime']?[$asset] -or
            -not $library -or $library.type -cne 'package' -or $library.path -cne $relative -or
            $library.sha512 -cne "sha512-$($package.contentHash)" -or -not $target[$key] -or
            -not $target[$key]['runtime']?[$asset] -or -not $dll) {
            throw 'Use an exact companion PackageReference and matching application lock, restore and publish dependencies.'
        }
        $cache=Join-Path $assets.project.restore.packagesPath $relative
        $nupkg=Join-Path $cache "clc.deployment.aspnetcore.$version.nupkg"
        Assert-ClcCompanionPackage $nupkg $version $Revision

        # Use NuGet's own content hash so repository-signed packages work too.
        $null=[Reflection.Assembly]::LoadFrom((Join-Path $Restore.sdk 'NuGet.Packaging.dll'))
        $reader=[NuGet.Packaging.PackageArchiveReader]::new($nupkg)
        try {
            if ($reader.GetContentHash([Threading.CancellationToken]::None,$null) -cne $package.contentHash) {
                throw 'Restored companion package content differs from the application lock.'
            }
            $stream=$reader.GetStream($asset)
            try { $expected=(Get-FileHash -InputStream $stream).Hash } finally { $stream.Dispose() }
        } finally { $reader.Dispose() }
        if ((Get-FileHash -LiteralPath (Join-Path $cache $asset)).Hash -cne $expected -or
            (Get-DistHash (Read-DistEntry $dll)) -ine $expected) {
            throw 'Packaged or restored companion differs from the selected NuGet package.'
        }
        Write-Host "Companion $version matches the application lock, restored package, reviewed toolkit revision and archived DLL."
    } finally { $zip.Dispose() }
}
