param([string] $ToolkitRoot, [string] $SharedRevision, [string] $Work, [string] $PublishRoot, [string] $Scenario)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/ReleaseHttp.ps1"

if (Get-Command Assert-ClcPathComponent -ErrorAction SilentlyContinue) {
    throw 'Packaging must start without consumer-side private helpers.'
}
$env:GH_TOKEN = 'fixture-token'
$env:GITHUB_STEP_SUMMARY=Join-Path $Work 'summary.md'
$env:GITHUB_OUTPUT = Join-Path $Work 'outputs.txt'
$producerAttempt = if ($Scenario -ceq 'full-rerun') { 2 } else { 1 }
$currentAttempt = $producerAttempt
$artifactId = 455 + $producerAttempt
$repo = 'example/portal'
$sourceCommit = 'a' * 40
$tag = switch ($Scenario) {
    'production' { 'v1.2.3' }
    'beta' { 'v1.2.3-beta.1' }
    'rc' { 'v1.2.3-rc.1' }
    default { 'v1.2.3-dev.1' }
}
$releaseId=$tag.Replace('.','-')
$env:GITHUB_REPOSITORY=$repo
$env:GITHUB_REPOSITORY_ID='12345'
$env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID=if ($Scenario -ceq 'private') { '12345' }
$integration = @{protected=($Scenario -cne 'private'); commit=@{sha=('b' * 40)}}
$config = @{
    contractVersion=4; requiredToolkitContractVersion=4; applicationId='probe'; repository=$repo
    integrationBranch='master'; devRuntimeEnvironment='Production'; orchestration=@{sharedRevision=$SharedRevision}
    producer=@{workflowPath='.github/workflows/release.yml'; job='package'}
}
$configPath = Join-Path $Work 'release.json'
$configBytes = [Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json -Depth 6 -Compress))
[IO.File]::WriteAllBytes($configPath, $configBytes)
Add-Type -TypeDefinition @"
using System.Reflection;
[assembly: AssemblyMetadata("Clc.ApplicationId", "probe")]
[assembly: AssemblyMetadata("Clc.ReleaseId", "$releaseId")]
[assembly: AssemblyMetadata("Clc.SourceCommit", "$sourceCommit")]
[assembly: AssemblyMetadata("Clc.IdentityKind", "Release")]
public sealed class ReleaseProbe {}
"@ -OutputAssembly (Join-Path $PublishRoot 'Probe.dll')

function Add-JsonResponse($Body) {
    $data = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10 -Compress))
    $global:ClcReleaseFixtureHttp.Enqueue(200, $null, $data)
}
function Add-SourceResponses {
    Add-JsonResponse $integration
    if (-not $integration.protected) {
        Add-JsonResponse @{full_name=$repo;id=12345;private=$true;visibility='private'}
    }
    Add-JsonResponse @{object=@{type='commit'; sha=$sourceCommit}}
    if ($Scenario -ceq 'production') {
        Add-JsonResponse @{status='ahead';merge_base_commit=@{sha=$sourceCommit}}
    } else {
        $global:ClcReleaseFixtureHttp.Enqueue(404, $null, [byte[]]::new(0))
    }
}
function Add-ProducerResponses {
    $status = if ($currentAttempt -eq $producerAttempt) { 'in_progress' } else { 'completed' }
    $conclusion = if ($status -ceq 'completed') { 'failure' }
    Add-JsonResponse @{
        id=123; run_attempt=$producerAttempt; status=$status; conclusion=$conclusion; head_sha=$sourceCommit
        repository=@{full_name=$repo}; head_repository=@{full_name=$repo}; path=$config.producer.workflowPath
        event='push'; head_branch=$tag; run_started_at='2026-11-13T00:00:00Z'
    }
    Add-JsonResponse @{jobs=@(@{
        name='package'; status='completed'; conclusion='success'; head_sha=$sourceCommit; run_id=123
        started_at='2026-11-13T00:00:01Z'; completed_at='2026-11-13T00:10:00Z'
    })}
    Add-JsonResponse $artifact
}

