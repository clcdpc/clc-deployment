# Inspect release.zip itself. A custom producer need not use the conventional build.
function Assert-ClcCompanionPackage([string] $Path,[string] $Version,[string] $Revision) {
    $companion=Get-DistNuGetPackageIdentity $Path
    if ($companion.id -cne 'Clc.Deployment.AspNetCore' -or $companion.version -cne $Version -or
        $companion.repositoryCommit -cne $Revision -or $companion.repositoryUrl -cne 'https://github.com/clcdpc/clc-deployment') {
        throw 'Select the companion built from the reviewed toolkit revision.'
    }
}

function Assert-ClcArchiveDependencies($ArchivePath,$Qualified,$Revision,$DotnetPath) {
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
        if (-not [IO.File]::Exists($Qualified.assets)) {
            throw 'Application restore evidence is missing. Supply the selected project.assets.json with -ProjectAssetsPath.'
        }
        $assets=Get-Content -LiteralPath $Qualified.assets -Raw | ConvertFrom-Json -AsHashtable
        $locks=Get-Content -LiteralPath $Qualified.lockPath -Raw | ConvertFrom-Json -AsHashtable
        $id='Clc.Deployment.AspNetCore'
        $package=$locks.dependencies['net10.0'][$id]
        $dll=$zip.GetEntry("application/$id.dll")
        $target=$deps.targets[$runtime]
        if (-not $package) {
            if ($dll -or $deps.libraries.Keys -like "$id/*" -or $target.Keys -like "$id/*" -or $assets.libraries.Keys -like "$id/*") {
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
        $selected=$assets.targets['net10.0/win-x64'][$key]
        $request=$assets.project.frameworks['net10.0'].dependencies[$id]
        if ($package.type -cne 'Direct' -or $package.requested -cne "[$version, $version]" -or
            -not $request -or $request.version -cne $package.requested -or
            -not $restored -or $restored.type -cne 'package' -or $restored.path -cne $relative -or
            $restored.sha512 -cne $package.contentHash -or -not $selected -or -not $selected.runtime[$asset] -or
            -not $library -or $library.type -cne 'package' -or $library.path -cne $relative -or
            $library.sha512 -cne "sha512-$($package.contentHash)" -or -not $target[$key] -or
            -not $target[$key].runtime[$asset] -or -not $dll) {
            throw 'Use an exact companion PackageReference and matching application lock, restore and publish dependencies.'
        }
        $cache=Join-Path $assets.project.restore.packagesPath $relative
        $nupkg=Join-Path $cache "clc.deployment.aspnetcore.$version.nupkg"
        Assert-ClcCompanionPackage $nupkg $version $Revision

        # Use NuGet's own content hash so repository-signed packages work too.
        if (-not $DotnetPath) { $DotnetPath=(Get-Command dotnet -CommandType Application | Select-Object -First 1).Source }
        $sdk=Join-Path (Split-Path $DotnetPath) "sdk/$($Qualified.sdkVersion)"
        $null=[Reflection.Assembly]::LoadFrom((Join-Path $sdk 'NuGet.Packaging.dll'))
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
