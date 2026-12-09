
function Restore-ClcIisDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ApplicationId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $TargetId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedRuntimeAccount,
        [Parameter(Mandatory)][ValidateSet('Staging','Production')][string] $RuntimeEnvironment,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $AttemptId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Reason
    )
    Assert-ClcGuid $AttemptId
    Assert-ClcCode $Reason
    Assert-ClcId $TargetId
    Assert-ClcPlatform
    $layout=Get-ClcHostLayout $ApplicationId
    $handles=[Collections.Generic.List[IDisposable]]::new()
    $lock=$null; $preparing=$false; $recovering=$false; $iisEffects=$false
    try {
        $target=Read-ClcLocalRecord $layout.hostRecord host
        if ($target.targetId -cne $TargetId -or $target.applicationId -cne $ApplicationId) { Stop-ClcError Clc.TargetMismatch 'Select the initialized application and deployment target.' }
        $lock=Enter-ClcDeploymentLock $layout
        $context=Open-ClcHostContext $ApplicationId $TargetId $ExpectedRuntimeAccount $RuntimeEnvironment -Recovery -HeldLock $lock
        Assert-ClcRunnableContext $context
        $reference=$context.state.pending
        if ($null -eq $reference -or $reference.attemptId -cne $AttemptId) {
            Stop-ClcError Clc.RecoveryUnavailable 'Select the unresolved attempt. Completed and already recovered attempts cannot be replayed.'
        }
        $paths=Get-ClcAttemptPaths $layout $AttemptId
        $journal=Read-ClcLocalRecord $paths.journal attempt
        $attempt=if ($journal.phase -ceq 'PreparingRecovery') { $journal.deployment } else { $journal }
        $priorReference=if ($null -ne $context.state.current) {$context.state.current.release}
        if ($attempt.applicationId -cne $ApplicationId -or $attempt.targetId -cne $TargetId -or
            -not (Test-ClcSameReference $attempt.release $reference) -or
            (($null -eq $attempt.previous) -ne ($null -eq $priorReference)) -or
            ($null -ne $priorReference -and -not (Test-ClcSameReference $attempt.previous $priorReference)) -or
            $attempt.phase -cin @('Recovering','Restored') -or
            ($journal.phase -ceq 'PreparingRecovery' -and $journal.errorCode -ceq 'Clc.RecoveryCommitUnconfirmed') -or
            (Test-ClcStorageEntry $paths.beforeRecovery)) {
            Stop-ClcError Clc.RecoveryUnavailable 'The attempt and current state disagree, recovery already began, or commitment is uncertain. Preserve the evidence and reconcile manually.'
        }
        Assert-ClcHelperExited $attempt.helper
        if ($journal.phase -ceq 'PreparingRecovery') { Assert-ClcHelperExited $journal.helper }
        # Preparation itself needs durable journal space, even on a completely full deployment volume.
        Assert-ClcFreeSpace (Get-ClcVolumeCapacity $layout.deployment) 0
        if ($journal.phase -ceq 'PreparingRecovery') {
            # Keep the previous request, including its last durable helper identity, before replacing it.
            Write-ClcLocalRecord (Join-Path $paths.root ('prep-'+[guid]::NewGuid().ToString('N')+'.json')) $journal
        }
        $preparation=[ordered]@{schemaVersion=2;recordKind='attempt';phase='PreparingRecovery';deployment=$attempt;
            helper=$null;startedUtc=(Get-ClcUtc);reason=$Reason;errorCode=$null}
        Write-ClcLocalRecord $paths.journal $preparation -Replace
        $preparing=$true
        Assert-ClcRecoveryIisState $context.iis
        $context.configurationFile=Read-ClcConfigurationFile $layout $handles
        $priorFiles=@(if ($null -ne $context.previous) {$context.previous.files})
        $candidateFiles=@()
        $mayHaveReplaced=$attempt.phase -cin @('Replacing','Checking','Ready')
        if ($mayHaveReplaced) {
            $candidate=Read-ClcRetainedManifest $context $reference
            $candidateFiles=$candidate.files
            Assert-ClcCompatibleLayout $priorFiles $candidateFiles
        }
        $workerContext=if (-not $mayHaveReplaced) { $context }
        $live=Get-ClcTreeInventory $layout.application $priorFiles -OtherFiles $candidateFiles -Partial:$mayHaveReplaced -HostContext $workerContext
        if ($attempt.backupVerified) {
            $null=Get-ClcTreeInventory $paths.backup $priorFiles
        } elseif ($mayHaveReplaced) {
            Stop-ClcError Clc.BackupInvalid 'Replacement may have begun and no verified backup is recorded. Preserve the attempt for manual reconciliation.'
        }
        $restoreRoot=$null
        if ($null -ne $context.previous) {
            $restoreRoot=if ($attempt.backupVerified) {$paths.backup} else {$layout.application}
            $configuration=Invoke-ClcApplicationValidation $context $preparation $paths $context.previous $restoreRoot
            if ($configuration.keyStoreCompatibilityId -cne $context.state.current.keyStoreCompatibilityId) {
                Stop-ClcError Clc.ConfigurationInvalid 'The previous release did not validate with the recorded persistent key compatibility identity.'
            }
        }
        $restoreFiles=@(if ($mayHaveReplaced) { $priorFiles })
        $temporary=Join-Path $paths.root 'restore.tmp'
        foreach ($afterShutdown in @($false,$true)) {
            if ($afterShutdown) {
                $live=Get-ClcTreeInventory $layout.application $priorFiles -OtherFiles $candidateFiles -Partial
            }
            Assert-ClcReplacementCapacity $layout $restoreFiles -Recovery
            Assert-ClcEffectContext $context -ProposedApplicationRoot $restoreRoot
            $needsShutdown=$false
            if ($mayHaveReplaced) {
                $iis=Get-ClcLiveIisState $context
                Assert-ClcRecoveryIisState $iis
                $stopped=Test-ClcIisStopped $iis
                $needsShutdown=-not $stopped -or $iis.siteAutoStart -or $iis.poolAutoStart
                if ($afterShutdown -and $needsShutdown) {
                    Stop-ClcError Clc.IisStateUnknown 'IIS did not remain quiescent during recovery preparation. Inspect the site, pool and workers before retrying.'
                }
                if ($restoreFiles.Count) { Assert-ClcPublicationTemporary $temporary }
                Assert-ClcApplicationPublication $context $live $restoreFiles -Restoring -CheckSharing:$stopped
            }
            Assert-ClcRecordPublication $layout.state -Replace
            Assert-ClcRecordPublication $paths.journal -Replace
            if ($null -ne $context.previous) {
                $readinessRecords=Get-ClcUnusedReadinessRecords (Join-Path $paths.root 'recovery-readiness')
            }
            if (-not $needsShutdown) { break }
            try { Sync-ClcLocalRecordVolume $paths.journal }
            catch {
                Stop-ClcError Clc.RecoveryIntentUnconfirmed 'Could not flush recovery preparation before stopping IIS. Preserve the journal and check the deployment volume.'
            }
            Stop-ClcApplication $context
        }
        if ($mayHaveReplaced) { Assert-ClcQuiescent $context }
        # Flush the marker before changing application content or activating the prior release.
        $markerPublished=$false
        try {
            Write-ClcLocalRecord $paths.beforeRecovery $attempt
            $markerPublished=$true
            Sync-ClcLocalRecordVolume $paths.beforeRecovery
        }
        catch {
            if (-not $markerPublished) {
                $markerUncertain=$true
                try { $markerUncertain=Test-ClcStorageEntry $paths.beforeRecovery } catch { }
                if (-not $markerUncertain) { throw }
            }
            Stop-ClcError Clc.RecoveryCommitUnconfirmed 'Could not confirm publication and durability of the recovery commit marker. Preserve the records and check the deployment volume before reconciling the pending attempt.'
        }
        $preparing=$false
        $attempt.phase='Recovering'
        $attempt.reason=$Reason
        $attempt.helper=$preparation.helper
        Write-ClcLocalRecord $paths.journal $attempt -Replace
        $recovering=$true
        $iisEffects=$true
        if ($mayHaveReplaced) {
            Set-ClcApplicationFiles $context $paths.backup $priorFiles $priorFiles $temporary -Candidate $candidateFiles -Partial
        } else {
            Stop-ClcApplication $context
        }
        if ($null -ne $context.previous) {
            $iis=Start-ClcApplication $context $context.previous $configuration $readinessRecords
            $context.state.current=New-ClcCurrent $priorReference $configuration
            $status='RestoredPrevious'
            $releaseId=$context.previous.releaseId
        } else {
            Assert-ClcQuiescent $context
            $null=Get-ClcTreeInventory $layout.application @() -HostContext $context
            $iis=Get-ClcLiveIisState $context
            $status='RestoredEmpty'
            $releaseId=$null
        }
        Assert-ClcEffectContext $context
        $attempt.phase='Restored'
        Write-ClcLocalRecord $paths.journal $attempt -Replace
        $context.state.pending=$null
        Write-ClcAttemptState $context $reference ([ref]$recovering)
        return New-ClcDeploymentResult $status $context $reference $paths $iis $releaseId
    } catch {
        $unknownState=$null -eq $recovering
        if ($recovering -or ($unknownState -and $iisEffects)) {
            Stop-ClcFailedAttempt $_ $context $attempt $paths $iisEffects -PreserveJournal:$unknownState
        }
        $finding=Get-ClcSafeFinding $_
        if ($preparing) {
            try {
                # A helper write can report an error on either side of its atomic rename.
                $durable=Read-ClcLocalRecord $paths.journal attempt
                $durable.errorCode=$finding.code
                Write-ClcLocalRecord $paths.journal $durable -Replace
            } catch { $finding.message+=' Could not record the preparation error. Preserve the journal and inspect the retained evidence.' }
        }
        Stop-ClcError $finding.code $finding.message
    } finally {
        foreach ($handle in $handles) { $handle.Dispose() }
        if ($null -ne $lock) { $lock.Dispose() }
    }
}
