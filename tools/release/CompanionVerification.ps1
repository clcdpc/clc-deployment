function Get-ClcApplicationFramework($Assets,$Lock) {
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
    $target=$Lock.Targets | Where-Object Name -CEQ $spec.framework
    if (-not $target) { throw "Missing application lock framework $($spec.framework). Regenerate the selected lock." }
    return @{dependencies=$target.Dependencies;requests=$project['dependencies'];target=$ridTarget}
}

function Read-ClcApplicationRestore($Qualified,$DotnetPath) {
    if (-not $Qualified.ContainsKey('lockPath')) { return }
    if (-not [IO.File]::Exists($Qualified.assets)) {
        throw 'Application restore evidence is missing. Supply the selected project.assets.json with -ProjectAssetsPath.'
    }
    # Resolve the lock from the actual restore, without evaluating the project again.
    $sdk=Import-ClcNuGetProjectModel $DotnetPath $Qualified.sdkVersion
    $assetsText=[IO.File]::ReadAllText($Qualified.assets)
    $model=[NuGet.ProjectModel.LockFileFormat]::new().Parse($assetsText,$Qualified.assets)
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
    $actual=[NuGet.ProjectModel.PackagesLockFileFormat]::Parse($text,$Qualified.lockPath)
    # Check the recorded fields too. NuGet can infer missing framework values.
    $assets=$assetsText | ConvertFrom-Json -AsHashtable
    $framework=Get-ClcApplicationFramework $assets $actual

    # Let the producer SDK project the saved restore into NuGet's lock model.
    # Model equality checks requests, resolved versions and content hashes.
    $null=[Reflection.Assembly]::LoadFrom((Join-Path $sdk 'NuGet.Commands.dll'))
    $expected=[NuGet.Commands.PackagesLockFileBuilder]::new().CreateNuGetLockFile($model)
    if (-not $expected.Equals($actual)) {
        throw 'Application lock dependencies differ from project.assets.json. Supply the lock and assets from the same locked release restore and repeat qualification.'
    }
    return @{sdk=$sdk;assets=$assets;framework=$framework;lockHash=$digest}
}

function Get-ClcSupportedCompanion($Policy,[string] $Version) {
    $selected=@($Policy.packages | Where-Object version -CEQ $Version)
    if ($selected.Count -ne 1) { throw "Clc.Deployment.AspNetCore $Version is unsupported by this toolkit. Select a declared exact package version." }
    return $selected[0]
}

function Assert-ClcCompanionPackage([string] $Path,$Expected) {
    $companion=Get-DistNuGetPackageIdentity $Path
    if ($companion.id -cne 'Clc.Deployment.AspNetCore' -or $companion.version -cne $Expected.version -or
        $companion.repositoryCommit -cne $Expected.sourceCommit -or $companion.repositoryType -cne 'git' -or
        $companion.repositoryUrl -cne 'https://github.com/clcdpc/clc-deployment' -or
        (Get-FileHash -LiteralPath $Path).Hash.ToLowerInvariant() -cnotin @($Expected.nugetSha256,$Expected.githubSha256)) {
        throw "Restored companion identity or package bytes differ from the reviewed $($Expected.version) release."
    }
}

