[CmdletBinding(DefaultParameterSetName='Build')]
param(
    [Parameter(Mandatory)][string] $ConfigurationPath,
    [Parameter(Mandatory)][string] $SourceRoot,
    [Parameter(Mandatory)][string] $Reference,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SourceCommit,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string] $SharedSourceCommit,
    [Parameter(Mandatory)][ValidateRange(1,[long]::MaxValue)][long] $RunId,
    [Parameter(Mandatory)][ValidateRange(1,1000)][long] $RunAttempt,
    [Parameter(Mandatory,ParameterSetName='Prequalified')][string] $QualifiedPublishRoot,
    [Parameter(Mandatory,ParameterSetName='Prequalified')][string] $SdkVersion,
    [Parameter(ParameterSetName='Prequalified')][string] $ValidationEntryPoint,
    [Parameter(ParameterSetName='Prequalified')][string] $DependencyLockSha256,
    [Parameter(Mandatory)][string] $OutputDirectory
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Workflow.Common.ps1')
$c=Read-ClcConsumerConfiguration $ConfigurationPath
if (-not $c.Contains('orchestration') -or $SharedSourceCommit -cne $c.orchestration.sharedRevision) { throw 'Shared builder revision must match consumer orchestration.sharedRevision.' }
if ($PSCmdlet.ParameterSetName -ceq 'Build' -and -not $c.Contains('project')) { throw 'The conventional build requires one application project.' }
if ([IO.Directory]::Exists($OutputDirectory) -or [IO.File]::Exists($OutputDirectory)) { throw 'Build output must be new.' }
$null=[IO.Directory]::CreateDirectory($OutputDirectory)
$api={param($method,$path,$body,[switch]$Bytes) Invoke-ClcReleaseApi -Repository $c.repository -Method $method -Path $path -Body $body -Bytes:$Bytes}
$source=Get-ClcVerifiedSource $c $Reference $SourceCommit $RunId $api
if ($PSCmdlet.ParameterSetName -ceq 'Prequalified') {
    . (Join-Path $PSScriptRoot '../../src/Clc.Deployment/Private/Paths.ps1')
    $qualified=Get-ClcQualifiedPublishInputs $c $SourceRoot $QualifiedPublishRoot $SdkVersion $ValidationEntryPoint
    $publish=$qualified.publishRoot; $sdk=@{sdkVersion=$qualified.sdkVersion}
    $assembly=[IO.Path]::GetFileNameWithoutExtension($qualified.entryPoint)
    $lockHash=if ($PSBoundParameters.ContainsKey('DependencyLockSha256')) {
        Assert-ClcHash $DependencyLockSha256
        $DependencyLockSha256
    }
} else {
$env:DOTNET_GENERATE_ASPNET_CERTIFICATE='false'; $env:DOTNET_CLI_TELEMETRY_OPTOUT='1'; $env:DOTNET_NOLOGO='1'
$project=Join-Path $SourceRoot $c.project
$sdk=& (Join-Path $PSScriptRoot '../Initialize-PinnedSdk.ps1') -DestinationRoot (Join-Path $OutputDirectory 'sdk')
$dotnet=$sdk.dotnetPath
$sdkDirectory=Join-Path (Split-Path $dotnet) 'sdk' $sdk.sdkVersion
$null=[Reflection.Assembly]::LoadFrom((Join-Path $sdkDirectory 'NuGet.ProjectModel.dll'))
$properties=@('-p:RuntimeIdentifier=win-x64','-p:SelfContained=false','-p:Configuration=Release',
    ('-p:ClcApplicationId='+$c.applicationId),('-p:ClcReleaseId='+$source.identity.releaseId),('-p:ClcSourceCommit='+$SourceCommit))
$restoreProperties=@('-p:RestoreLockedMode=true','-p:RestoreForce=true') + $properties
# Evaluate the restore graph with the pinned SDK so NuGet resolves its own lock filename.
function Get-RequiredProjectLock([string] $ProjectPath,[string] $Label) {
    $graphPath=Join-Path $OutputDirectory ($Label+'.dg.json')
    & $dotnet msbuild $ProjectPath -nologo -t:GenerateRestoreGraphFile "-p:RestoreGraphOutputPath=$graphPath" @restoreProperties | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Cannot evaluate the $Label restore graph." }
    $graph=[NuGet.ProjectModel.DependencyGraphSpec]::Load($graphPath)
    $spec=$graph.GetProjectSpec([IO.Path]::GetFullPath($ProjectPath))
    $lockPath=[NuGet.ProjectModel.PackagesLockFileUtilities]::GetNuGetLockFilePath($spec)
    if (-not [IO.File]::Exists($lockPath)) { throw "$Label dependency lock is required." }
    return $lockPath
}
Push-Location $SourceRoot
try {
    $lockPath=Get-RequiredProjectLock $project 'Application'
    if ($c.Contains('testProject')) {
        $test=Join-Path $SourceRoot $c.testProject
        $null=Get-RequiredProjectLock $test 'Test project'
    }
    $lockHash=(Get-FileHash -LiteralPath $lockPath -Algorithm SHA256).Hash.ToLowerInvariant()
    & $dotnet restore $project @restoreProperties
    if ($LASTEXITCODE -ne 0) { throw 'Locked application restore failed.' }
    & $dotnet build $project --no-restore @properties
    if ($LASTEXITCODE -ne 0) { throw 'Application build failed.' }
    if ($c.Contains('testProject')) {
        & $dotnet restore $test @restoreProperties
        if ($LASTEXITCODE -ne 0) { throw 'Locked test restore failed.' }
        $results=[IO.Directory]::CreateDirectory((Join-Path $OutputDirectory 'test-results'))
        & $dotnet test $test --no-restore --logger trx --results-directory $results.FullName @properties
        if ($LASTEXITCODE -ne 0) { throw 'Application qualification failed.' }
        $passed = Get-ChildItem -LiteralPath $results.FullName -Filter '*.trx' -File | ForEach-Object {
            Select-Xml -LiteralPath $_.FullName -Namespace @{t='http://microsoft.com/schemas/VisualStudio/TeamTest/2010'} `
                -XPath '/t:TestRun/t:ResultSummary/t:Counters[number(@passed) > 0]'
        }
        if (-not $passed) { throw 'No application tests passed.' }
    }
    $publish=Join-Path $OutputDirectory 'publish'
    & $dotnet publish $project --no-restore --output $publish @properties
    if ($LASTEXITCODE -ne 0) { throw 'Application publish failed.' }
    $assembly=(& $dotnet msbuild $project -nologo -getProperty:AssemblyName @properties).Trim()
    if ($LASTEXITCODE -ne 0 -or $assembly -cnotmatch '^[A-Za-z0-9_-][A-Za-z0-9_.-]*$') { throw 'Application assembly identity is invalid.' }
} finally { Pop-Location }
}
$embedded=Get-ClcEmbeddedMetadata (Join-Path $publish ($assembly+'.dll'))
Assert-ClcCompiledApplicationIdentity $embedded $c.applicationId $source.identity.releaseId $SourceCommit
$sharedRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$distribution=& (Join-Path $sharedRoot 'tools/New-ToolkitDistribution.ps1') -RepositoryRoot $sharedRoot -SourceCommit $SharedSourceCommit -OutputPath (Join-Path $OutputDirectory 'toolkit.zip')
Import-Module (Join-Path $sharedRoot 'src/Clc.Deployment/Clc.Deployment.psd1') -Force
$route=Get-ClcDeploymentRoute $c $source
$metadata=[ordered]@{contractFamily='clc-iis-release';schemaVersion=3L;recordKind='release-metadata';applicationId=$c.applicationId;targetId=$route.targetId;releaseId=$source.identity.releaseId;
    source=@{repository=$c.repository;commit=$SourceCommit};build=@{workflowPath=$c.producer.workflowPath;runId=$RunId;runAttempt=$RunAttempt;job=$c.producer.job;sdkVersion=$sdk.sdkVersion;dependencyLockSha256=$lockHash};
    builder=@{module='Clc.Deployment';version=$distribution.moduleVersion;sourceCommit=$SharedSourceCommit;distributionSha256=$distribution.distributionSha256};
    runtime=@{framework='net10.0';rid='win-x64';architecture='x64';hostingModel='inprocess';workerLimit=1L};changeKind='files-only';validation=@{contractVersion=1L;entryPoint=$assembly+'.dll'};readinessContractVersion=1L}
$parameters=@{PublishRoot=$publish;MetadataPath=(Join-Path $OutputDirectory 'metadata.json')}
[IO.File]::WriteAllText($parameters.MetadataPath,($metadata | ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
$bundle=Join-Path $OutputDirectory 'qualified'; $null=[IO.Directory]::CreateDirectory($bundle)
$parameters.OutputPath=Join-Path $bundle 'release.zip'
$result=New-ClcRelease @parameters
if ($env:GITHUB_OUTPUT) {
    [IO.File]::AppendAllText($env:GITHUB_OUTPUT,"producer_run_id=$RunId`nproducer_run_attempt=$RunAttempt`n")
    [IO.File]::AppendAllText($env:GITHUB_OUTPUT,'artifact_name=clc-package-'+$SourceCommit+'-'+$RunId+'-'+$RunAttempt+"`n"+'artifact_path='+$bundle+"`n",[Text.UTF8Encoding]::new($false))
}
return $result
