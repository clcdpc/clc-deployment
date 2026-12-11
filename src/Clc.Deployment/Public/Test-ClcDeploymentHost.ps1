function Test-ClcDeploymentHost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ApplicationId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $TargetId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedRuntimeAccount,
        [Parameter(Mandatory)][ValidateSet('Staging','Production')][string] $RuntimeEnvironment
    )
    $result=[ordered]@{applicationId=$ApplicationId;targetId=$TargetId;status='InvalidConfiguration';ready=$false;findings=@()}
    try {
        Assert-ClcPlatform
        $context=Open-ClcHostContext $ApplicationId $TargetId $ExpectedRuntimeAccount $RuntimeEnvironment -ObserveEnvironment
        $result.configuredBindings=$context.bindings.configured
        $result.validBindings=$context.bindings.valid
        $result.root=$context.layout.root
        $result.site=$context.target.siteName
        $result.applicationPool=$context.target.applicationPoolName
        $result.siteState=$context.iis.siteState
        $result.poolState=$context.iis.poolState
        $result.workerCount=$context.iis.workerCount
        $result.environmentWarning=$context.environmentWarning
        if ($context.environmentWarning) { Write-Warning $context.environmentWarning }
        $result.findings=$context.findings
        $attributes=Get-ClcPathAttributes $context.layout.lock
        if (($attributes -band [IO.FileAttributes]::ReadOnly) -and -not ($attributes -band [IO.FileAttributes]::Directory)) {
            $result.findings+=@{code='Clc.InsufficientAccess';message="Clear the Read-only attribute on '$($context.layout.lock)' so the deployment lock can be opened for writing."}
        }
        if ($null -ne $context.state.pending -and $null -ne $context.state.pending.backupSha256) {
            $result.status='RecoveryRequired'
            $result.findings+=@{code='Clc.RecoveryRequired';message="Inspect attempt '$($context.state.pending.attemptId)' and its backup before restoring or repairing forward."}
        } elseif ($result.findings.Count) {
            if ($null -eq $context.state.current) { $result.status='InitializedNeedsConfiguration' }
        } else {
            $result.status=if ($null -eq $context.state.current) {'ReadyForFirstDeployment'} else {'ReadyForDeployment'}
            $result.ready=$true
        }
    } catch {
        $finding=Get-ClcSafeFinding $_
        $result.findings=@($finding)
        if ($finding.code -ceq 'Clc.NotInitialized') { $result.status='NotInitialized' }
    }
    return [pscustomobject]$result
}
