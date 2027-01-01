[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $RepositoryRoot,
    [Parameter(Mandatory)][string] $BundleRoot,
    [Parameter(Mandatory)][string] $Tag,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string] $ExpectedManifestSha256,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SourceCommit,
    [Parameter(Mandatory)][ValidatePattern('^clc-release-[a-f0-9]{40}-[1-9][0-9]*$')][string] $ArtifactName,
    [Parameter(Mandatory)][ValidateRange(1,[long]::MaxValue)][long] $ProducerRunId,
    [Parameter(Mandatory)][ValidateRange(1,1000)][int] $ProducerRunAttempt
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SharedRelease.Common.ps1')
$root=[IO.Path]::GetFullPath($RepositoryRoot)
$bundle=[IO.Path]::GetFullPath($BundleRoot)
$tagIdentity=& (Join-Path $PSScriptRoot 'Test-SharedReleaseTag.ps1') -RepositoryRoot $root -Tag $Tag -SourceCommit $SourceCommit
$null=Get-DistPathFacts $bundle -Directory
$expected=Get-SharedReleaseManifest $tagIdentity $root $bundle $ArtifactName $ProducerRunId $ProducerRunAttempt
$name=$expected[$tagIdentity.component].file
$files=@(Get-ChildItem -LiteralPath $bundle -Force)
if ($files.Count -ne 2 -or $files.Name -cnotcontains $name -or $files.Name -cnotcontains 'release-manifest.json') {
    throw 'Release bundle contains missing or unexpected files.'
}
$manifestPath=Join-Path $bundle 'release-manifest.json'
$null=Get-DistPathFacts $manifestPath
# Format 2 is emitted once as compact, ordered UTF-8 JSON. Compare the exact
# serialization, including JSON types, job identity and compatibility entries.
$bytes=Read-DistFileBytes $manifestPath
$canonical=[Text.Encoding]::UTF8.GetBytes(($expected | ConvertTo-Json -Depth 12 -Compress))
if ((Get-DistHash $bytes) -cne $ExpectedManifestSha256 -or ![Linq.Enumerable]::SequenceEqual[byte]($canonical,$bytes)) {
    throw 'Release manifest differs from the verified component, bytes, producer or compatibility evidence.'
}
[pscustomobject]@{verified=$true;manifest=$expected;manifestSha256=(Get-DistHash $bytes)}
