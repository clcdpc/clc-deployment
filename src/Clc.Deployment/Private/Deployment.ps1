function Assert-ClcRunnableContext {
    param($Context)
    if ($Context.findings.Count) { Stop-ClcError Clc.HostNotReady ($Context.findings.message -join ' ') }
}

function Test-ClcIisStopped {
    param($Iis)
    return $Iis.siteState -ceq 'Stopped' -and $Iis.poolState -ceq 'Stopped' -and
        $Iis.workerCount -eq 0 -and -not $Iis.siteAutoStart -and -not $Iis.poolAutoStart
}

function Assert-ClcReplacementSafe {
    param($Context)
    Assert-ClcStoragePath $Context.layout.application -Directory
    Assert-ClcPersistentIsolation $Context.layout
    $manager=Open-ClcIis
    try {
        $resources=Get-ClcIisResources $manager $Context.target
        Assert-ClcIisOwnership $manager $Context.target $resources
        Assert-ClcIisPhysicalIsolation $manager $Context.target
        if ($resources.site.Id -ne $Context.siteId -or -not (Test-ClcIisStopped (Get-ClcIisState $manager $resources))) {
            Stop-ClcError Clc.IisStateUnknown 'Replacement requires the recorded site and pool stopped, with zero workers and automatic startup disabled.'
        }
    } finally { $manager.Dispose() }
}

function Stop-ClcApplication {
    param($Context)
    Write-Host "Stopping IIS site '$($Context.target.siteName)' and pool '$($Context.target.applicationPoolName)'."
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $workers=[Collections.Generic.List[Diagnostics.Process]]::new()
    $findings=[Collections.Generic.List[object]]::new()
    try {
        $ids=@()
        try { $ids=(Get-ClcLiveIisState $Context).workerIds }
        catch { $findings.Add((Get-ClcSafeFinding $_)) }
        foreach ($id in $ids) {
            try {
                $process=[Diagnostics.Process]::GetProcessById($id)
                $workers.Add($process)
                $null=$process.SafeHandle
            } catch [ArgumentException] { continue }
            catch { $findings.Add(@{code='Clc.IisStateUnknown';message="Could not open a handle to IIS worker $id."}) }
        }
        foreach ($operation in @('DisableStartup','StopSite','StopPool')) {
            try { Invoke-ClcIisChange $Context $operation }
            catch {
                $finding=Get-ClcSafeFinding $_
                $findings.Add(@{code=$finding.code;message="IIS $operation failed. $($finding.message)"})
            }
        }
        try {
            if (-not (Test-ClcIisStopped (Wait-ClcIisState $Context Stopped))) {
                Stop-ClcError Clc.IisStateUnknown 'Could not confirm stopped IIS with zero workers and automatic startup disabled.'
            }
        } catch { $findings.Add((Get-ClcSafeFinding $_)) }
        foreach ($worker in $workers) {
            try {
                $remaining=[Math]::Max(0,$Context.iisStopSeconds*1000-$clock.ElapsedMilliseconds)
                if (-not $worker.WaitForExit([int]$remaining)) {
                    Stop-ClcError Clc.IisStateUnknown "IIS worker $($worker.Id) did not exit."
                }
            } catch { $findings.Add((Get-ClcSafeFinding $_)) }
        }
        if ($findings.Count) {
            Stop-ClcError $findings[0].code ($findings.message -join ' ')
        }
    } finally { foreach ($worker in $workers) { $worker.Dispose() } }
}

function Start-ClcApplication {
    param($Context,$Manifest)
    Assert-ClcInProcessHosting $Context
    Write-Host "Starting IIS site '$($Context.target.siteName)' and pool '$($Context.target.applicationPoolName)'."
    Invoke-ClcIisChange $Context StartPool
    Invoke-ClcIisChange $Context StartSite
    $null=Wait-ClcIisState $Context Started
    $ready=Wait-ClcApplicationReady $Context $Manifest
    Invoke-ClcIisChange $Context EnableStartup
    $iis=Get-ClcLiveIisState $Context
    if ($ready -and $ready.workerIds -and $ready.workerIds[0] -notin $iis.workerIds) { $iis=Wait-ClcApplicationReady $Context $Manifest }
    if ($iis.siteState -cne 'Started' -or $iis.poolState -cne 'Started' -or $iis.workerCount -ne 1 -or
        -not $iis.siteAutoStart -or -not $iis.poolAutoStart) {
        Stop-ClcError Clc.IisStateUnknown 'Could not confirm the ready application and IIS automatic startup.'
    }
    return $iis
}

