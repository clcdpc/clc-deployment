function Invoke-ClcIisDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ApplicationId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $TargetId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedRuntimeAccount,
        [Parameter(Mandatory)][ValidateSet('Staging','Production',IgnoreCase=$false)][string] $RuntimeEnvironment,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ArchivePath,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedSha256,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ReleaseTag,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedSourceCommit,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedRepository,
        [ValidatePattern('^[a-f0-9]{40}$')][string] $ToolkitRevision,
        [string] $RepairFromAttempt,
        [string] $Hostname
    )
    Assert-ClcId $ApplicationId
    Assert-ClcId $TargetId
    Assert-ClcHash $ExpectedSha256
    Assert-ClcCommit $ExpectedSourceCommit
    Assert-ClcRepository $ExpectedRepository
    if ($RepairFromAttempt) { Assert-ClcGuid $RepairFromAttempt }
    $tag=Get-ClcDeploymentTag $ReleaseTag
    if ($tag.channel -ceq 'ArtifactOnly' -or ($tag.channel -ceq 'Production' -and $RuntimeEnvironment -cne 'Production')) {
        Stop-ClcError Clc.ReleaseMismatch 'Use a DEV tag or deploy a stable tag in Production.'
    }

    $archive=$null
    $lock=$null
    $cutover=$null
    $stage='Package verification'
    try {
        $archive=Open-ClcReadFile $ArchivePath
        $package=Test-ClcArchiveStream $archive ([Diagnostics.Stopwatch]::StartNew()) -ExpectedSha256 $ExpectedSha256 -IncludeManifest
        $manifest=$package.manifest
        if ($manifest.applicationId -cne $ApplicationId -or $manifest.targetId -cne $TargetId -or
            $manifest.releaseId -cne $tag.releaseId -or $manifest.source.commit -cne $ExpectedSourceCommit -or
            $manifest.source.repository -cne $ExpectedRepository) {
            Stop-ClcError Clc.ReleaseMismatch 'Artifact application, target, tag or source differs from the trusted workflow inputs.'
        }
        $release=@{tag=$tag.tag;repository=$ExpectedRepository;sourceCommit=$ExpectedSourceCommit;archiveSha256=$ExpectedSha256}
        $stage='Host preflight'
        Assert-ClcPlatform
        $layout=Get-ClcHostLayout $ApplicationId
        $null=Read-ClcTarget $layout $ApplicationId $TargetId
        $lock=Open-ClcDeploymentLock $layout
        $context=Open-ClcHostContext $ApplicationId $TargetId $ExpectedRuntimeAccount $RuntimeEnvironment -Hostname $Hostname
        Assert-ClcRunnableContext $context
        $pending=$context.state.pending
        if ($RepairFromAttempt -and ($null -eq $pending -or $pending.attemptId -cne $RepairFromAttempt -or $null -eq $pending.backupSha256)) {
            Stop-ClcError Clc.RecoveryUnavailable 'Repair-forward requires the exact unresolved attempt with a verified backup.'
        }
        if ($null -ne $pending -and $null -ne $pending.backupSha256 -and -not $RepairFromAttempt) {
            Stop-ClcError Clc.RecoveryRequired "Attempt $($pending.attemptId) may have changed application files. Restore its backup or explicitly repair forward."
        }
        $current=$context.state.current
        if ($null -ne $current) { Assert-ClcOrdering $current.release $release }
        if ($RepairFromAttempt) { Assert-ClcOrdering $pending.release $release }

        $attemptId=[guid]::NewGuid().ToString('D')
        $paths=Get-ClcAttemptPaths $layout $attemptId
        $stage='Staging'
        Write-Host "Staging $ReleaseTag for $TargetId at '$($paths.stage)'."
        $available=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($layout.deployment)).AvailableFreeSpace
        if ($available -lt $package.totalBytes) {
            Stop-ClcError Clc.StagingFailed "Free at least $($package.totalBytes) bytes on the deployment volume for '$($paths.stage)'."
        }
        try { $null=[IO.Directory]::CreateDirectory($paths.root) }
        catch { Stop-ClcError Clc.StagingFailed "Could not create '$($paths.root)'. Check deployment directory access and free space." }
        Expand-ClcApplication $archive $manifest $paths.stage
        $archive.Dispose()
        $archive=$null
        $sourceTree=Assert-ClcPayloadTree $paths.stage $manifest
        if ($manifest.validateConfiguration) {
            $stage='Application validation'
            Write-Host "Validating external configuration for $ReleaseTag."
            Invoke-ClcApplicationValidation $context $manifest $paths.stage
            $sourceTree=Assert-ClcPayloadTree $paths.stage $manifest
        }

        $stage='Installed IIS hosting'
        Assert-ClcInProcessHosting $context -BeforeShutdown
        if ($null -ne $pending -and $null -eq $pending.backupSha256) {
            $stage='Interrupted shutdown'
            $cutover=@{attemptId=$pending.attemptId;backupSha256=$pending.backupSha256}
            $null=Restore-ClcBeforeReplacement $context
            $cutover=$null
        }
        $stage='Cutover intent'
        $toolkit=if ($ToolkitRevision) { 'git-'+$ToolkitRevision } else { Get-ClcToolkitVersion }
        if ($RepairFromAttempt) {
            $baseline=Get-ClcAttemptPaths $layout $pending.attemptId
            $null=Get-ClcVerifiedBackup $baseline.backup $pending.backupSha256
        } else {
            $baseline=$paths
            $iis=Get-ClcLiveIisState $context
            $previous=@{}
            foreach ($key in @('poolState','siteState','poolAutoStart','siteAutoStart')) { $previous[$key]=$iis[$key] }
            $pending=@{attemptId=$attemptId;startedUtc=(Get-ClcUtc);release=$release;previousIis=$previous;backupSha256=$null}
        }
        $pending.release=$release
        $context.state.pending=$pending
        Save-ClcDeploymentState $context
        $cutover=@{attemptId=$pending.attemptId;backupSha256=$pending.backupSha256}
        $stage='IIS shutdown'
        Stop-ClcApplication $context
        Assert-ClcReplacementSafe $context
        if (-not $RepairFromAttempt) {
            $stage='Application backup'
            Write-Host "Backing up the existing application to '$($baseline.backup)'."
            $pending.backupSha256=New-ClcBackup $layout.application $baseline.backup
            Save-ClcDeploymentState $context
            $cutover.backupSha256=$pending.backupSha256
        }

        $stage='Application replacement'
        Write-Host "Installing $ReleaseTag in '$($layout.application)'."
        Assert-ClcReplacementSafe $context
        Set-ClcApplicationFiles $layout.application $paths.stage $sourceTree
        $null=Assert-ClcPayloadTree $layout.application $manifest
        $stage='Startup and readiness'
        $iis=Start-ClcApplication $context $manifest

        $stage='Successful deployment receipt'
        $context.state.current=@{release=$release;attemptId=$attemptId;environment=$RuntimeEnvironment;readyUtc=(Get-ClcUtc);toolkit=$toolkit;
            backupAttemptId=$pending.attemptId;workflow=@{path=$manifest.build.workflowPath;runId=$manifest.build.runId;runAttempt=$manifest.build.runAttempt}}
        $context.state.pending=$null
        Save-ClcDeploymentState $context
        $result=New-ClcDeploymentResult 'Deployed' $context $attemptId $iis $manifest.releaseId $baseline.backup
        if ($Hostname) { $result | Add-Member NoteProperty https $context.bindings.https }
        return $result
    } catch {
        $finding=Get-ClcSafeFinding $_
        if ($null -ne $cutover) { Stop-ClcFailedCutover $context $cutover $finding $stage }
        Stop-ClcError $finding.code "$stage failed. $($finding.message) This run left live files and IIS state unchanged."
    } finally {
        if ($null -ne $archive) { $archive.Dispose() }
        if ($null -ne $lock) { $lock.Dispose() }
    }
}
