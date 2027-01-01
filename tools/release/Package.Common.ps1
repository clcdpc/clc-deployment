function New-ClcQualifiedArchive {
    param($c,$source,$qualified,[string] $OutputDirectory,[long] $RunId,[long] $RunAttempt,[string] $DotnetPath)
    $restore=Read-ClcApplicationRestore $qualified $DotnetPath
    if ($restore) { $qualified.lockHash=$restore.lockHash }
    $publish=$qualified.publishRoot
    $embedded=Get-ClcEmbeddedMetadata (Join-Path $publish $qualified.entryPoint)
    Assert-ClcCompiledApplicationIdentity $embedded $c.applicationId $source.identity.releaseId $source.identity.sourceCommit
    $sharedRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
    $distribution=& (Join-Path $sharedRoot 'tools/New-ToolkitDistribution.ps1') -RepositoryRoot $sharedRoot -SourceCommit $c.orchestration.sharedRevision -OutputPath (Join-Path $OutputDirectory 'toolkit.zip')
    Import-Module (Join-Path $sharedRoot 'src/Clc.Deployment/Clc.Deployment.psd1') -Force
    $route=Get-ClcDeploymentRoute $c $source
    $metadata=[ordered]@{contractFamily='clc-iis-release';schemaVersion=4L;recordKind='release-metadata';applicationId=$c.applicationId;targetId=$route.targetId;releaseId=$source.identity.releaseId;
        source=@{repository=$c.repository;commit=$source.identity.sourceCommit};build=@{workflowPath=$c.producer.workflowPath;runId=$RunId;runAttempt=$RunAttempt;job=$c.producer.job;sdkVersion=$qualified.sdkVersion;dependencyLockSha256=$qualified['lockHash']};
        builder=@{module='Clc.Deployment';version=$distribution.moduleVersion;sourceCommit=$c.orchestration.sharedRevision;distributionSha256=$distribution.distributionSha256};
        runtime=@{framework='net10.0';rid='win-x64';architecture='x64';hostingModel='inprocess';workerLimit=1L};changeKind='files-only';entryPoint=$qualified.entryPoint;validateConfiguration=[bool]$c['validateConfiguration'];readinessContractVersion=2L}
    $parameters=@{PublishRoot=$publish;MetadataPath=(Join-Path $OutputDirectory 'metadata.json')}
    [IO.File]::WriteAllText($parameters.MetadataPath,($metadata | ConvertTo-Json -Depth 12),[Text.UTF8Encoding]::new($false))
    $bundle=Join-Path $OutputDirectory 'qualified'; $null=[IO.Directory]::CreateDirectory($bundle)
    $parameters.OutputPath=Join-Path $OutputDirectory 'candidate.zip'
    $result=New-ClcRelease @parameters
    Assert-ClcArchiveDependencies $result.archivePath $qualified $c.orchestration.sharedRevision $restore
    $result.archivePath=Join-Path $bundle 'release.zip'
    [IO.File]::Move($parameters.OutputPath,$result.archivePath)
    return $result
}
