Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function New-SharedReleaseHttpClient {
    [CmdletBinding()]
    param([Net.Http.HttpMessageHandler] $Handler)

    if ($null -eq $Handler) {
        $Handler = [Net.Http.HttpClientHandler]::new()
        $Handler.AllowAutoRedirect = $false
        return [Net.Http.HttpClient]::new($Handler)
    }
    return [Net.Http.HttpClient]::new($Handler,$false)
}

function Send-SharedReleaseHttpRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Net.Http.HttpClient] $Client,
        [Parameter(Mandatory)][Net.Http.HttpRequestMessage] $Request,
        [string] $GitHubToken,
        [ValidatePattern('^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$')][string] $Repository = 'clcdpc/clc-deployment',
        [switch] $GitHubAuthorization,
        [switch] $AllowActionsStorageRedirect,
        [string[]] $AllowedRedirectHosts = @(),
        [ValidateRange(0,5)][int] $MaximumRedirects = 5,
        [Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None
    )

    if ($AllowActionsStorageRedirect -and ($Request.Method -cne [Net.Http.HttpMethod]::Get -or $Request.RequestUri.Host -cne 'api.github.com' -or
        $Request.RequestUri.AbsolutePath -cnotmatch ('\A/repos/'+[regex]::Escape($Repository)+'/actions/artifacts/[1-9][0-9]*/zip\z'))) { throw 'Actions storage redirects require an exact artifact download endpoint.' }
    $activeRequest = $Request
    for ($redirect = 0; ; $redirect++) {
        $uri = $activeRequest.RequestUri
        if ($null -eq $uri -or -not $uri.IsAbsoluteUri -or $uri.Scheme -cne 'https' -or
            -not $uri.IsDefaultPort -or -not [string]::IsNullOrEmpty($uri.UserInfo)) {
            $activeRequest.Dispose()
            throw 'Release service request URI must use HTTPS without user information or a custom port.'
        }

        $activeRequest.Headers.Authorization = $null
        if ($GitHubAuthorization) {
            if ([string]::IsNullOrWhiteSpace($GitHubToken)) {
                $activeRequest.Dispose()
                throw 'GitHub authorization token is unavailable.'
            }
            $isGitHubApiHost = $uri.Host -ceq 'api.github.com'
            $isGitHubUploadHost = $uri.Host -ceq 'uploads.github.com'
            $repositoryPath='/repos/'+$Repository+'/'
            if ($isGitHubApiHost -and -not $uri.AbsolutePath.StartsWith($repositoryPath,[StringComparison]::Ordinal) -and
                -not ($activeRequest.Method -ceq [Net.Http.HttpMethod]::Get -and $uri.AbsolutePath -ceq "/repos/$Repository")) {
                $activeRequest.Dispose()
                throw 'GitHub authorization is restricted to the configured repository API.'
            }
            if ($isGitHubUploadHost -and
                ($activeRequest.Method -cne [Net.Http.HttpMethod]::Post -or $uri.AbsolutePath -cnotmatch ('\A'+[regex]::Escape($repositoryPath)+'releases/[1-9][0-9]*/assets\z'))) {
                $activeRequest.Dispose()
                throw 'GitHub authorization is restricted to the configured release upload endpoint.'
            }
            if (-not $isGitHubApiHost -and -not $isGitHubUploadHost) {
                # GitHub documents Azure blob endpoints for artifact downloads:
                # https://docs.github.com/en/actions/reference/runners/self-hosted-runners
                # A signed redirect never receives the GitHub bearer token;
                # downloaded bytes still require the authenticated API digest.
                $redirectHostAllowed = $redirect -gt 0 -and $AllowActionsStorageRedirect -and $uri.Host -cmatch '^[a-z0-9-]+\.blob\.core\.windows\.net$'
                if ($redirect -gt 0) {
                    foreach ($allowedHost in $AllowedRedirectHosts) {
                        if ($uri.Host.Equals($allowedHost,[StringComparison]::OrdinalIgnoreCase)) { $redirectHostAllowed = $true; break }
                    }
                }
                if (-not $redirectHostAllowed) {
                    $activeRequest.Dispose()
                    if ($redirect -gt 0) { throw 'Release service redirect destination is not allowlisted for GitHub asset access.' }
                    throw 'GitHub authorization is restricted to the configured GitHub API hosts.'
                }
            } else {
                $activeRequest.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$GitHubToken)
            }
        }

        $response = $null
        try {
            $response = $Client.SendAsync($activeRequest,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$CancellationToken).GetAwaiter().GetResult()
            if ([int]$response.StatusCode -notin @(301,302,303,307,308)) {
                $activeRequest.Dispose()
                return $response
            }
            if ($activeRequest.Method -cne [Net.Http.HttpMethod]::Get -or $redirect -ge $MaximumRedirects -or $null -eq $response.Headers.Location) {
                $response.Dispose()
                $activeRequest.Dispose()
                throw 'Release service redirect is unsupported or exceeds its bound.'
            }

            $location = $response.Headers.Location
            $nextUri = if ($location.IsAbsoluteUri) { $location } else { [Uri]::new($uri,$location) }
            $allowed = $AllowActionsStorageRedirect -and $nextUri.Host -cmatch '^[a-z0-9-]+\.blob\.core\.windows\.net$'
            foreach ($allowedHost in $AllowedRedirectHosts) {
                if ($nextUri.Host.Equals($allowedHost,[StringComparison]::OrdinalIgnoreCase)) { $allowed = $true; break }
            }
            if (-not $nextUri.IsAbsoluteUri -or $nextUri.Scheme -cne 'https' -or -not $nextUri.IsDefaultPort -or
                -not [string]::IsNullOrEmpty($nextUri.UserInfo) -or -not $allowed) {
                $response.Dispose()
                $activeRequest.Dispose()
                throw 'Release service redirect destination is not allowlisted.'
            }

            $response.Dispose()
            $activeRequest.Dispose()
            $activeRequest = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$nextUri)
        } catch {
            if ($null -ne $response) { $response.Dispose() }
            $activeRequest.Dispose()
            throw
        }
    }
}

function Read-SharedReleaseBoundedResponseBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Net.Http.HttpContent] $Content,[Parameter(Mandatory)][ValidateRange(1,[long]::MaxValue)][long] $MaximumBytes,
        [Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None)

    if ($Content.Headers.ContentLength -gt $MaximumBytes) { throw 'Release service response exceeds its byte bound.' }
    $inputStream = $null
    $outputStream = [IO.MemoryStream]::new()
    $timeout = [Threading.CancellationTokenSource]::CreateLinkedTokenSource($CancellationToken)
    try {
        $timeout.CancelAfter([TimeSpan]::FromMinutes(5))
        $inputStream = $Content.ReadAsStreamAsync($timeout.Token).GetAwaiter().GetResult()
        $buffer = [byte[]]::new(65536)
        while (($count = $inputStream.ReadAsync($buffer,0,$buffer.Length,$timeout.Token).GetAwaiter().GetResult()) -gt 0) {
            if ($count -gt ($MaximumBytes - $outputStream.Length)) { throw 'Release service response exceeds its byte bound.' }
            $outputStream.Write($buffer,0,$count)
        }
        $timeout.Token.ThrowIfCancellationRequested()
        if ($null -ne $Content.Headers.ContentLength -and $outputStream.Length -ne $Content.Headers.ContentLength) { throw 'Release service response differs from its Content-Length.' }
        return ,$outputStream.ToArray()
    } finally {
        $timeout.Dispose()
        $outputStream.Dispose()
        if ($null -ne $inputStream) { $inputStream.Dispose() }
    }
}

