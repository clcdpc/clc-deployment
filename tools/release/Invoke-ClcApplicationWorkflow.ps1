[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Route','Release','Deploy')][string] $Action,
    [Parameter(Mandatory)][string] $ClaimsJson,
    [Parameter(Mandatory)][string] $Repository,
    [Parameter(Mandatory)][string] $Reference,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SourceCommit,
    [long] $RunId,
    [long] $RunAttempt,
    [long] $ArtifactId,
    [string] $ExpectedSha256,
    [string] $ExpectedRuntimeAccount,
    [string] $ExpectedConfigurationBlob,
    [Parameter(Mandatory)][string] $OutputDirectory
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Workflow.Common.ps1')
Assert-ClcStoragePath ([IO.Path]::GetDirectoryName($OutputDirectory)) -Directory
if (Test-ClcStorageEntry $OutputDirectory) { throw 'Workflow evidence directory must be new.' }
$null=[IO.Directory]::CreateDirectory($OutputDirectory)
$claims=$ClaimsJson | ConvertFrom-Json -AsHashtable -DateKind String
$api={param($method,$path,$body,$ArtifactStream,[long] $ExpectedSize,[Threading.CancellationToken] $CancellationToken = [Threading.CancellationToken]::None,[hashtable] $PageInfo)
    Invoke-ClcReleaseApi -Repository $Repository -Method $method -Path $path -Body $body -ArtifactStream $ArtifactStream -ExpectedSize $ExpectedSize -CancellationToken $CancellationToken -PageInfo $PageInfo
}
function Write-WorkflowOutput([string] $Name,[string] $Value) {
    if ($Value.Contains([char]10) -or $Value.Contains([char]13)) { throw 'Workflow output contains a line break.' }
    if ($env:GITHUB_OUTPUT) { [IO.File]::AppendAllText($env:GITHUB_OUTPUT,$Name+'='+$Value+[Environment]::NewLine) }
}
$trusted=Get-ClcProtectedWorkflowConfiguration $claims $Repository release $OutputDirectory $api
$c=$trusted.configuration
$selectedRun=if ($Action -ceq 'Release') { $RunId } else { [long]$claims.run_id }
$selectedAttempt=if ($Action -ceq 'Release') { $RunAttempt } else { [long]$claims.run_attempt }
Assert-ClcWorkflowSource $claims $c $Reference $SourceCommit $selectedRun $selectedAttempt
$source=Get-ClcVerifiedSource $c $Reference $SourceCommit $selectedRun $api
$route=Get-ClcDeploymentRoute $c $source
if ($Action -ceq 'Release') {
    Import-Module (Join-Path $PSScriptRoot '../../src/Clc.Deployment/Clc.Deployment.psd1') -Force
    $producer=Get-ClcVerifiedProducer $c $source $RunId $RunAttempt $ArtifactId $api
    $archive=Save-ClcVerifiedArtifact $Repository $producer (Join-Path $OutputDirectory 'artifact') $api
    $verified=Get-ClcVerifiedPackage $c $source $producer $archive
    $asset=@{name='release.zip';path=$archive;length=[long](Get-Item -LiteralPath $archive).Length;sha256=$verified.archiveSha256}
    $hash={param($asset) Get-SharedReleaseGitHubAssetHash $assetClient $Repository $env:GH_TOKEN $asset 1073741824 -AllowActionsResultsRedirect}
    $upload={param($release,$asset) Send-ClcApplicationReleaseAsset $Repository $release $asset}
    $assetClient=New-SharedReleaseHttpClient
    try {
        $assetClient.Timeout=[TimeSpan]::FromSeconds(60)
        $assetClient.DefaultRequestHeaders.UserAgent.ParseAdd('clc-application-release/1')
        $publication=Invoke-ClcApplicationPublication $source.identity @($asset) $api $hash $upload
    } finally { $assetClient.Dispose() }
    Write-WorkflowOutput archive_sha256 $verified.archiveSha256
    return $publication
}

# This input comes directly from a completed publication job in the same pinned reusable workflow.
Assert-ClcHash $ExpectedSha256
$asset=Get-ClcPublishedAsset $source $ExpectedSha256 $api
if ($Action -ceq 'Route') {
    if ($null -eq $route.targetId) {
        Write-WorkflowOutput deploy false
        return
    }
    if ($env:BROAD_HOSTNAME -cne 'false') {
        throw 'Remove repository and organization definitions for CLC_HOSTNAME. Use only the selected target environment.'
    }
    Write-WorkflowOutput deploy true
    Write-WorkflowOutput configuration_blob $trusted.blob
    Write-WorkflowOutput environment $route.environment
    Write-WorkflowOutput runner_group $route.runnerGroup
    Write-WorkflowOutput target_id $route.targetId
    return
}

if ($trusted.blob -cne $ExpectedConfigurationBlob -or $null -eq $route.targetId -or -not $ExpectedRuntimeAccount -or
    -not $claims.Contains('environment') -or $claims.environment -cne $route.environment) {
    throw 'The target job lacks the authorized configuration, deployment environment or runtime account.'
}
$safePath=Join-Path $OutputDirectory 'deployment-summary.json'
$archive=Join-Path $OutputDirectory 'release.zip'
$stage='Published release download'
try {
    Write-Host "Downloading the immutable release '$($source.identity.tag)' for '$($route.targetId)'."
    Save-ClcPublishedPackage $Repository $asset $ExpectedSha256 $archive $api
    $stage='Deployment'
    Import-Module (Join-Path $PSScriptRoot '../../src/Clc.Deployment/Clc.Deployment.psd1') -Force
    $parameters=@{ApplicationId=$c.applicationId;TargetId=$route.targetId;ArchivePath=$archive;ExpectedSha256=$ExpectedSha256;
        ReleaseTag=$source.identity.tag;ExpectedSourceCommit=$SourceCommit;ExpectedRepository=$Repository;
        RuntimeEnvironment=$route.runtimeEnvironment;ExpectedRuntimeAccount=$ExpectedRuntimeAccount;ToolkitRevision=$claims.job_workflow_sha}
    Assert-ClcWorkflowHostname
    if ($env:CLC_HOSTNAME) { $parameters.Hostname=$env:CLC_HOSTNAME }
    $result=Invoke-ClcIisDeployment @parameters
} catch {
    $code='Clc.ReleaseDownloadFailed'
    $message='Could not download the verified GitHub Release asset. Check GitHub access and temporary storage, then rerun the deployment job. This run left the application unchanged.'
    if ($stage -ceq 'Published release download' -and $_.Exception.Message -match '^GitHub request refused: GET /repos/[A-Za-z0-9_/.-]+/releases/assets/[0-9]+; status [0-9]{3}\.\z') {
        $message=$_.Exception.Message+' '+$message
    }
    if ($stage -ceq 'Deployment') {
        $finding=Get-ClcSafeFinding $_
        $code=$finding.code
        $message=$finding.message
    }
    try {
        [IO.File]::WriteAllText($safePath,(@{status='Failed';stage=$stage;code=$code;targetId=$route.targetId;releaseId=$source.identity.releaseId;
            message=$message} | ConvertTo-Json))
    } catch { Write-Warning 'The diagnostic summary could not be written.' }
    throw "$code $message"
}
try {
    [IO.File]::WriteAllText($safePath,($result | ConvertTo-Json -Depth 8))
    if ($env:GITHUB_STEP_SUMMARY -and $env:CLC_HOSTNAME) {
        Format-ClcHttpsSummary $result.https | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
    }
}
catch { Write-Warning 'Deployment succeeded. The workflow summary could not be written.' }
return $result
