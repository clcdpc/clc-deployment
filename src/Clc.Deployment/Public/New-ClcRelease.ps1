function New-ClcRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $PublishRoot,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $MetadataPath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $OutputPath
    )
    Assert-ClcStoragePath $PublishRoot -Directory
    Assert-ClcStoragePath $MetadataPath
    Assert-ClcPathSpelling $OutputPath
    Assert-ClcProtectedPath $OutputPath
    $parent=[IO.Path]::GetDirectoryName($OutputPath)
    Assert-ClcStoragePath $parent -Directory
    $source=[Clc.Deployment.NativeStorage]::PhysicalPath($PublishRoot)
    if ((Test-ClcPathAncestry $source ([Clc.Deployment.NativeStorage]::PhysicalPath($MetadataPath))) -or
        (Test-ClcPathAncestry $source ([Clc.Deployment.NativeStorage]::PhysicalPath($parent)))) {
        Stop-ClcError Clc.UnsafePath 'Keep release metadata and output outside the published application directory.'
    }
    if (Test-ClcStorageEntry $OutputPath) { Stop-ClcError Clc.OutputExists 'Choose a new release archive path.' }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $input=Open-ClcReadFile $MetadataPath
    try { $metadata=Read-ClcJson (Read-ClcStream $input $script:ClcLimits.Json $clock -Capture).bytes 'release-metadata' }
    finally { $input.Dispose() }
    if ($metadata.builder.version -cne (Get-ClcToolkitVersion)) { Stop-ClcError Clc.InvalidContract 'Builder version differs from the imported toolkit version.' }
    $tree=Get-ClcTreeInventory $PublishRoot
    $names=[string[]]@($tree.files.Keys)
    [Array]::Sort($names,[StringComparer]::Ordinal)
    $files=@(foreach ($name in $names) {
        Assert-ClcPublishName $name.Substring(12)
        $tree.files[$name]
    })
    $manifestBytes=ConvertTo-ClcManifestBytes $metadata $files
    $null=Read-ClcJson $manifestBytes 'release-manifest'
    $temporary=Join-Path $parent ('.clc-build-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        $output=[IO.File]::Open($temporary,'CreateNew','ReadWrite','None')
        try {
            $zip=[IO.Compression.ZipArchive]::new($output,[IO.Compression.ZipArchiveMode]::Create,$true)
            try {
                foreach ($name in @('manifest.json')+$names) {
                    Assert-ClcDeadline $clock
                    $entry=$zip.CreateEntry($name,[IO.Compression.CompressionLevel]::NoCompression)
                    $entry.LastWriteTime=[DateTimeOffset]::new(1980,1,1,0,0,0,[TimeSpan]::Zero)
                    $entry.ExternalAttributes=0
                    $destination=$entry.Open()
                    try {
                        if ($name -ceq 'manifest.json') {
                            $destination.Write($manifestBytes)
                        } else {
                            $file=$tree.files[$name]
                            $input=Open-ClcReadFile (Join-Path $PublishRoot $name.Substring(12))
                            try { $digest=Read-ClcStream $input $file.length $clock -Destination $destination }
                            finally { $input.Dispose() }
                            if ($digest.length -ne $file.length -or $digest.sha256 -cne $file.sha256) {
                                Stop-ClcError Clc.ContentDrift 'Published application bytes changed while creating the archive.'
                            }
                        }
                    } finally { $destination.Dispose() }
                }
            } finally { $zip.Dispose() }
            $output.Flush($true)
            $inspection=Test-ClcArchiveStream $output $clock
        } finally { $output.Dispose() }
        $observed=Get-ClcTreeInventory $PublishRoot -NamesOnly
        if (-not [Collections.Generic.HashSet[string]]::new($names,[StringComparer]::Ordinal).SetEquals($observed.files.Keys)) {
            Stop-ClcError Clc.ContentDrift 'The published application file set changed while creating the archive.'
        }
        try { [IO.File]::Move($temporary,$OutputPath) }
        catch [IO.IOException] {
            if (Test-ClcStorageEntry $OutputPath) { Stop-ClcError Clc.OutputExists 'Choose a new release archive path.' }
            throw
        }
        return [pscustomobject][ordered]@{
            contractFamily='clc-iis-release'; packageContractVersion=$inspection.packageContractVersion; releaseId=$inspection.releaseId; archivePath=$OutputPath
            archiveSha256=$inspection.archiveSha256; manifestSha256=$inspection.manifestSha256; inventorySha256=$inspection.inventorySha256
            fileCount=$inspection.fileCount; totalBytes=$inspection.totalBytes; builderVersion=$inspection.builderVersion
        }
    } finally {
        try { [IO.File]::Delete($temporary) } catch { }
    }
}
