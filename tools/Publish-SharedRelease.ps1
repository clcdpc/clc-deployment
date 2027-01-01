[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $RepositoryRoot,
    [Parameter(Mandatory)][string] $BundleRoot,
    [Parameter(Mandatory)][string] $Tag,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string] $ExpectedManifestSha256,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SourceCommit,
    [Parameter(Mandatory)][ValidatePattern('^clc-release-[a-f0-9]{40}-[1-9][0-9]*$')][string] $ArtifactName,
    [Parameter(Mandatory)][ValidateRange(1,[long]::MaxValue)][long] $ProducerRunId,
    [Parameter(Mandatory)][ValidateRange(1,1000)][int] $ProducerRunAttempt,
    [Parameter(Mandatory)][ValidatePattern('^clcdpc/clc-deployment$')][string] $Repository,
    [switch] $PreflightOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root=[IO.Path]::GetFullPath($RepositoryRoot)
$bundle=[IO.Path]::GetFullPath($BundleRoot)
. (Join-Path $PSScriptRoot 'Distribution.Common.ps1')
. (Join-Path $PSScriptRoot 'SharedReleasePublisher.Common.ps1')
$identity=& (Join-Path $PSScriptRoot 'Test-SharedReleaseArtifacts.ps1') -RepositoryRoot $root -BundleRoot $bundle -ExpectedManifestSha256 $ExpectedManifestSha256 -Tag $Tag -SourceCommit $SourceCommit -ArtifactName $ArtifactName -ProducerRunId $ProducerRunId -ProducerRunAttempt $ProducerRunAttempt
$manifest=$identity.manifest
$publishPackage=$manifest.component -ceq 'companion'
$component=$manifest[$manifest.component]
$componentPath=Join-Path $bundle $component.file
$manifestPath=Join-Path $bundle 'release-manifest.json'
$version=$manifest.version
$prerelease=$version.Contains('-')

if ($Repository -cne 'clcdpc/clc-deployment') { throw 'Shared release publication is restricted to the configured repository.' }

$githubToken=$env:GH_TOKEN
if ([string]::IsNullOrWhiteSpace($githubToken)) { throw 'The GitHub release token is unavailable.' }

