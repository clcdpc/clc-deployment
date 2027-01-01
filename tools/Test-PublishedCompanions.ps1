[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SourceCommit,
    [Parameter(Mandatory)][string] $DotnetPath,
    [Parameter(Mandatory)][string] $ToolsRoot,
    [Parameter(Mandatory)][string] $OutputRoot
)
. "$PSScriptRoot/Distribution.Common.ps1"
. "$PSScriptRoot/SharedReleasePublisher.Common.ps1"
$root=Split-Path $PSScriptRoot
$policy=Get-DistCompatibility $root $SourceCommit
$repo='clcdpc/clc-deployment'
if ([IO.Path]::Exists($OutputRoot)) { throw 'Choose a new compatibility output directory.' }

function Get-PublishedAsset($Release,[string] $Name,[long] $Limit) {
    $assets=@($Release.assets | Where-Object name -EQ $Name)
    if ($assets.Count -ne 1 -or $assets[0].name -cne $Name) { throw "Missing or ambiguous release asset $Name." }
    $uri="https://github.com/$repo/releases/download/$($Release.tag_name)/$Name"
    $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$uri)
    $response=Send-SharedReleaseHttpRequest -Client $client -Request $request -AllowedRedirectHosts @('release-assets.githubusercontent.com','objects.githubusercontent.com')
    try {
        if ([int]$response.StatusCode -ne 200) { throw "Could not download release asset $Name." }
        $bytes=Read-SharedReleaseBoundedResponseBytes -Content $response.Content -MaximumBytes $Limit
        if ($assets[0].digest -cne "sha256:$(Get-DistHash $bytes)") { throw "GitHub digest mismatch for $Name." }
        return ,$bytes
    } finally { $response.Dispose() }
}

$client=New-SharedReleaseHttpClient
$originalPackages=$env:NUGET_PACKAGES
try {
    foreach ($item in $policy.packages) {
        $version=$item.version
        $tag=$item.releaseTag
        $work=[IO.Directory]::CreateDirectory((Join-Path $OutputRoot $version)).FullName
        $name="$($policy.packageId).$version.nupkg"
        $release=gh api "repos/$repo/releases/tags/$tag" | ConvertFrom-Json -AsHashtable
        if ($LASTEXITCODE -or !$release -or $release.immutable -isnot [bool] -or !$release.immutable -or $release.draft -or
            $release.tag_name -cne $tag -or $release.target_commitish -cne $item.sourceCommit) {
            throw "Expected immutable $tag at $($item.sourceCommit)."
        }
        $manifest=Read-DistJson (Get-PublishedAsset $release 'release-manifest.json' 4194304)
        $legacy=$tag -ceq "v$version"
        $format=if ($legacy) { 1 } else { 2 }
        if ($manifest.formatVersion -isnot [long] -or $manifest.formatVersion -ne $format -or
            (!$legacy -and $manifest.component -cne 'companion') -or $manifest.repository -cne $repo -or
            $manifest.tag -cne $tag -or $manifest.sourceCommit -cne $item.sourceCommit -or $manifest.version -cne $version -or
            $manifest.companion.file -cne $name -or $manifest.companion.packageId -cne $policy.packageId -or
            $manifest.companion.packageVersion -cne $version -or $manifest.companion.sourceCommit -cne $item.sourceCommit -or
            $manifest.companion.sha256 -cne $item.githubSha256 -or $manifest.companion.nuGetContentHashSha512 -cne $item.nuGetContentHashSha512) {
            throw "Release manifest does not establish companion $version."
        }
        $original=Get-PublishedAsset $release $name 268435456
        $signed=Get-SharedReleasePublishedNuGetPackage -Client $client -PackageVersion $version
        $asset=Join-Path $work 'original.nupkg'
        $package=Join-Path $work $name
        [IO.File]::WriteAllBytes($asset,$original)
        if (!$signed -or (Get-DistHash $original) -cne $item.githubSha256 -or (Get-DistHash $signed) -cne $item.nugetSha256 -or
            [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData($original)) -cne $item.nuGetContentHashSha512 -or
            !(Test-SharedReleaseNuGetPackage $asset $signed $policy.packageId $version $item.sourceCommit)) {
            throw "GitHub and NuGet package evidence differs for $version."
        }
        [IO.File]::WriteAllBytes($package,$signed)
        & $DotnetPath nuget verify $package --all | Out-Host
        if ($LASTEXITCODE) { throw "NuGet signature verification failed for $version." }
        $details=& "$PSScriptRoot/Test-ClcDeploymentAspNetCore.ps1" -DotnetPath $DotnetPath -PackagePath $package -ReleaseVersion $version -SourceCommit $item.sourceCommit -OutputRoot $work
        if ($details.nuGetContentHashSha512 -cne $item.nuGetContentHashSha512 -or $details.packageSha256 -cne $item.nugetSha256) {
            throw "Tested companion bytes or NuGet content hash differ for $version."
        }
        $env:NUGET_PACKAGES=$originalPackages
        & "$root/tests/Test-ConsumerMetadata.ps1" -DotnetPath $DotnetPath -Feed $details.packageFeed -Version $version -Work (Join-Path $work 'metadata') | Out-Host
        & "$root/tests/Test-ExampleIntegration.ps1" -DotnetPath $DotnetPath -Feed $details.packageFeed -ToolsRoot $ToolsRoot -Work (Join-Path $work 'examples') -Companion $item | Out-Host
        $env:NUGET_PACKAGES=$originalPackages
        Write-Host "Qualified $name from $($item.sourceCommit) with toolkit $SourceCommit. NuGet SHA-256 $($item.nugetSha256)."
    }
} finally {
    $env:NUGET_PACKAGES=$originalPackages
    $client.Dispose()
}
return $policy
