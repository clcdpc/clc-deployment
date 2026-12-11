param([string] $ToolkitRoot, [string] $SharedRevision, [string] $Work, [string] $PublishRoot, [string] $Scenario)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/ReleaseHttp.ps1"

if (Get-Command Assert-ClcPathComponent -ErrorAction SilentlyContinue) {
    throw 'Packaging must start without consumer-side private helpers.'
}
$env:GH_TOKEN = 'fixture-token'
$env:GITHUB_OUTPUT = Join-Path $Work 'outputs.txt'
$producerAttempt = if ($Scenario -ceq 'full-rerun') { 2 } else { 1 }
$currentAttempt = $producerAttempt
$artifactId = 455 + $producerAttempt
$repo = 'example/portal'
$sourceCommit = 'a' * 40
$tag = 'v1.2.3-dev.1'
$integration = @{protected=$true; commit=@{sha=('b' * 40)}}
$config = @{
    contractVersion=3; requiredToolkitContractVersion=3; applicationId='probe'; repository=$repo
    integrationBranch='master'; devRuntimeEnvironment='Production'; orchestration=@{sharedRevision=$SharedRevision}
    producer=@{workflowPath='.github/workflows/release.yml'; job='package'}
}
$configPath = Join-Path $Work 'release.json'
$configBytes = [Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json -Depth 6 -Compress))
[IO.File]::WriteAllBytes($configPath, $configBytes)
Add-Type -TypeDefinition @"
using System.Reflection;
[assembly: AssemblyMetadata("Clc.ApplicationId", "probe")]
[assembly: AssemblyMetadata("Clc.ReleaseId", "v1-2-3-dev-1")]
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
    Add-JsonResponse @{object=@{type='commit'; sha=$sourceCommit}}
    $global:ClcReleaseFixtureHttp.Enqueue(404, $null, [byte[]]::new(0))
}
function Add-ProducerResponses {
    Add-SourceResponses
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
        -QualifiedPublishRoot $PublishRoot -SdkVersion '10.0.403' -ValidationEntryPoint 'Probe.dll' -OutputDirectory (Join-Path $Work 'package')
    if ($package.packageContractVersion -ne 3 -or $package.releaseId -cne 'v1-2-3-dev-1') { throw 'Unexpected packaged release identity.' }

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
        id=987; tag_name=$tag; target_commitish=$sourceCommit; draft=$false; immutable=$true; prerelease=$true
        assets=@(@{id=654; name='release.zip'; size=$archiveBytes.Length; state='uploaded'; digest=('sha256:' + $package.archiveSha256)})
    }
    $blob = 'f' * 40
    $stages = switch ($Scenario) {
        'retry-publication' { 'Release-fail','Release','Route' }
        'retry-deployment' { 'Release','Route','Deploy-fail','Deploy' }
        default { 'Release','Route' }
    }
    $env:CLC_FIXTURE_HOST_CALLS=Join-Path $Work 'host-calls.txt'
    $assetStorage=if ($Scenario -ceq 'retry-publication') {'https://results-receiver.actions.githubusercontent.com/package'}
        else {'https://release-assets.githubusercontent.com/package'}
    foreach ($stage in $stages) {
        $action=$stage.Split('-')[0]
        $fail=$stage.EndsWith('-fail')
        $env:GITHUB_OUTPUT=Join-Path $Work "$stage-outputs.txt"
        $producerOutputs=if ($action -ceq 'Release') { $packageOutputs } else { $publicationOutputs }
        $workflow = if ($action -ceq 'Release') { 'release' } else { 'deploy' }
        $claims = @{
            iss='https://token.actions.githubusercontent.com'; aud='clc-deployment'; repository=$repo; event_name='push'
            workflow_sha=$sourceCommit; workflow_ref="$repo/$($config.producer.workflowPath)@refs/tags/$tag"
            job_workflow_sha=$SharedRevision; job_workflow_ref="clcdpc/clc-deployment/.github/workflows/application-$workflow.yml@$SharedRevision"
            run_id='123'; run_attempt=[string]$currentAttempt
        }
        $deployInputs=@{}
        if ($action -ceq 'Deploy') {
            $claims.environment=$routeOutputs.environment
            $deployInputs=@{ExpectedRuntimeAccount='fixture-runtime';ExpectedConfigurationBlob=$routeOutputs.configuration_blob}
            $producerOutputs=$publicationOutputs.Clone()
            $producerOutputs.artifact_id=$routeOutputs.artifact_id
            $env:CLC_FIXTURE_HOST_FAILURE=[string][int]$fail
        }
        Add-JsonResponse @{type='file'; encoding='base64'; size=$configBytes.Length; content=[Convert]::ToBase64String($configBytes); sha=$blob}
        Add-JsonResponse $integration
        Add-SourceResponses
        Add-ProducerResponses
        $global:ClcReleaseFixtureHttp.Enqueue(302, 'https://fixture.blob.core.windows.net/artifact', [byte[]]::new(0))
        $global:ClcReleaseFixtureHttp.Enqueue(200, $null, $transportBytes)
        Add-ProducerResponses
        if ($fail -and $action -ceq 'Release') { $global:ClcReleaseFixtureHttp.Enqueue(503,$null,[byte[]]::new(0)) }
        elseif ($action -ceq 'Release' -and $Scenario -ceq 'retry-publication') {
            $global:ClcReleaseFixtureHttp.Enqueue(404,$null,[byte[]]::new(0))
            $next='<https://api.github.com/repositories/123/releases?per_page=100&page=2>; rel="next"'
            $firstPage=[Text.Encoding]::UTF8.GetBytes('[{"id":986,"tag_name":"v1.2.2"}]')
            $global:ClcReleaseFixtureHttp.Enqueue(200,$null,$firstPage,$next)
            Add-JsonResponse @($published)
        }
        else { Add-JsonResponse $published }
        if ($action -ceq 'Release' -and -not $fail) {
            $global:ClcReleaseFixtureHttp.Enqueue(302, $assetStorage, [byte[]]::new(0))
            $global:ClcReleaseFixtureHttp.Enqueue(200, $null, $archiveBytes)
        }

        $directory = Join-Path $Work $stage
        $claimsJson = $claims | ConvertTo-Json -Compress
        try {
            $result = & "$ToolkitRoot/tools/release/Invoke-ClcApplicationWorkflow.ps1" -Action $action -ClaimsJson $claimsJson `
                -Repository $repo -Reference $tag -SourceCommit $sourceCommit -RunId $producerOutputs.producer_run_id `
                -RunAttempt $producerOutputs.producer_run_attempt -ArtifactId $producerOutputs.artifact_id -OutputDirectory $directory @deployInputs
        } catch {
            if (-not $fail) { throw }
            if ($action -ceq 'Release' -and $_.Exception.Message -cne "GitHub request refused: GET /repos/$repo/releases/tags/$tag; status 503.") { throw }
            if ($action -ceq 'Deploy' -and $_.Exception.Message -notlike 'Deployment failed. Inspect retained local host evidence*') { throw }
            $currentAttempt++
            continue
        }
        if ($fail) { throw 'The simulated downstream failure was ignored.' }
        if ($action -ceq 'Release') {
            $publicationOutputs=ConvertFrom-StringData ([IO.File]::ReadAllText($env:GITHUB_OUTPUT))
        }
        if ($action -ceq 'Route') {
            $routeOutputs=ConvertFrom-StringData ([IO.File]::ReadAllText($env:GITHUB_OUTPUT))
        }
        if ($action -ceq 'Deploy' -and $result.status -cne 'Deployed') { throw 'Expected successful deployment retry.' }
        if ($action -ceq 'Release' -and ($result.status -cne 'Preserved' -or $result.releaseId -ne 987)) {
            throw 'The shared publisher did not preserve the exact immutable release.'
        }
        if ((Get-FileHash -LiteralPath (Join-Path $directory 'artifact/release.zip')).Hash -ine $package.archiveSha256 -or
            $global:ClcReleaseFixtureHttp.Responses.Count -ne 0) { throw 'The hosted job did not complete artifact verification.' }
    }
    if ($Scenario -ceq 'retry-deployment') {
        $calls=[IO.File]::ReadAllLines($env:CLC_FIXTURE_HOST_CALLS)
        if ($calls.Count -ne 2 -or $calls[0] -cne $package.archiveSha256 -or $calls[1] -cne $package.archiveSha256) {
            throw 'The deployment retry did not pass the identical verified archive to the host.'
        }
    }
    $outputs = [IO.File]::ReadAllLines((Join-Path $Work 'Route-outputs.txt'))
    foreach ($expected in @('deploy=true', "configuration_blob=$blob", "artifact_id=$artifactId", 'target_id=probe-dev', 'environment=probe-dev')) {
        if ($expected -cnotin $outputs) { throw "Missing routing output $expected." }
    }
    $http = $global:ClcReleaseFixtureHttp
    $attemptUrl="https://api.github.com/repos/$repo/actions/runs/123/attempts/$producerAttempt"
    $attemptRequests=@($http.RequestUris | Where-Object { $_.Contains('/attempts/') })
    if ($attemptRequests.Count -ne 4*$stages.Count -or @($attemptRequests | Where-Object { $_ -cnotin @($attemptUrl,"$attemptUrl/jobs?per_page=100&page=1") }).Count) {
        throw 'Qualification did not use the retained producer attempt at both checks.'
    }
    if (@($http.RequestMethods | Where-Object { $_ -cne 'GET' }).Count -ne 0) { throw 'The fixture attempted to mutate the release.' }
    $redirectAccept = @{
        'https://fixture.blob.core.windows.net/artifact' = 'application/vnd.github+json'
        $assetStorage = 'application/octet-stream'
    }
    foreach ($path in $redirectAccept.Keys) {
        $index = $http.RequestUris.IndexOf($path)
        if ($index -lt 1 -or $http.AuthorizationValues[$index] -or $http.AcceptValues[$index - 1] -cne $redirectAccept[$path]) {
            throw 'Download request differed from the expected media type or credential boundary.'
        }
    }
    Write-Output 'Offline release execution verified.'
} finally {
    $global:ClcReleaseFixtureHttp.Dispose()
}