$githubClient=New-SharedReleaseHttpClient
$githubClient.Timeout=[TimeSpan]::FromMinutes(10)
$nugetClient=$null
try {
    $githubClient.DefaultRequestHeaders.UserAgent.ParseAdd('clc-deployment-release/1')

    function Get-GitHubJson([string] $Method,[string] $Path,$Body=$null,[switch] $NotFoundIsNull,
        [Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None,[hashtable] $PageInfo) {
        $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method),'https://api.github.com'+$Path)
        try {
            $request.Headers.Accept.ParseAdd('application/vnd.github+json')
            $request.Headers.Add('X-GitHub-Api-Version','2022-11-28')
            if ($null -ne $Body) { $request.Content=[Net.Http.StringContent]::new(($Body | ConvertTo-Json -Depth 12 -Compress),[Text.Encoding]::UTF8,'application/json') }
            $response=Send-SharedReleaseHttpRequest -Client $githubClient -Request $request -GitHubToken $githubToken -GitHubAuthorization -AllowedRedirectHosts @('api.github.com') -CancellationToken $CancellationToken
            try {
                if ($NotFoundIsNull -and [int]$response.StatusCode -eq 404) { return $null }
                if (-not $response.IsSuccessStatusCode -or ($Method -ceq 'GET' -and [int]$response.StatusCode -ne 200)) { throw 'GitHub release API request failed.' }
                if ($null -ne $PageInfo -and $response.Headers.Contains('Link')) { $PageInfo.link=$response.Headers.GetValues('Link') -join ', ' }
                $responseBytes=Read-SharedReleaseBoundedResponseBytes -Content $response.Content -MaximumBytes 4194304 -CancellationToken $CancellationToken
                $text=[Text.UTF8Encoding]::new($false,$true).GetString($responseBytes)
                $json=$text | ConvertFrom-Json -AsHashtable -DateKind String -NoEnumerate
                if ($null -eq $json) { throw 'GitHub returned an empty JSON response.' }
                return ,$json
            } finally { $response.Dispose() }
        } finally { $request.Dispose() }
    }
    $assetHash={
        param($asset)
        Get-SharedReleaseGitHubAssetHash $githubClient $Repository $githubToken $asset 268435456
    }
    $githubIdentity=@{repository=$Repository;tag=$Tag;sourceCommit=$SourceCommit;prerelease=$prerelease}
    $githubAssets=@(
        @{name='release-manifest.json';path=$manifestPath;length=(Get-Item -LiteralPath $manifestPath).Length;sha256=$identity.manifestSha256},
        @{name=$component.file;path=$componentPath;length=(Get-Item -LiteralPath $componentPath).Length;sha256=$component.sha256}
    )
    function Upload-ReleaseAsset($Release,[string] $Path) {
        $name=[IO.Path]::GetFileName($Path)
        $uploadBase=[string]$Release.upload_url
        if ($uploadBase -notmatch '\Ahttps://uploads\.github\.com/repos/clcdpc/clc-deployment/releases/[1-9][0-9]*/assets\{\?name,label\}\z') { throw 'GitHub Release upload endpoint is invalid.' }
        $uri=$uploadBase.Substring(0,$uploadBase.IndexOf('{',[StringComparison]::Ordinal))+'?name='+[Uri]::EscapeDataString($name)
        $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,$uri)
        try {
            $assetStream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
            $request.Content=[Net.Http.StreamContent]::new($assetStream)
            if ($assetStream.Length -gt 268435456) { throw 'Release asset exceeds the publication bound.' }
            $request.Content.Headers.ContentType=[Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
            $request.Content.Headers.ContentLength=$assetStream.Length
            $response=Send-SharedReleaseHttpRequest -Client $githubClient -Request $request -GitHubToken $githubToken -GitHubAuthorization -AllowedRedirectHosts @('uploads.github.com')
            try { if (-not $response.IsSuccessStatusCode) { throw 'GitHub Release asset upload failed; the draft release can be retried after inspection.' } }
            finally { $response.Dispose() }
        } finally { $request.Dispose() }
    }

    $existing=$null
    $nuGetResult='intentionally-omitted'
    if ($publishPackage) {
        $nugetClient=New-SharedReleaseHttpClient
        $existing=Get-SharedReleasePublishedNuGetPackage $nugetClient $version
        if ($null -ne $existing -and !(Test-SharedReleaseNuGetPackage $componentPath $existing $component.packageId $version $SourceCommit)) {
            throw 'NuGet already contains a different package. Inspect the retained evidence.'
        }
        $nuGetResult=if ($null -eq $existing) { 'version-not-downloadable' } else { 'already-published-identical' }
    }
    $release=Get-SharedReleaseByTag $Repository $Tag {
        param($path,$token,$pageInfo)
        Get-GitHubJson GET $path -NotFoundIsNull -CancellationToken $token -PageInfo $pageInfo
    }
    if ($null -ne $release) {
        $null=Assert-SharedReleaseGitHubAssets $release $githubIdentity $githubAssets $assetHash -AllowMissing:$release.draft -RequireImmutable
        if (!$release.draft -and $publishPackage -and !$existing) { throw 'Published release lacks a downloadable NuGet package. Inspect before retrying.' }
    }
    if ($PreflightOnly) {
        [pscustomobject]@{preflightComplete=$true;nuGet=$nuGetResult;tag=$Tag;version=$version
            githubRelease=$(if (!$release) {'absent'} elseif ($release.draft) {'draft-compatible'} else {'published-identical-assets'})}
        return
    }
    $publication=@{
        Identity=$githubIdentity;Assets=$githubAssets;AssetHash=$assetHash;RequireImmutable=$true
        Api={param($method,$path,$body,[Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None,[hashtable] $PageInfo)
            Get-GitHubJson $method $path $body -NotFoundIsNull:($method -ceq 'GET') -CancellationToken $CancellationToken -PageInfo $PageInfo}
        Upload={param($release,$asset) Upload-ReleaseAsset $release $asset.path}
    }
    if (!$publishPackage) {
        $supported=$manifest.compatibility.packages.version -join ', '
        $publication.ReleaseNotes="Toolkit only. Supported Clc.Deployment.AspNetCore versions are $supported. No NuGet publication. Consumers already on a supported package can update the toolkit and workflow SHA pins together and retain their package references and dependency locks. See https://github.com/$Repository/blob/$SourceCommit/docs/releasing.md"
    } else {
        $publication.ReleaseNotes="Clc.Deployment.AspNetCore $version only. Toolkit support requires a separate reviewed compatibility update."
        $dotnetPath=$env:CLC_RELEASE_DOTNET
        if (![IO.File]::Exists($dotnetPath)) { throw 'The pinned .NET SDK executable is unavailable for NuGet verification.' }
        if (!$existing) {
            $key=$env:CLC_NUGET_API_KEY
            if ([string]::IsNullOrWhiteSpace($key)) { throw 'The NuGet trusted publishing action did not provide its temporary key.' }
            # Keep the exact tested bytes in a verified draft through indexing and retries.
            $draft=Invoke-SharedReleaseGitHubPublication @publication -StageOnly
            if ($draft.status -cne 'Staged') { throw 'Publication raced a completed release. Retry after inspecting it.' }
            $push={
                param([string] $Path,[string] $ApiKey,[string] $DotnetExecutable)
                $stream=[IO.File]::OpenRead($Path)
                try {
                    if ((Get-FileHash -InputStream $stream).Hash -ine $component.sha256) { throw 'Package bytes changed before NuGet publication.' }
                    $null=& $DotnetExecutable nuget push $Path --api-key $ApiKey --source 'https://api.nuget.org/v3/index.json' 2>&1
                    return [int]$LASTEXITCODE
                } finally { $stream.Dispose() }
            }
            $nuGetResult=Invoke-SharedReleaseNuGetPublication $componentPath $component.packageId $version $SourceCommit $nugetClient $push $key $dotnetPath
            for ($attempt=0; $attempt -lt 20 -and !$existing; $attempt++) {
                if ($attempt) { Start-Sleep -Seconds 15 }
                $existing=Get-SharedReleasePublishedNuGetPackage $nugetClient $version
            }
            if (!$existing) { throw 'NuGet indexing pending. Retry the failed publication job using the retained bundle.' }
        }
        if (!(Test-SharedReleaseNuGetPackage $componentPath $existing $component.packageId $version $SourceCommit)) {
            throw 'NuGet package differs from the tested bytes. Retain the draft for inspection.'
        }
        $download=Join-Path ([IO.Path]::GetTempPath()) ("clc-verified-" + [guid]::NewGuid() + '.nupkg')
        try {
            [IO.File]::WriteAllBytes($download,$existing)
            & $dotnetPath nuget verify $download --all | Out-Host
            if ($LASTEXITCODE -or (Get-DistNuGetContentHash $dotnetPath $download) -cne $component.nuGetContentHashSha512) {
                throw 'NuGet signature or content hash verification failed.'
            }
        } finally { [IO.File]::Delete($download) }
        $nuGetResult='published-and-verified'
    }
    $githubResult=Invoke-SharedReleaseGitHubPublication @publication
    [pscustomobject]@{nuGet=$nuGetResult;githubRelease=$githubResult.status;tag=$Tag;version=$version}
} finally {
    $githubClient.Dispose()
    if ($nugetClient) { $nugetClient.Dispose() }
}