function Assert-ClcOrdering {
    param($Previous,$Release)
    if ($null -eq $Previous) { return }
    $tag=Get-ClcDeploymentTag $Release.tag
    $prior=Get-ClcDeploymentTag $Previous.tag
    if ($Previous.repository -cne $Release.repository -or $prior.channel -cne $tag.channel) {
        Stop-ClcError Clc.ReleaseMismatch 'Use the same repository and release channel as the recorded deployment.'
    }
    if ($tag.releaseSequence -lt $prior.releaseSequence) {
        Stop-ClcError Clc.SupersededRelease "Release '$($Release.tag)' is older than '$($Previous.tag)'. Deploy the same qualified artifact or a newer release."
    }
    if ($tag.releaseSequence -eq $prior.releaseSequence -and
        ($Release.tag -cne $Previous.tag -or $Release.archiveSha256 -cne $Previous.archiveSha256 -or $Release.sourceCommit -cne $Previous.sourceCommit)) {
        Stop-ClcError Clc.ReleaseMismatch 'The recorded release version requires identical tag, source and archive bytes.'
    }
}

function Restore-ClcBeforeReplacement {
    param($Context)
    $pending=$Context.state.pending
    # An absent backup digest proves replacement was never authorized.
    $previous=$pending.previousIis
    $iis=Get-ClcLiveIisState $Context
    if ($iis.poolState -cne $previous.poolState -or $iis.siteState -cne $previous.siteState) {
        Assert-ClcInProcessHosting $Context -BeforeShutdown
        Stop-ClcApplication $Context
        if ($previous.siteState -ceq 'Started') { Assert-ClcInProcessHosting $Context }
        if ($previous.poolState -ceq 'Started') { Invoke-ClcIisChange $Context StartPool }
        if ($previous.siteState -ceq 'Started') { Invoke-ClcIisChange $Context StartSite }
    }
    Invoke-ClcIisChange $Context RestoreStartup
    $iis=Get-ClcLiveIisState $Context
    if ($previous.poolState -ceq 'Stopped' -and $iis.workerCount -ne 0) {
        Stop-ClcError Clc.IisStateUnknown 'The prior pool state was stopped and workers are still present.'
    }
    foreach ($key in @('poolState','siteState','poolAutoStart','siteAutoStart')) {
        if ($iis[$key] -ne $previous[$key]) {
            Stop-ClcError Clc.IisStateUnknown 'Application files are intact. Check the previous IIS state and retry once IIS is stable.'
        }
    }
    $Context.state.pending=$null
    Save-ClcDeploymentState $Context
    return $iis
}

function New-ClcDeploymentResult {
    param([string] $Status,$Context,[string] $AttemptId,$Iis,[string] $ReleaseId,[string] $Backup)
    return [pscustomobject][ordered]@{
        status=$Status;applicationId=$Context.target.applicationId;targetId=$Context.target.targetId
        releaseId=$ReleaseId;attemptId=$AttemptId;backupPath=$Backup;siteState=$Iis.siteState;poolState=$Iis.poolState
        workerCount=$Iis.workerCount;siteAutoStart=$Iis.siteAutoStart;poolAutoStart=$Iis.poolAutoStart;readiness=$Context.readiness
    }
}

function Stop-ClcFailedCutover {
    param($Context,$Cutover,$Finding,[string] $Stage)
    $message="$Stage failed. $($Finding.message)"
    $state=$null
    try { $state=Read-ClcLocalRecord $Context.layout.state state } catch { }
    $paths=Get-ClcAttemptPaths $Context.layout $Cutover.attemptId
    try {
        $evidence=@{stage=$Stage;code=$Finding.code;utc=(Get-ClcUtc)}
        Write-ClcLocalBytes (Join-Path $paths.root ('failure-'+[guid]::NewGuid().ToString('N')+'.json')) (
            [Text.Encoding]::UTF8.GetBytes(($evidence | ConvertTo-Json -Compress)))
    } catch { }

    if ($null -eq $state -or $state.applicationId -cne $Context.target.applicationId -or
        $state.targetId -cne $Context.target.targetId -or $null -eq $state.pending -or
        $state.pending.attemptId -cne $Cutover.attemptId -or $state.pending.backupSha256 -cne $Cutover.backupSha256) {
        $message+=" Could not confirm the cutover record at '$($Context.layout.state)'. Preserve it and '$($paths.root)'. Verify state and IIS before retrying."
    } elseif ($null -eq $state.pending.backupSha256) {
        $Context.state=$state
        $restored=$false
        try {
            $null=Restore-ClcBeforeReplacement $Context
            $restored=$true
        } catch {
            $message+=" Application files are intact. IIS state could not be restored. $((Get-ClcSafeFinding $_).message) Evidence: '$($paths.root)'."
        }
        if ($restored) {
            Stop-ClcError $Finding.code "$message Application files are intact and the prior IIS state was restored. Retry after correcting the cause. Evidence: '$($paths.root)'."
        }
    } else {
        $message+=" Cutover needs recovery or explicit repair-forward. Attempt $($Cutover.attemptId). Backup: '$($paths.backup)'."
    }
    try { Stop-ClcApplication $Context }
    catch { $message+=" IIS shutdown could not be confirmed. $((Get-ClcSafeFinding $_).message) Inspect the site, pool and workers before recovery." }
    Stop-ClcError $Finding.code $message
}
