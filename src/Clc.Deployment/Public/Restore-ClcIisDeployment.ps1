function Restore-ClcIisDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ApplicationId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $TargetId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedRuntimeAccount,
        [Parameter(Mandatory)][ValidateSet('Staging','Production',IgnoreCase=$false)][string] $RuntimeEnvironment,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $AttemptId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Reason
    )
    Assert-ClcGuid $AttemptId
    Assert-ClcCode $Reason
    Assert-ClcId $TargetId
    Assert-ClcPlatform
    $layout=Get-ClcHostLayout $ApplicationId
    $null=Read-ClcTarget $layout $ApplicationId $TargetId
    $lock=Enter-ClcDeploymentLock $layout
    $cutover=$null
    try {
        $context=Open-ClcHostContext $ApplicationId $TargetId $ExpectedRuntimeAccount $RuntimeEnvironment
        Assert-ClcRunnableContext $context
        $pending=$context.state.pending
        if ($null -eq $pending -or $pending.attemptId -cne $AttemptId) {
            Stop-ClcError Clc.RecoveryUnavailable 'Select the unresolved attempt from Deployment\state.json.'
        }
        $paths=Get-ClcAttemptPaths $layout $AttemptId
        $current=$context.state.current
        if ($null -ne $current -and $current.environment -cne $RuntimeEnvironment) {
            Stop-ClcError Clc.TargetMismatch 'Supply the runtime environment recorded for the prior successful release.'
        }
        $recovery=@{attemptId=$AttemptId;reason=$Reason;utc=(Get-ClcUtc)}
        Assert-ClcInProcessHosting $context -BeforeShutdown
        Write-ClcLocalBytes (Join-Path $paths.root ('restore-'+[guid]::NewGuid().ToString('N')+'.json')) (
            [Text.Encoding]::UTF8.GetBytes(($recovery | ConvertTo-Json -Compress)))
        if ($null -eq $pending.backupSha256) {
            $cutover=@{attemptId=$pending.attemptId;backupSha256=$pending.backupSha256}
            $iis=Restore-ClcBeforeReplacement $context
            $releaseId=if ($null -ne $current) { (Get-ClcDeploymentTag $current.release.tag).releaseId }
            return New-ClcDeploymentResult 'RestoredIis' $context $AttemptId $iis $releaseId
        }

        $tree=Get-ClcVerifiedBackup $paths.backup $pending.backupSha256
        $cutover=@{attemptId=$pending.attemptId;backupSha256=$pending.backupSha256}
        Stop-ClcApplication $context
        Assert-ClcReplacementSafe $context
        Write-Host "Restoring application files from '$($paths.backup)'."
        Set-ClcApplicationFiles $layout.application $paths.backup $tree
        $null=Get-ClcVerifiedBackup $layout.application $pending.backupSha256
        $releaseId=$null
        if ($null -ne $current) {
            $releaseId=(Get-ClcDeploymentTag $current.release.tag).releaseId
            $manifest=@{applicationId=$ApplicationId;releaseId=$releaseId;source=@{commit=$current.release.sourceCommit}}
            $iis=Start-ClcApplication $context $manifest
            $status='RestoredPrevious'
        } else {
            $iis=Get-ClcLiveIisState $context
            $status=if ($tree.files.Count) {'RestoredFiles'} else {'RestoredEmpty'}
        }
        $context.state.pending=$null
        Save-ClcDeploymentState $context
        return New-ClcDeploymentResult $status $context $AttemptId $iis $releaseId $paths.backup
    } catch {
        if ($null -ne $cutover) { Stop-ClcFailedCutover $context $cutover (Get-ClcSafeFinding $_) 'Recovery' }
        throw
    } finally { $lock.Dispose() }
}
