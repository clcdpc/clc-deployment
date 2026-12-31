# The OIDC claims here are a projection of a token fetched directly from the
# GitHub job endpoint by the pinned inline workflow bootstrap. Never accept a
# downloaded artifact as a substitute for that platform channel.
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Release.Common.ps1')
. (Join-Path $PSScriptRoot '../DeploymentRunner.ps1')
function Assert-ClcWorkflowClaims {
    param($Claims,[string] $Repository,[ValidateSet('build','release')][string] $Workflow)
    Assert-ClcRepository $Repository
    foreach ($key in @('workflow_sha','job_workflow_sha')) { Assert-ClcCommit $Claims[$key] }
    $expected='clcdpc/clc-deployment/.github/workflows/application-'+$Workflow+'.yml@'+$Claims.job_workflow_sha
    if ($Claims.iss -cne 'https://token.actions.githubusercontent.com' -or $Claims.aud -cne 'clc-deployment' -or
        $Claims.repository -cne $Repository -or $Claims.job_workflow_ref -cne $expected -or
        $Claims.event_name -cne 'push') { throw 'Caller or immutable reusable workflow identity refused.' }
    Assert-ClcText $Claims.workflow_ref 512
}

function Read-ClcConfigurationAtRevision {
    param([string] $Repository,[string] $Revision,[string] $Directory,[scriptblock] $Api)
    Assert-ClcCommit $Revision
    $file=& $Api GET ('/repos/'+$Repository+'/contents/.clc/release.json?ref='+$Revision) $null
    if ($null -eq $file -or $file.type -cne 'file' -or $file.encoding -cne 'base64' -or $file.size -gt 65536) { throw 'Protected consumer configuration is unavailable.' }
    $bytes=[Convert]::FromBase64String($file.content)
    if ($bytes.Length -gt 65536) { throw 'Protected consumer configuration exceeds its bound.' }
    $path=Join-Path $Directory ([guid]::NewGuid().ToString('N')+'.json')
    [IO.File]::WriteAllBytes($path,$bytes)
    return @{configuration=(Read-ClcConsumerConfiguration $path);blob=$file.sha;path=$path}
}

function Get-ClcProtectedWorkflowConfiguration {
    param($Claims,[string] $Repository,[ValidateSet('build','release')][string] $Workflow,[string] $Directory,[scriptblock] $Api)
    Assert-ClcWorkflowClaims $Claims $Repository $Workflow
    $candidate=Read-ClcConfigurationAtRevision $Repository $Claims.workflow_sha $Directory $Api
    $c=$candidate.configuration
    if ($c.repository -cne $Repository -or -not $c.Contains('orchestration')) { throw 'Consumer orchestration identity is required.' }
    if ($c.orchestration.sharedRevision -cne $Claims.job_workflow_sha) { throw 'Caller shared revision differs from tagged configuration.' }
    $prefix=$Repository+'/'+$c.producer.workflowPath+'@refs/tags/'
    if (-not $Claims.workflow_ref.StartsWith($prefix,[StringComparison]::Ordinal)) { throw 'Caller must execute the configured workflow at the release tag.' }
    return $candidate
}

function Assert-ClcWorkflowSource {
    param($Claims,$Configuration,[string] $Reference,[string] $SourceCommit,[long] $RunId,[long] $RunAttempt)
    $tag=(Get-ClcApplicationTag $Reference).tag
    $currentAttempt=0L
    if (-not [long]::TryParse([string]$Claims.run_attempt,[ref]$currentAttempt)) { throw 'Invalid GitHub run attempt.' }
    if ($Claims.workflow_sha -cne $SourceCommit -or $Claims.workflow_ref -cne ($Configuration.repository+'/'+$Configuration.producer.workflowPath+'@refs/tags/'+$tag) -or
        [string]$Claims.run_id -cne [string]$RunId -or $RunAttempt -lt 1 -or $RunAttempt -gt $currentAttempt) { throw 'Executing tag, source or run differs from the selected producer, or its attempt has not run yet.' }
}

function Get-ClcDeploymentRoute {
    param($Configuration,$Source)
    if ($Source.identity.channel -is [string] -and $Source.identity.channel.Equals('ArtifactOnly')) { return @{targetId=$null} }
    $group=Get-ClcDeploymentRunnerGroup $Source.identity.channel
    $id=[Clc.Deployment.Contracts.ReleaseTag]::TargetForChannel($Configuration.applicationId,$Source.identity.channel)
    Assert-ClcId $id
    $runtimeEnvironment=if ($Source.identity.channel -ceq 'DEV') {$Configuration.devRuntimeEnvironment} else {'Production'}
    return @{targetId=$id;environment=$id;runtimeEnvironment=$runtimeEnvironment;runnerGroup=$group}
}

