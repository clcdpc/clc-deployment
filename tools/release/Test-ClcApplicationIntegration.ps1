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
    [Parameter(ParameterSetName='Qualified')][string] $DependencyLockPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../Distribution.Common.ps1"
. "$PSScriptRoot/Workflow.Common.ps1"
. "$PSScriptRoot/ConventionalBuild.ps1"
. "$PSScriptRoot/Package.Common.ps1"
. "$PSScriptRoot/ConsumerWorkflows.ps1"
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
            $qualified.lockHash=& "$PSScriptRoot/Get-ClcDependencyLockSha256.ps1" $SourceRoot $DependencyLockPath
            $qualified.lockPath=Join-Path $SourceRoot $DependencyLockPath
        }
    }
    $publish=$qualified.publishRoot
    foreach ($file in Get-ChildItem -LiteralPath $publish -File -Force -Recurse) {
        $relative=[IO.Path]::GetRelativePath($publish,$file.FullName).Replace('\','/')
        if ($relative -match '(^|/)application\.json$|^(Config|Keys|Logs|Deployment|Inbox)/') {
            throw 'Keep operational configuration and persistent directories outside the publish root.'
        }
    }
    $assembly=[IO.Path]::GetFileNameWithoutExtension($qualified.entryPoint)
    $deps=Get-Content -LiteralPath (Join-Path $publish "$assembly.deps.json") -Raw | ConvertFrom-Json -AsHashtable
    if ($deps.runtimeTarget.name -cne '.NETCoreApp,Version=v10.0/win-x64') { throw 'Expected .NET 10 win-x64 publish dependencies.' }
    if ($qualified.ContainsKey('lockPath')) {
        $locks=Get-Content -LiteralPath $qualified.lockPath -Raw | ConvertFrom-Json -AsHashtable
        $package=$locks.dependencies['net10.0']['Clc.Deployment.AspNetCore']
        if ($package) {
            $version=$package.resolved
            $library=$deps.libraries["Clc.Deployment.AspNetCore/$version"]
            if ($package.type -cne 'Direct' -or $package.requested -cne "[$version, $version]" -or -not $library -or
                $library.sha512 -cne "sha512-$($package.contentHash)" -or -not [IO.File]::Exists("$publish/Clc.Deployment.AspNetCore.dll")) {
                throw 'Use an exact companion PackageReference and regenerate the application lock.'
            }
            if ($conventional) {
                $assets=Get-Content -LiteralPath $qualified.assets -Raw | ConvertFrom-Json -AsHashtable
                $cache=Join-Path $assets.project.restore.packagesPath $library.path
                $nupkg=Join-Path $cache "clc.deployment.aspnetcore.$version.nupkg"
                $companion=Get-DistNuGetPackageIdentity $nupkg
                if ($companion.id -cne 'Clc.Deployment.AspNetCore' -or $companion.version -cne $version -or
                    $companion.repositoryCommit -cne $pin -or $companion.repositoryUrl -cne 'https://github.com/clcdpc/clc-deployment') {
                    throw 'Select the companion built from the reviewed toolkit revision.'
                }
                if ((Get-FileHash -LiteralPath "$cache/lib/net10.0/Clc.Deployment.AspNetCore.dll").Hash -cne
                    (Get-FileHash -LiteralPath "$publish/Clc.Deployment.AspNetCore.dll").Hash) {
                    throw 'Published companion differs from the selected NuGet package.'
                }
            }
            Write-Host "Companion $version matches the selected application lock."
        } elseif ($deps.libraries.Keys -like 'Clc.Deployment.AspNetCore/*') { throw 'Companion dependency missing from the application lock.' }
    }
    $null=New-ClcQualifiedArchive $c $source $qualified $directory 1 1
    $producer=@{workflowPath=$c.producer.workflowPath;buildJob=$c.producer.job;runId=1;runAttempt=1}
    $inspection=Get-ClcVerifiedPackage $c $source $producer (Join-Path $directory 'qualified/release.zip')
    Write-Host "Verified $tag package SHA-256 $($inspection.archiveSha256). No publication or deployment."
}
