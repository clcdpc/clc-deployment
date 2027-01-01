[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $RepositoryRoot,
    [Parameter(Mandatory)][string] $Tag,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SourceCommit,
    [Parameter(Mandatory)][string] $DotnetPath,
    [Parameter(Mandatory)][string] $ToolsRoot,
    [Parameter(Mandatory)][string] $BundleRoot,
    [Parameter(Mandatory)][ValidateRange(1,[long]::MaxValue)][long] $ProducerRunId,
    [Parameter(Mandatory)][ValidateRange(1,1000)][int] $ProducerRunAttempt,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{1,64}$')][string] $ProducerJob,
    [Parameter(Mandatory)][ValidatePattern('^clc-release-[a-f0-9]{40}-[1-9][0-9]*$')][string] $ArtifactName
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root=[IO.Path]::GetFullPath($RepositoryRoot)
$bundle=[IO.Path]::GetFullPath($BundleRoot)
. (Join-Path $PSScriptRoot 'SharedRelease.Common.ps1')
$tagIdentity=& (Join-Path $PSScriptRoot 'Test-SharedReleaseTag.ps1') -RepositoryRoot $root -Tag $Tag -SourceCommit $SourceCommit
$version=$tagIdentity.version
Assert-DistLocalPath $bundle
if ([IO.Directory]::Exists($bundle) -or [IO.File]::Exists($bundle) -or -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($bundle))) {
    throw 'Release bundle output must be a new directory with an existing parent.'
}

$work=$bundle+'.work-'+[guid]::NewGuid().ToString('N')
Assert-DistLocalPath $work
if ([IO.Directory]::Exists($work) -or [IO.File]::Exists($work)) { throw 'Release work directory already exists.' }
$null=[IO.Directory]::CreateDirectory($work)

if ($ProducerJob -cne 'foundation' -or $ArtifactName -cne "clc-release-$SourceCommit-$ProducerRunAttempt") {
    throw 'Expected the exact foundation job and release artifact.'
}
if ($tagIdentity.component -ceq 'toolkit') {
    $policy=& "$PSScriptRoot/Test-PublishedCompanions.ps1" -SourceCommit $SourceCommit -DotnetPath $DotnetPath -ToolsRoot $ToolsRoot -OutputRoot (Join-Path $work 'published')
    $name="Clc.Deployment-$version.zip"
    $path=Join-Path $work $name
    $built=& "$PSScriptRoot/New-ToolkitDistribution.ps1" -RepositoryRoot $root -SourceCommit $SourceCommit -OutputPath $path -ReleaseVersion $version
    $digest=$built.distributionSha256
    $extracted=& "$PSScriptRoot/Expand-ToolkitDistribution.ps1" -ArchivePath $path -ExpectedSha256 $digest -ExpectedSourceCommit $SourceCommit -ExpectedVersion $version -DestinationRoot (Join-Path $work 'extracted')
    $null=Test-ModuleManifest -Path $extracted.moduleManifestPath
    if (($policy | ConvertTo-Json -Depth 12 -Compress) -cne ($extracted.identity.compatibility | ConvertTo-Json -Depth 12 -Compress)) {
        throw 'Toolkit compatibility differs from the qualified packages.'
    }
    Write-Host 'Toolkit only. Companion publication intentionally omitted.'
} else {
    $tested=& "$PSScriptRoot/Test-ClcDeploymentAspNetCore.ps1" -DotnetPath $DotnetPath -OutputRoot $work -SourceCommit $SourceCommit -ReleaseVersion $version
    $name=$tested.package
    $path=Join-Path $tested.packageFeed $name
    $digest=$tested.packageSha256
    & "$root/tests/Test-ConsumerMetadata.ps1" -DotnetPath $DotnetPath -Feed $tested.packageFeed -Version $version -Work (Join-Path $work 'metadata') | Out-Host
}

[void][IO.Directory]::CreateDirectory($bundle)
[IO.File]::Copy($path,(Join-Path $bundle $name),$false)
$manifest=Get-SharedReleaseManifest $tagIdentity $root $bundle $ArtifactName $ProducerRunId $ProducerRunAttempt
if ($manifest[$tagIdentity.component].sha256 -cne $digest) { throw 'Copied release bytes differ from the tested artifact.' }
$manifestBytes=[Text.Encoding]::UTF8.GetBytes(($manifest | ConvertTo-Json -Depth 12 -Compress))
[IO.File]::WriteAllBytes((Join-Path $bundle 'release-manifest.json'),$manifestBytes)
$manifestHash=Get-DistHash $manifestBytes
$null=& "$PSScriptRoot/Test-SharedReleaseArtifacts.ps1" -RepositoryRoot $root -BundleRoot $bundle -ExpectedManifestSha256 $manifestHash -Tag $Tag -SourceCommit $SourceCommit -ArtifactName $ArtifactName -ProducerRunId $ProducerRunId -ProducerRunAttempt $ProducerRunAttempt
if ($env:GITHUB_OUTPUT) { "manifest_sha256=$manifestHash" | Out-File -LiteralPath $env:GITHUB_OUTPUT -Append -Encoding utf8 }
[pscustomobject]$manifest