function Get-ClcQualifiedPublishInputs {
    param($Configuration,[string] $SourceRoot,[string] $PublishRoot,[string] $SdkVersion,[string] $ApplicationEntryPoint)
    Assert-ClcAbsolutePath $PublishRoot; Assert-ClcVersion $SdkVersion
    if (-not $ApplicationEntryPoint) {
        if (-not $Configuration.Contains('project')) { throw 'Prequalified packages without a project require a application entry-point DLL name.' }
        $project=Join-Path $SourceRoot $Configuration.project
        $assembly=[IO.Path]::GetFileNameWithoutExtension($project)
        $xml=[xml][IO.File]::ReadAllText($project)
        $names=@($xml.SelectNodes('/Project/PropertyGroup/AssemblyName') | ForEach-Object {$_.InnerText} | Select-Object -Unique)
        if ($names.Count -eq 1) { $assembly=$names[0] }
        $ApplicationEntryPoint=$assembly+'.dll'
    }
    # Evaluated/custom AssemblyName values require the CI's explicit fixed DLL
    # selector. No script, inline command, argument list, or relative path runs.
    Assert-ClcText $ApplicationEntryPoint 240 '^[A-Za-z0-9_-][A-Za-z0-9_.-]*\.dll$'
    return @{publishRoot=$PublishRoot;entryPoint=$ApplicationEntryPoint;sdkVersion=$SdkVersion}
}

# Only the hosted, environment-free job calls this with GitHub's dispatch context.
function Get-ClcCommissioningTarget {
    param($Context,[string] $Directory,[scriptblock] $Api)
    $repository=$Context.GITHUB_REPOSITORY
    Assert-ClcRepository $repository
    Assert-ClcCommit $Context.GITHUB_SHA
    Assert-ClcCommit $Context.SHARED_SHA
    if ($Context.GITHUB_EVENT_NAME -cne 'workflow_dispatch' -or $Context.GITHUB_REF -cne 'refs/heads/master' -or
        $Context.GITHUB_WORKFLOW_SHA -cne $Context.GITHUB_SHA -or
        $Context.GITHUB_WORKFLOW_REF -cne "$repository/.github/workflows/initialize-deployment.yml@refs/heads/master" -or
        $Context.SHARED_REF -cne ('clcdpc/clc-deployment/.github/workflows/application-initialize.yml@'+$Context.SHARED_SHA)) {
        throw 'Dispatch initialize-deployment.yml from protected master using a full toolkit commit.'
    }
    if ($Context.REF_PROTECTED -cne 'true' -and
        ($Context.REF_PROTECTED -cne 'false' -or -not (Test-ClcPrivateRefExemption $repository $Context $Api))) {
        throw 'Dispatch from protected master or check the private repository opt-in.'
    }
    $broad=@(
        if ($Context.BROAD_RUNTIME_ACCOUNT -cne 'false') { 'CLC_RUNTIME_ACCOUNT' }
        if ($Context.BROAD_HOSTNAME -cne 'false') { 'CLC_HOSTNAME' }
        if ($Context.BROAD_HTTPS_BINDINGS -cne 'false') { 'CLC_HTTPS_BINDINGS' }
    )
    if ($broad.Count) { throw "Remove repository and organization definitions for $broad. Use only the selected target environment." }
    Assert-ClcCommissioningOptions $Context.TARGET $Context.OPERATION ([bool]::Parse($Context.ADOPT)) $Context['SITE_NAME'] $Context['POOL_NAME'] $Context['CLC_HTTPS_OVERRIDE']
    $selected=Read-ClcConfigurationAtRevision $repository $Context.GITHUB_SHA $Directory $Api
    $c=$selected.configuration
    if ($c.repository -cne $repository -or -not $c.Contains('orchestration') -or $c.orchestration.sharedRevision -cne $Context.SHARED_SHA) {
        throw 'Check the repository and immutable toolkit pin in the dispatched .clc/release.json.'
    }
    return Get-ClcDeploymentRoute $c @{identity=@{channel=$Context.TARGET}}
}
