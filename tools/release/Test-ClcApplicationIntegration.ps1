[CmdletBinding(DefaultParameterSetName='Consumer')]
param(
    [Parameter(Mandatory)][string] $SourceRoot,
    [Parameter(Mandatory)][string] $Repository,
    [Parameter(Mandatory)][string] $OutputDirectory,
    [Parameter(Mandatory)][string] $ToolsRoot,
    [string] $DotnetPath,
    [Parameter(ParameterSetName='Consumer')][switch] $Full,
    [Parameter(Mandatory,ParameterSetName='Qualified')][string] $QualifiedPublishRoot,
    [Parameter(Mandatory,ParameterSetName='Qualified')][string] $Reference,
    [Parameter(Mandatory,ParameterSetName='Qualified')][string] $SdkVersion,
    [Parameter(Mandatory,ParameterSetName='Qualified')][string] $ApplicationEntryPoint,
    [Parameter(ParameterSetName='Qualified')][ValidateNotNullOrEmpty()][string] $DependencyLockPath,
    [Parameter(ParameterSetName='Qualified')][ValidateNotNullOrEmpty()][string] $ProjectAssetsPath,
    [Parameter(ParameterSetName='Qualified')][ValidateNotNullOrEmpty()][string] $DependencyLockSha256
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../Distribution.Common.ps1"
. "$PSScriptRoot/Workflow.Common.ps1"
. "$PSScriptRoot/ConventionalBuild.ps1"
. "$PSScriptRoot/Package.Common.ps1"
. "$PSScriptRoot/ConsumerWorkflows.ps1"
. "$PSScriptRoot/CompanionVerification.ps1"
if (($ProjectAssetsPath -or $DependencyLockSha256) -and -not $DependencyLockPath) { throw 'Supply the application lock with restore evidence.' }
$toolkit=[IO.Path]::GetFullPath("$PSScriptRoot/../..")
$SourceRoot=[IO.Path]::GetFullPath($SourceRoot)
$OutputDirectory=[IO.Path]::GetFullPath($OutputDirectory)
$c=Read-ClcConsumerConfiguration (Join-Path $SourceRoot '.clc/release.json')
$pin=git -C $toolkit rev-parse HEAD
if ($LASTEXITCODE -or $Repository -cne $c.repository -or -not $c.Contains('orchestration') -or $pin -cne $c.orchestration.sharedRevision) {
    throw 'Consumer repository or toolkit checkout differs from .clc/release.json.'
}
$commit=git -C $SourceRoot rev-parse HEAD
Assert-ClcCommit $commit
if ([IO.Path]::Exists($OutputDirectory)) { throw 'Use a fresh verification directory outside the consumer checkout.' }
$conventional=Test-ClcConsumerWorkflows $c $SourceRoot $ToolsRoot
if ($conventional -and $QualifiedPublishRoot) { throw 'The conventional caller must qualify the selected application.' }
$tags=@('v1.2.3-dev.1','v1.2.3','v1.2.3-beta.1','v1.2.3-rc.1')
foreach ($tag in $tags) {
    $route=Get-ClcDeploymentRoute $c @{identity=Get-ClcApplicationTag $tag}
    $destination=if ($route.targetId) { "$($route.targetId) ($($route.runtimeEnvironment))" } else { 'artifact only' }
    Write-Host "$tag -> $destination"
}
if (-not $conventional -and -not $QualifiedPublishRoot) {
    Write-Host 'Custom producer wiring checked. Package NOT RUN. Verify the qualified publish directory in the producer job.'
    return
}
if ($QualifiedPublishRoot) { $tags=@($Reference) }
elseif (-not $Full) { $tags=@($tags[0]) }
Import-Module "$toolkit/src/Clc.Deployment/Clc.Deployment.psd1" -Force
foreach ($tag in $tags) {
    $identity=Get-ClcApplicationTag $tag
    $identity.repository=$Repository
    $identity.sourceCommit=$commit
    $source=@{identity=$identity}
    $directory=[IO.Directory]::CreateDirectory((Join-Path $OutputDirectory $identity.tag)).FullName
    if ($conventional) {
        $qualified=Invoke-ClcConventionalBuild $c $source $SourceRoot $directory $DotnetPath
    } else {
        $qualified=Get-ClcQualifiedPublishInputs $c $SourceRoot $QualifiedPublishRoot $SdkVersion $ApplicationEntryPoint
        if ($DependencyLockPath) {
            Assert-DistName $DependencyLockPath
            if ($DependencyLockSha256) { $qualified.lockHash=$DependencyLockSha256 }
            $qualified.lockPath=Join-Path $SourceRoot $DependencyLockPath
            $qualified.assets=if ($ProjectAssetsPath) { [IO.Path]::GetFullPath($ProjectAssetsPath,$SourceRoot) }
                else { Join-Path (Split-Path $qualified.lockPath) 'obj/project.assets.json' }
        }
    }
    $publish=$qualified.publishRoot
    foreach ($file in Get-ChildItem -LiteralPath $publish -File -Force -Recurse) {
        $relative=[IO.Path]::GetRelativePath($publish,$file.FullName).Replace('\','/')
        if ($relative -match '(^|/)application\.json$|^(Config|Keys|Logs|Deployment|Inbox)/') {
            throw 'Keep operational configuration and persistent directories outside the publish root.'
        }
    }
    $restore=Read-ClcApplicationRestore $qualified $DotnetPath
    if ($restore) { $qualified.lockHash=$restore.lockHash }
    $null=New-ClcQualifiedArchive $c $source $qualified $directory 1 1
    $producer=@{workflowPath=$c.producer.workflowPath;buildJob=$c.producer.job;runId=1;runAttempt=1}
    $archive=Join-Path $directory 'qualified/release.zip'
    $inspection=Get-ClcVerifiedPackage $c $source $producer $archive
    Assert-ClcArchiveDependencies $archive $qualified $pin $restore
    Write-Host "Verified $tag package SHA-256 $($inspection.archiveSha256). No publication or deployment."
}