$global:ClcReleaseFixtureHttp = [ClcReleaseTests.RecordingHandler]::new()
try {
    Add-SourceResponses
    $package = & "$ToolkitRoot/tools/release/New-ClcApplicationPackage.ps1" -ConfigurationPath $configPath -SourceRoot $Work `
        -Reference $tag -SourceCommit $sourceCommit -SharedSourceCommit $SharedRevision -RunId 123 -RunAttempt $producerAttempt `
        -QualifiedPublishRoot $PublishRoot -SdkVersion (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../tools/sdk.lock.json') | ConvertFrom-Json).version -ApplicationEntryPoint 'Probe.dll' -OutputDirectory (Join-Path $Work 'package')
    if ($package.packageContractVersion -ne 4 -or $package.releaseId -cne $releaseId) { throw 'Unexpected packaged release identity.' }

    $packageOutputs=ConvertFrom-StringData ((Get-Content $env:GITHUB_OUTPUT | Where-Object { $_ -like 'producer_run_*=*' }) -join "`n")
    $packageOutputs.artifact_id=$artifactId # actions/upload-artifact output
    $transportPath = Join-Path $Work 'transport.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory([IO.Path]::GetDirectoryName($package.archivePath), $transportPath, [IO.Compression.CompressionLevel]::NoCompression, $false)
    $transportBytes = [IO.File]::ReadAllBytes($transportPath)
    $artifact = @{
        id=$artifactId; expired=$false; name="clc-package-$sourceCommit-123-$producerAttempt"; workflow_run=@{id=123; head_sha=$sourceCommit}
        digest=('sha256:' + (Get-FileHash -LiteralPath $transportPath).Hash.ToLowerInvariant())
        size_in_bytes=$transportBytes.Length; created_at='2026-11-13T00:05:00Z'
    }
    $archiveBytes = [IO.File]::ReadAllBytes($package.archivePath)
    $published = @{
        id=987; tag_name=$tag; target_commitish=$sourceCommit; draft=$false; immutable=$true; prerelease=($Scenario -cne 'production')
        assets=@(@{id=654; name='release.zip'; size=$archiveBytes.Length; state='uploaded'; digest=('sha256:' + $package.archiveSha256)})
    }
    $blob = 'f' * 40
    $stages = switch ($Scenario) {
        { $_ -cin 'beta','rc','production' } { 'Release','Route' }
        'private' { 'Release','Route-broad','Route','Deploy-environment','Deploy-account','Deploy-mutable','Deploy' }
        'retry-publication' { 'Release-fail','Release','Route' }
        'retry-deployment' { 'Release','Route','Deploy-fail','Deploy' }
        default { 'Release','Route','Deploy' }
    }
    $env:CLC_FIXTURE_HOST_CALLS=Join-Path $Work 'host-calls.txt'
    $assetStorage=if ($Scenario -ceq 'retry-publication') {'https://results-receiver.actions.githubusercontent.com/package'}
        else {'https://release-assets.githubusercontent.com/package'}
    $publicationOutputs=$null
    $routeOutputs=$null
    $beginAttempts=0
    foreach ($stage in $stages) {
        $action=$stage.Split('-')[0]
        $fail=$stage.EndsWith('-fail')
        $env:GITHUB_OUTPUT=Join-Path $Work "$stage-outputs.txt"
        $claims = @{
            iss='https://token.actions.githubusercontent.com'; aud='clc-deployment'; repository=$repo; event_name='push'
            workflow_sha=$sourceCommit; workflow_ref="$repo/$($config.producer.workflowPath)@refs/tags/$tag"
            job_workflow_sha=$SharedRevision; job_workflow_ref="clcdpc/clc-deployment/.github/workflows/application-release.yml@$SharedRevision"
            run_id='123'; run_attempt=[string]$currentAttempt
        }
        $env:BROAD_HOSTNAME=if ($stage -eq 'Route-broad') { 'true' } else { 'false' }
        $env:CLC_HOSTNAME=if ($action -eq 'Deploy' -and $Scenario -eq 'private') { 'private.example.org' }
        $env:CLC_HTTPS_BINDINGS=$null
        $env:CLC_FIXTURE_EXPECTED_HOSTNAME=$env:CLC_HOSTNAME
        $parameters=@{}
        if ($action -ceq 'Release') {
            $beginAttempts++
            $parameters=@{RunId=$packageOutputs.producer_run_id;RunAttempt=$packageOutputs.producer_run_attempt;ArtifactId=$packageOutputs.artifact_id}
        } else { $parameters.ExpectedSha256=$publicationOutputs.archive_sha256 }
        if ($action -ceq 'Deploy') {
            $claims.environment=$routeOutputs.environment
            $parameters.ExpectedRuntimeAccount='fixture-runtime'
            $parameters.ExpectedConfigurationBlob=$routeOutputs.configuration_blob
        }
        # Exercise private admission with valid source evidence but a different
        # OIDC environment, missing target variable or mutable publication.
        $expectedRejection=switch ($stage) {
            'Route-broad' { '*CLC_HOSTNAME*' }
            'Deploy-environment' { $claims.environment='probe-production'; '*lacks the authorized configuration*' }
            'Deploy-account' { $parameters.ExpectedRuntimeAccount=''; '*lacks the authorized configuration*' }
            'Deploy-mutable' { '*needs an immutable published GitHub release*' }
        }
        Add-JsonResponse @{type='file'; encoding='base64'; size=$configBytes.Length; content=[Convert]::ToBase64String($configBytes); sha=$blob}
        Add-SourceResponses
        if ($action -ceq 'Release') {
            Add-ProducerResponses
            $global:ClcReleaseFixtureHttp.Enqueue(302, 'https://fixture.blob.core.windows.net/artifact', [byte[]]::new(0))
            $global:ClcReleaseFixtureHttp.Enqueue(200, $null, $transportBytes)
        }
        if ($fail -and $action -ceq 'Release') {
            $global:ClcReleaseFixtureHttp.Enqueue(503,$null,[byte[]]::new(0))
        } elseif ($action -ceq 'Release' -and $Scenario -ceq 'retry-publication') {
            $global:ClcReleaseFixtureHttp.Enqueue(404,$null,[byte[]]::new(0))
            $next='<https://api.github.com/repositories/123/releases?per_page=100&page=2>; rel="next"'
            $firstPage=[Text.Encoding]::UTF8.GetBytes('[{"id":986,"tag_name":"v1.2.2"}]')
            $global:ClcReleaseFixtureHttp.Enqueue(200,$null,$firstPage,$next)
            Add-JsonResponse @($published)
        } elseif ($stage -ceq 'Deploy-mutable') {
            $mutable=$published.Clone()
            $mutable.immutable=$false
            Add-JsonResponse $mutable
        } else { Add-JsonResponse $published }

        if ($fail -and $action -ceq 'Deploy') {
            $global:ClcReleaseFixtureHttp.Enqueue(503,$null,[byte[]]::new(0))
        } elseif ($action -cin @('Deploy','Release') -and -not $fail -and -not $expectedRejection) {
            $global:ClcReleaseFixtureHttp.Enqueue(302, $assetStorage, [byte[]]::new(0))
            $global:ClcReleaseFixtureHttp.Enqueue(200, $null, $archiveBytes)
        }

        $directory=Join-Path $Work $stage
        try {
            $result=& "$ToolkitRoot/tools/release/Invoke-ClcApplicationWorkflow.ps1" -Action $action -ClaimsJson ($claims | ConvertTo-Json -Compress) -Repository $repo -Reference $tag -SourceCommit $sourceCommit -OutputDirectory $directory @parameters
        } catch {
            if ($expectedRejection) {
                if ($_.Exception.Message -notlike $expectedRejection -or $global:ClcReleaseFixtureHttp.Responses.Count -or
                    [IO.File]::Exists($env:CLC_FIXTURE_HOST_CALLS) -or [IO.File]::Exists($env:GITHUB_OUTPUT)) { throw }
                continue
            }
            if (-not $fail) { throw }
            if ($action -ceq 'Release' -and $_.Exception.Message -cne "GitHub request refused: GET /repos/$repo/releases/tags/$tag; status 503.") { throw }
            if ($action -ceq 'Deploy' -and $_.Exception.Message -notlike 'Clc.ReleaseDownloadFailed*') { throw }
            $currentAttempt++
            continue
        }
        if ($fail -or $expectedRejection) { throw "The simulated failure at $stage was ignored." }
        if ($action -ceq 'Release') {
            $publicationOutputs=ConvertFrom-StringData ([IO.File]::ReadAllText($env:GITHUB_OUTPUT))
            if ($result.status -cne 'Preserved' -or $result.releaseId -ne 987 -or $publicationOutputs.archive_sha256 -cne $package.archiveSha256) {
                throw 'The shared publisher did not preserve the exact immutable release.'
            }
        }
        if ($action -ceq 'Route') {
            $routeOutputs=ConvertFrom-StringData ([IO.File]::ReadAllText($env:GITHUB_OUTPUT))
            if ([IO.File]::Exists((Join-Path $directory 'release.zip'))) { throw 'Routing unexpectedly downloaded the release archive.' }
        }
        if ($action -ceq 'Deploy' -and $result.status -cne 'Deployed') { throw 'Expected successful deployment.' }
        if ($global:ClcReleaseFixtureHttp.Responses.Count -ne 0) { throw 'The job did not consume its GitHub fixture responses.' }
    }
    if ($Scenario -ceq 'retry-deployment') {
        $calls=[IO.File]::ReadAllLines($env:CLC_FIXTURE_HOST_CALLS)
        if ($calls.Count -ne 1 -or $calls[0] -cne $package.archiveSha256) {
            throw 'The deployment retry did not pass the identical verified archive to the host.'
        }
    }
    if ($Scenario -cin 'beta','rc') {
        if ($routeOutputs.Count -ne 1 -or $routeOutputs.deploy -cne 'false') { throw 'Artifact-only route exposed a deployment.' }
    } else {
        $suffix=if ($Scenario -ceq 'production') { 'production' } else { 'dev' }
        if ($routeOutputs.deploy -cne 'true' -or $routeOutputs.configuration_blob -cne $blob -or
            $routeOutputs.runner_group -cne "clc-deployment-$suffix" -or $routeOutputs.target_id -cne "probe-$suffix" -or
            $routeOutputs.environment -cne "probe-$suffix") {
            throw 'Missing or incorrect routing outputs.'
        }
    }
    $http=$global:ClcReleaseFixtureHttp
    if ($Scenario -ceq 'private' -and [IO.File]::ReadAllText($env:GITHUB_STEP_SUMMARY) -notlike '*Preserve*https://private.example.org/health/ready*') {
        throw 'Deployment summary did not report the configured endpoint.'
    }
    if ($Scenario -ceq 'private' -and @($http.RequestUris | Where-Object { $_ -ceq "https://api.github.com/repos/$repo" }).Count -ne (1 + $stages.Count)) {
        throw 'Package, release, route and deploy must independently verify the current private repository.'
    }
    $attemptUrl="https://api.github.com/repos/$repo/actions/runs/123/attempts/$producerAttempt"
    $attemptRequests=@($http.RequestUris | Where-Object { $_.Contains('/attempts/') })
    if ($attemptRequests.Count -ne 2*$beginAttempts -or @($attemptRequests | Where-Object { $_ -cnotin @($attemptUrl,"$attemptUrl/jobs?per_page=100&page=1") }).Count) {
        throw 'Only publication may query the retained producer attempt.'
    }
    if (@($http.RequestUris | Where-Object { $_ -like '*/actions/artifacts/*/zip' }).Count -ne $beginAttempts) {
        throw 'Only publication may download the original Actions artifact.'
    }
    if (@($http.RequestMethods | Where-Object { $_ -cne 'GET' }).Count -ne 0) { throw 'The fixture attempted to mutate the release.' }
    $redirectAccept=@{
        'https://fixture.blob.core.windows.net/artifact'='application/vnd.github+json'
        $assetStorage='application/octet-stream'
    }
    foreach ($path in $redirectAccept.Keys) {
        $index=$http.RequestUris.IndexOf($path)
        if ($index -lt 1 -or $http.AuthorizationValues[$index] -or $http.AcceptValues[$index-1] -cne $redirectAccept[$path]) {
            throw 'Download request differed from the expected media type or credential boundary.'
        }
    }
    Write-Output 'Offline release execution verified.'
} finally { $global:ClcReleaseFixtureHttp.Dispose() }
