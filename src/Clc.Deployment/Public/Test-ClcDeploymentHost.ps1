function Test-ClcDeploymentHost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ApplicationId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $TargetId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ExpectedRuntimeAccount,
        [Parameter(Mandatory)][ValidateSet('Staging','Production')][string] $RuntimeEnvironment,
        [string] $Hostname
    )
    $result=[ordered]@{applicationId=$ApplicationId;targetId=$TargetId;status='InvalidConfiguration';ready=$false;findings=@()}
    try {
        Assert-ClcPlatform
        $context=Open-ClcHostContext $ApplicationId $TargetId $ExpectedRuntimeAccount $RuntimeEnvironment -ObserveEnvironment -Hostname $Hostname
        if ($Hostname) { $result.https=$context.bindings.https }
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
        try { Assert-ClcInProcessHosting $context -BeforeShutdown }
        catch { $result.findings+=@(Get-ClcSafeFinding $_) }
        $deployment=$context.layout.deployment
        $accessError=[Clc.Deployment.NativeStorage]::GetDirectoryCreateAccessError($deployment)
        if ($accessError -eq 5) {
            $result.findings+=@{code='Clc.InsufficientAccess';message="Grant the deployment account permission to create files and subdirectories in '$deployment'."}
        } elseif ($accessError -ne 0) {
            $result.findings+=@{code='Clc.StorageFailed';message="Could not check creation access on '$deployment' (Windows error $accessError). Check the directory and local storage."}
        }
        try { Open-ClcDeploymentLock $context.layout -Probe }
        catch { $result.findings+=@(Get-ClcSafeFinding $_) }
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