function Get-SharedReleaseResponseHash {
    param([Net.Http.HttpContent] $Content,[long] $ExpectedSize,[Threading.CancellationToken] $CancellationToken,
        [IO.FileStream] $Destination)

    $length=$Content.Headers.ContentLength
    if ($null -ne $length -and $length -ne $ExpectedSize) { throw 'Download Content-Length differs from the verified size.' }
    $hash=[Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    $inputStream=$null
    try {
        $inputStream=$Content.ReadAsStreamAsync($CancellationToken).GetAwaiter().GetResult()
        $buffer=[byte[]]::new(65536)
        $total=0L
        while (($count=$inputStream.ReadAsync($buffer,0,$buffer.Length,$CancellationToken).GetAwaiter().GetResult()) -gt 0) {
            if ($count -gt ($ExpectedSize-$total)) { throw 'Download exceeds its qualified size.' }
            if ($null -ne $Destination) { $Destination.Write($buffer,0,$count) }
            $hash.AppendData($buffer,0,$count)
            $total+=$count
        }
        $CancellationToken.ThrowIfCancellationRequested()
        if ($total -ne $ExpectedSize) { throw 'Download is truncated.' }
        return [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
    } finally {
        if ($null -ne $inputStream) { $inputStream.Dispose() }
        $hash.Dispose()
    }
}

function Copy-SharedReleaseArtifactResponse {
    [CmdletBinding()]
    param([Net.Http.HttpContent] $Content,[Parameter(Mandatory)][IO.FileStream] $Destination,
        [ValidateRange(1,1073741824)][long] $ExpectedSize,
        [TimeSpan] $Timeout = [TimeSpan]::FromMinutes(5))

    $deadline=[Threading.CancellationTokenSource]::new($Timeout)
    try { return Get-SharedReleaseResponseHash $Content $ExpectedSize $deadline.Token $Destination }
    finally { $deadline.Dispose() }
}

function Get-SharedReleaseGitHubAssetHash {
    param([Net.Http.HttpClient] $Client,[string] $Repository,[string] $GitHubToken,$Asset,
        [ValidateRange(1,1073741824)][long] $MaximumBytes,[TimeSpan] $Timeout = [TimeSpan]::FromMinutes(5),
        [switch] $AllowActionsResultsRedirect)

    if (($Asset.id -isnot [int] -and $Asset.id -isnot [long]) -or $Asset.id -le 0) { throw 'GitHub release asset ID is invalid.' }
    if (($Asset.size -isnot [int] -and $Asset.size -isnot [long]) -or $Asset.size -lt 0 -or $Asset.size -gt $MaximumBytes) { throw 'GitHub release asset size exceeds its bound or is invalid.' }
    $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,'https://api.github.com/repos/'+$Repository+'/releases/assets/'+$Asset.id)
    $deadline=[Threading.CancellationTokenSource]::new($Timeout)
    try {
        $request.Headers.Accept.ParseAdd('application/octet-stream')
        $request.Headers.Add('X-GitHub-Api-Version','2022-11-28')
        $redirectHosts=@('api.github.com','release-assets.githubusercontent.com','objects.githubusercontent.com')
        if ($AllowActionsResultsRedirect) { $redirectHosts+='results-receiver.actions.githubusercontent.com' }
        $response=Send-SharedReleaseHttpRequest -Client $Client -Request $request -Repository $Repository -GitHubToken $GitHubToken -GitHubAuthorization `
            -AllowedRedirectHosts $redirectHosts -CancellationToken $deadline.Token
        try {
            if ($response.StatusCode -ne [Net.HttpStatusCode]::OK -or $response.Content.Headers.Contains('Content-Range')) {
                throw 'Expected a complete GitHub Release asset response.'
            }
            return Get-SharedReleaseResponseHash $response.Content $Asset.size $deadline.Token
        } finally { $response.Dispose() }
    } finally { $request.Dispose(); $deadline.Dispose() }
}

function Get-SharedReleasePublishedNuGetPackage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Net.Http.HttpClient] $Client,[Parameter(Mandatory)][string] $PackageVersion)

    $flatVersion = $PackageVersion.ToLowerInvariant()
    $uri = 'https://api.nuget.org/v3-flatcontainer/clc.deployment.aspnetcore/' + [Uri]::EscapeDataString($flatVersion) + '/clc.deployment.aspnetcore.' + [Uri]::EscapeDataString($flatVersion) + '.nupkg'
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$uri)
    try {
        $response = Send-SharedReleaseHttpRequest -Client $Client -Request $request -AllowedRedirectHosts @('api.nuget.org','globalcdn.nuget.org')
        try {
            if ([int]$response.StatusCode -eq 404) { return $null }
            if (-not $response.IsSuccessStatusCode) { throw 'Could not inspect the existing NuGet package version.' }
            return ,(Read-SharedReleaseBoundedResponseBytes -Content $response.Content -MaximumBytes 268435456)
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Get-SharedReleasePackageEntryDigests {
    [CmdletBinding()]
    param([Parameter(Mandatory)][byte[]] $PackageBytes)

    if ($PackageBytes.Length -eq 0 -or $PackageBytes.Length -gt 268435456) { throw 'NuGet package exceeds its bounded size.' }
    $memory = [IO.MemoryStream]::new($PackageBytes,$false)
    $archive = $null
    try {
        $archive = [IO.Compression.ZipArchive]::new($memory,[IO.Compression.ZipArchiveMode]::Read,$true)
        if ($archive.Entries.Count -lt 1 -or $archive.Entries.Count -gt 20000) { throw 'NuGet package contains an invalid entry count.' }
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $digests = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
        $signaturePresent = $false
        [long]$total = 0
        foreach ($entry in $archive.Entries) {
            if (-not $names.Add($entry.FullName)) { throw 'NuGet package contains a duplicate entry.' }
            $isSignature = $entry.FullName -ceq '.signature.p7s'
            if ($isSignature) {
                if ($entry.Length -le 0 -or $entry.Length -gt 16777216) { throw 'NuGet package signature entry has an invalid size.' }
                $signaturePresent = $true
            } else {
                if ($entry.Length -gt 268435456 -or $entry.Length -gt (1073741824 - $total)) { throw 'NuGet package contents exceed their bounded size.' }
                $total += $entry.Length
            }

            $inputStream = $entry.Open()
            $hash = if ($isSignature) { $null } else { [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256) }
            try {
                [long]$readTotal = 0
                $buffer = [byte[]]::new(65536)
                while (($count = $inputStream.Read($buffer,0,$buffer.Length)) -gt 0) {
                    if ($count -gt ($entry.Length - $readTotal)) { throw 'NuGet package entry exceeded its declared length.' }
                    $readTotal += $count
                    if ($null -ne $hash) { $hash.AppendData($buffer,0,$count) }
                }
                if ($readTotal -ne $entry.Length) { throw 'NuGet package entry length differs from its ZIP directory.' }
                if ($null -ne $hash) { $digests.Add($entry.FullName,[Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()) }
            } finally {
                $inputStream.Dispose()
                if ($null -ne $hash) { $hash.Dispose() }
            }
        }
        return [pscustomobject]@{ digests=$digests; signaturePresent=$signaturePresent }
    } finally {
        if ($null -ne $archive) { $archive.Dispose() }
        $memory.Dispose()
    }
}

function Get-SharedReleaseNuGetIdentityFromBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory)][byte[]] $PackageBytes)

    $path = Join-Path ([IO.Path]::GetTempPath()) ('clc-nuget-verify-' + [guid]::NewGuid().ToString('N') + '.nupkg')
    try {
        [IO.File]::WriteAllBytes($path,$PackageBytes)
        return Get-DistNuGetPackageIdentity $path
    } finally {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
}

function Test-SharedReleaseNuGetPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $ExpectedPackagePath,
        [Parameter(Mandatory)][byte[]] $PublishedPackageBytes,
        [Parameter(Mandatory)][string] $ExpectedPackageId,
        [Parameter(Mandatory)][string] $ExpectedVersion,
        [Parameter(Mandatory)][string] $ExpectedSourceCommit
    )

    $expectedIdentity = Get-DistNuGetPackageIdentity $ExpectedPackagePath
    $publishedIdentity = Get-SharedReleaseNuGetIdentityFromBytes $PublishedPackageBytes
    foreach ($field in @('id','version','licenseType','licenseExpression','repositoryType','repositoryUrl','repositoryCommit')) {
        if ([string]$expectedIdentity.$field -cne [string]$publishedIdentity.$field) { return $false }
    }
    if ($expectedIdentity.id -cne $ExpectedPackageId -or $expectedIdentity.version -cne $ExpectedVersion -or
        $expectedIdentity.repositoryCommit -cne $ExpectedSourceCommit) { return $false }

    $expectedBytes = Read-DistFileBytes $ExpectedPackagePath 268435456
    $expectedContents = Get-SharedReleasePackageEntryDigests $expectedBytes
    $publishedContents = Get-SharedReleasePackageEntryDigests $PublishedPackageBytes
    if (-not $publishedContents.signaturePresent) { return $false }
    if ($expectedContents.digests.Count -ne $publishedContents.digests.Count) { return $false }
    foreach ($entryName in $expectedContents.digests.Keys) {
        if (-not $publishedContents.digests.ContainsKey($entryName) -or
            $expectedContents.digests[$entryName] -cne $publishedContents.digests[$entryName]) { return $false }
    }
    return $true
}

function Invoke-SharedReleaseNuGetPublication {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $PackagePath,
        [Parameter(Mandatory)][string] $PackageId,
        [Parameter(Mandatory)][string] $Version,
        [Parameter(Mandatory)][string] $SourceCommit,
        [Parameter(Mandatory)][Net.Http.HttpClient] $NuGetClient,
        [Parameter(Mandatory)][scriptblock] $PushPackage,
        [string] $ApiKey,
        [string] $DotnetPath
    )

    $existing = Get-SharedReleasePublishedNuGetPackage -Client $NuGetClient -PackageVersion $Version
    if ($null -ne $existing) {
        if (-not (Test-SharedReleaseNuGetPackage -ExpectedPackagePath $PackagePath -PublishedPackageBytes $existing -ExpectedPackageId $PackageId -ExpectedVersion $Version -ExpectedSourceCommit $SourceCommit)) {
            throw 'NuGet already contains this version with different identity or package contents; refusing publication.'
        }
        return 'already-published-identical'
    }

    $pushExit = [int](& $PushPackage $PackagePath $ApiKey $DotnetPath)
    # A successful push means NuGet accepted these exact bytes. Its asynchronous
    # signing/indexing is verified by the publisher before it completes the draft.
    if ($pushExit -eq 0) { return 'submitted-processing' }

    # A retry can race an earlier accepted upload. Never treat an unavailable
    # version or a duplicate response as proof that its contents match.
    $confirmed = Get-SharedReleasePublishedNuGetPackage -Client $NuGetClient -PackageVersion $Version
    if ($null -ne $confirmed) {
        if (-not (Test-SharedReleaseNuGetPackage -ExpectedPackagePath $PackagePath -PublishedPackageBytes $confirmed -ExpectedPackageId $PackageId -ExpectedVersion $Version -ExpectedSourceCommit $SourceCommit)) {
            throw 'NuGet contains different identity or package contents for this version; refusing to continue.'
        }
        return 'already-published-identical'
    }
    throw 'NuGet package push failed and its version is not downloadable for verification. If an earlier upload is still processing, retry after it becomes available.'
}

# The tag endpoint does not expose draft releases. Locate a resumable draft in
# the release collection, then use its ID throughout asset upload/publication.
function Get-SharedReleaseByTag {
    param([string] $Repository,[string] $Tag,[scriptblock] $GetJson,[TimeSpan] $Timeout = [TimeSpan]::FromMinutes(5))
    $deadline=[Threading.CancellationTokenSource]::new($Timeout)
    try {
        $path='/repos/'+$Repository+'/releases'
        $release=& $GetJson ($path+'/tags/'+[Uri]::EscapeDataString($Tag)) $deadline.Token
        $deadline.Token.ThrowIfCancellationRequested()
        if ($null -ne $release) {
            if (-not [string]::Equals($release.tag_name,$Tag,[StringComparison]::Ordinal)) { throw 'Existing release source or classification conflicts with the requested tag.' }
            return $release
        }
        # Keep one ID per continued page to catch cycles, and the previous page's IDs to detect overlap.
        $pageStarts=[Collections.Generic.HashSet[long]]::new()
        $previousPage=[Collections.Generic.HashSet[long]]::new()
        for ($page=1; ; $page++) {
            $pageInfo=@{link=$null}
            $releases=& $GetJson ($path+'?per_page=100&page='+$page) $deadline.Token $pageInfo
            if ($releases -isnot [array] -or $releases.Count -gt 100) { throw 'Expected a bounded GitHub releases array.' }
            # Read the advertised continuation without following a URL supplied in the header.
            $nextLinks=[regex]::Matches([string]$pageInfo.link,'(?i)<([^<>]+)>\s*;\s*rel\s*=\s*"next"')
            if ($nextLinks.Count -gt 0) {
                if ($nextLinks.Count -ne 1 -or $nextLinks[0].Groups[1].Value -cnotmatch ('[?&]page='+($page+1)+'(?:&|$)')) {
                    throw 'GitHub release pagination advertised an unexpected next page. Retry the lookup.'
                }
                if ($releases.Count -eq 0) { throw 'GitHub release pagination returned an empty page with a next link. Retry the lookup.' }
            }
            $pageIds=[Collections.Generic.HashSet[long]]::new()
            $match=$null
            foreach ($item in $releases) {
                if ($item -isnot [Collections.IDictionary] -or ($item['id'] -isnot [int] -and $item['id'] -isnot [long]) -or $item.id -le 0 -or
                    $item['tag_name'] -isnot [string] -or [string]::IsNullOrEmpty($item.tag_name)) { throw 'Malformed GitHub release in the collection.' }
                if (-not $pageIds.Add($item.id) -or $previousPage.Contains($item.id) -or $pageStarts.Contains($item.id)) { throw 'GitHub release pagination repeated a release. Retry the lookup.' }
                if ([string]::Equals($item.tag_name,$Tag,[StringComparison]::Ordinal)) {
                    if ($null -ne $match) { throw 'Multiple GitHub releases match the tag.' }
                    $match=$item
                }
            }
            $deadline.Token.ThrowIfCancellationRequested()
            if ($null -ne $match) { return $match }
            if ($releases.Count -lt 100 -and $nextLinks.Count -eq 0) { return $null }
            $null=$pageStarts.Add($releases[0].id)
            $previousPage=$pageIds
        }
    } catch {
        if ($deadline.IsCancellationRequested) { throw 'GitHub release lookup deadline exceeded. Retry after inspecting the release.' }
        throw
    } finally { $deadline.Dispose() }
}
function Get-SharedReleaseById {
    param([string] $Repository,[long] $ReleaseId,[scriptblock] $GetJson)
    if ($ReleaseId -le 0) { throw 'GitHub release ID is invalid.' }
    $release=& $GetJson ('/repos/'+$Repository+'/releases/'+$ReleaseId)
    if ($null -ne $release -and (($release.id -isnot [long] -and $release.id -isnot [int]) -or $release.id -ne $ReleaseId)) { throw 'GitHub release ID changed during verification.' }
    return $release
}

function Assert-SharedReleaseGitHubAssets {
    param($Release,$Identity,$Assets,[scriptblock] $AssetHash,[switch] $AllowMissing,[switch] $RequireImmutable)
    $prerelease=$Identity.prerelease
    if ($null -eq $Release -or -not [string]::Equals($Release.tag_name,$Identity.tag,[StringComparison]::Ordinal) -or $Release.target_commitish -cne $Identity.sourceCommit -or $Release.prerelease -isnot [bool] -or $Release.prerelease -ne $prerelease -or $Release.draft -isnot [bool]) { throw 'Existing release source or classification conflicts.' }
    # Drafts remain writable until publication. Every published observation,
    # including a race winner, must carry actual API Boolean evidence.
    if ($RequireImmutable -and -not $Release.draft) {
        $immutable=$null
        if ($Release -is [Collections.IDictionary]) { $immutable=$Release['immutable'] } else {
            $property=$Release.PSObject.Properties['immutable']; if ($null -ne $property) { $immutable=$property.Value }
        }
        if ($immutable -isnot [bool] -or -not $immutable) { throw 'Published application release must report Boolean immutable=true; retain it for operator inspection.' }
    }
    if ($Release.assets -isnot [array]) { throw 'GitHub release asset list is incomplete. Inspect the retained release.' }
    $expected=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($asset in $Assets) {
        if (-not $seen.Add($asset.name)) { throw 'Duplicate expected asset name.' }
        $expected.Add($asset.name,$asset)
    }
    $seen.Clear()
    foreach ($asset in $Release.assets) {
        if ($asset.name -isnot [string] -or -not $seen.Add($asset.name) -or -not $expected.ContainsKey($asset.name)) {
            throw ('Existing release asset name conflicts with the verified set. Inspect the release. Expected exact names are '+($expected.Keys -join ', ')+'.')
        }
    }
    if (-not $AllowMissing -and $seen.Count -ne $expected.Count) { throw 'Completed release is missing expected assets.' }
    foreach ($asset in $Release.assets) {
        if ($asset.size -ne $expected[$asset.name].length -or (& $AssetHash $asset) -cne $expected[$asset.name].sha256) { throw 'Existing release assets conflict with verified bytes. Inspect the retained release.' }
    }
    return @($Assets | Where-Object {-not $seen.Contains($_.name)})
}

function Invoke-SharedReleaseGitHubPublication {
    param($Identity,$Assets,[scriptblock] $Api,[scriptblock] $AssetHash,[scriptblock] $Upload,[switch] $RequireImmutable,
        [switch] $StageOnly,[string] $ReleaseNotes='Verified application release. Publication does not authorize deployment.')
    $repo=$Identity.repository
    if ($repo -cnotmatch '^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$' -or $Identity.sourceCommit -cnotmatch '^[a-f0-9]{40}$' -or $Identity.prerelease -isnot [bool]) { throw 'Publication identity is invalid.' }
    if ($Assets.Count -lt 1 -or $Assets.Count -gt 8) { throw 'Publication requires a bounded asset set.' }
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($asset in $Assets) {
        if ($asset.name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$' -or $asset.sha256 -cnotmatch '^[a-f0-9]{64}$' -or -not $names.Add($asset.name)) { throw 'Publication asset identity is invalid.' }
        $file=Get-Item -LiteralPath $asset.path
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not [string]::Equals($file.Name,$asset.name,[StringComparison]::Ordinal) -or $file.Length -ne $asset.length -or $file.Length -gt 1073741824 -or (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $asset.sha256) { throw 'Publication input bytes changed.' }
    }
    $get={
        param($path,[Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None,[hashtable] $PageInfo)
        & $Api GET $path $null -CancellationToken $CancellationToken -PageInfo $PageInfo
    }
    $release=Get-SharedReleaseByTag $repo $Identity.tag $get
    if ($null -eq $release) {
        $body=@{tag_name=$Identity.tag;target_commitish=$Identity.sourceCommit;name=$Identity.tag;draft=$true;prerelease=($Identity.prerelease);body=$ReleaseNotes}
        try { $release=& $Api POST ('/repos/'+$repo+'/releases') $body }
        catch { $release=Get-SharedReleaseByTag $repo $Identity.tag $get; if ($null -eq $release) { throw 'Release creation failed; retry after inspecting retained evidence.' } }
    }
    $missing=@(Assert-SharedReleaseGitHubAssets $release $Identity $Assets $AssetHash -AllowMissing:$release.draft -RequireImmutable:$RequireImmutable)
    if (-not $release.draft) { return @{status='Preserved';releaseId=$release.id} }
    foreach ($asset in $missing) {
        if (-not $release.draft) { return @{status='Preserved';releaseId=$release.id} }
        try { & $Upload $release $asset }
        catch { Write-Verbose 'Upload failed. Checking the release for a matching concurrent upload.' }
        $release=Get-SharedReleaseById $repo $release.id $get
        $remaining=@(Assert-SharedReleaseGitHubAssets $release $Identity $Assets $AssetHash -AllowMissing:$release.draft -RequireImmutable:$RequireImmutable)
        if (@($remaining | Where-Object { [string]::Equals($_.name,$asset.name,[StringComparison]::Ordinal) }).Count -gt 0) { throw 'Asset upload failed; compatible draft retained.' }
    }
    if ($missing.Count -eq 0) {
        # A resumed complete draft has had no upload to trigger a fresh observation by ID.
        $release=Get-SharedReleaseById $repo $release.id $get
        $null=Assert-SharedReleaseGitHubAssets $release $Identity $Assets $AssetHash -RequireImmutable:$RequireImmutable
    } elseif ($remaining.Count -gt 0) { throw 'Draft is missing expected assets after upload. Inspect the retained release.' }
    if ($StageOnly -and $release.draft) { return @{status='Staged';releaseId=$release.id} }
    if ($release.draft) {
        $releaseId=$release.id
        $patchFailed=$false
        try { $null=& $Api PATCH ('/repos/'+$repo+'/releases/'+$releaseId) @{draft=$false;prerelease=($Identity.prerelease)} }
        catch {
            if (-not $RequireImmutable) { throw }
            $patchFailed=$true
        }
        $release=Get-SharedReleaseById $repo $releaseId $get
        if ($patchFailed -and ($null -eq $release -or $release.draft)) { throw 'Release publication failed; compatible draft retained.' }
        $null=Assert-SharedReleaseGitHubAssets $release $Identity $Assets $AssetHash -RequireImmutable:$RequireImmutable
        if ($release.draft) { throw 'Release publication remains incomplete.' }
    }
    return @{status='Published';releaseId=$release.id}
}