# Recheck the actual application archive at publication, even for custom producers
# whose restore cache is available only during qualification.
function Assert-ClcArchiveDependencies($ArchivePath,$Qualified,$Revision,$Restore) {
    $zip=[IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $id='Clc.Deployment.AspNetCore'
        $dlls=@($zip.Entries | Where-Object Name -EQ "$id.dll")
        $assembly=[IO.Path]::GetFileNameWithoutExtension($Qualified.entryPoint)
        $json=$zip.GetEntry("application/$assembly.deps.json")
        if (!$json) {
            if ($dlls.Count -or $Restore -or $Qualified['requireDependencies']) {
                throw 'Missing packaged application dependencies.'
            }
            return
        }
        $deps=[Text.Encoding]::UTF8.GetString((Read-DistEntry $json)) | ConvertFrom-Json -AsHashtable
        $runtime=$deps.runtimeTarget.name
        if ($runtime -cne '.NETCoreApp,Version=v10.0/win-x64') { throw 'Expected .NET 10 win-x64 publish dependencies.' }
        $target=$deps.targets[$runtime]
        $libraries=@($deps.libraries.Keys -like "$id/*")
        $targets=@($target.Keys -like "$id/*")
        $application=@($target.Values | Where-Object { $_['runtime']?[$Qualified.entryPoint] })
        $direct=@($application | Where-Object { $_['dependencies']?[$id] })
        $package=$null
        if ($Restore) {
            $framework=$Restore.framework
            $package=$framework.dependencies | Where-Object Id -CEQ $id
            $request=$framework['requests']?[$id]
            if (!$package -and ($request -or $framework.target.Keys -like "$id/*" -or $Restore.assets.libraries.Keys -like "$id/*")) {
                throw 'Companion dependency missing from the application lock.'
            }
        }
        if (!$package -and !$dlls.Count -and !$libraries.Count -and !$targets.Count -and !$direct.Count) {
            Write-Host 'No companion dependency selected. Companion DLL and source checks NOT RUN.'
            return
        }
        if ($libraries.Count -ne 1 -or $targets.Count -ne 1 -or
            $dlls.Count -ne 1 -or $dlls[0].FullName -cne "application/$id.dll" -or $application.Count -ne 1 -or $direct.Count -ne 1) {
            throw 'Expected one direct companion dependency, matching publish metadata and one companion DLL.'
        }
        $version=$direct[0].dependencies[$id]
        Assert-DistVersion $version
        $root=[IO.Path]::GetFullPath("$PSScriptRoot/../..")
        $expected=Get-ClcSupportedCompanion (Get-DistCompatibility $root $Revision) $version
        $key="$id/$version"
        $asset="lib/net10.0/$id.dll"
        $relative=$key.ToLowerInvariant()
        $library=$deps.libraries[$key]
        if ($libraries[0] -cne $key -or $targets[0] -cne $key -or $library.type -cne 'package' -or $library.path -cne $relative -or
            $library.sha512 -cne "sha512-$($expected.nuGetContentHashSha512)" -or !$target[$key]['runtime']?[$asset]) {
            throw 'Published companion dependencies differ from the declared package.'
        }
        if ((Get-DistHash (Read-DistEntry $dlls[0])) -cne $expected.dllSha256) {
            throw 'Packaged companion differs from the selected NuGet package.'
        }
        if (!$Qualified['lockHash']) { throw 'Companion qualification requires the selected application dependency lock.' }
        if (!$Restore) {
            Write-Host "Archived companion $version ($($expected.sourceCommit)) verified against toolkit $Revision."
            return
        }
        $assets=$Restore.assets
        $restored=$assets.libraries[$key]
        $selected=$framework.target[$key]
        if (!$package -or $package.Type -cne 'Direct' -or $package.ResolvedVersion.ToNormalizedString() -cne $version -or
            !$request -or $request.version -cne "[$version, $version]" -or $package.contentHash -cne $expected.nuGetContentHashSha512 -or
            !$restored -or $restored.type -cne 'package' -or $restored.path -cne $relative -or
            $restored.sha512 -cne $package.contentHash -or !$selected -or !$selected['runtime']?[$asset]) {
            throw 'Use an exact companion PackageReference and matching application lock, restore and publish dependencies.'
        }
        $cache=Join-Path $assets.project.restore.packagesPath $relative
        $nupkg=Join-Path $cache "clc.deployment.aspnetcore.$version.nupkg"
        Assert-ClcCompanionPackage $nupkg $expected

        # Use NuGet's content hash for both original and repository-signed bytes.
        $null=[Reflection.Assembly]::LoadFrom((Join-Path $Restore.sdk 'NuGet.Packaging.dll'))
        $reader=[NuGet.Packaging.PackageArchiveReader]::new($nupkg)
        try {
            if ($reader.GetContentHash([Threading.CancellationToken]::None,$null) -cne $package.contentHash) {
                throw 'Restored companion package content differs from the application lock.'
            }
            $stream=$reader.GetStream($asset)
            try { $dllHash=(Get-FileHash -InputStream $stream).Hash } finally { $stream.Dispose() }
        } finally { $reader.Dispose() }
        if ((Get-FileHash -LiteralPath (Join-Path $cache $asset)).Hash -cne $dllHash -or $dllHash -ine $expected.dllSha256) {
            throw 'Restored companion differs from the selected NuGet package.'
        }
        Write-Host "Companion $version ($($expected.sourceCommit)) matches lock, restore and archive for toolkit $Revision."
    } finally { $zip.Dispose() }
}
