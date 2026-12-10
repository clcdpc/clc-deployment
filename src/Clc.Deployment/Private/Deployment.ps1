function Assert-ClcRunnableContext {
    param($Context)
    if ($Context.findings.Count -gt 0) {
        Stop-ClcError Clc.HostNotReady (($Context.findings | ForEach-Object {$_.message}) -join ' ')
    }
}

function Assert-ClcEffectContext {
    param($Context,[string] $ProposedApplicationRoot)
    $manager=Open-ClcIis
    try {
        $target=$Context.target
        $resources=Get-ClcIisResources $manager $target
        Assert-ClcIisOwnership $manager $target $resources
        Assert-ClcIisPhysicalIsolation $manager $target
        $bindings=Get-ClcIisBindingSnapshot $manager $resources.site
        $logonSettings=Get-ClcIisLogonSettings $resources.pool
        if ($resources.site.Id -ne $Context.siteId -or -not (Test-ClcIisPoolSettings $resources.pool) -or
            $resources.pool.ProcessModel.IdentityType.ToString() -cne 'SpecificUser' -or
            (Resolve-ClcRuntimeSid $resources.pool.ProcessModel.UserName) -cne $Context.runtimeSid -or
            $logonSettings.logonType -ne $Context.logonSettings.logonType -or
            $logonSettings.manualGroupMembership -ne $Context.logonSettings.manualGroupMembership -or
            $bindings.findings.Count -gt 0 -or $bindings.signature -cne $Context.bindings.signature) {
            Stop-ClcError Clc.IisSettings 'The site, pool identity or logon settings, or HTTPS bindings changed during deployment or recovery.'
        }
        $ancm=Get-ClcIisAncmConfiguration $manager $resources.site -SkipApplicationConfiguration:$Context.ignoreLiveWebConfig
        if ($ProposedApplicationRoot) {
            $inheritedAncm=Assert-ClcAncmAttributeLocks $manager $resources.site $ProposedApplicationRoot -ObserveInheritedEnvironment:$Context.ignoreLiveWebConfig
            if ($Context.ignoreLiveWebConfig) { $ancm=$inheritedAncm }
        }
        $mismatch=Get-ClcIisEnvironmentMismatch $manager $resources $ancm $Context.environment
        if ($mismatch) { Stop-ClcError Clc.IisSettings $mismatch }
    } finally { $manager.Dispose() }
    foreach ($name in $script:ClcHostDirectories) {
        Assert-ClcStoragePath (Join-Path $Context.layout.root $name) -Directory
    }
    Assert-ClcPersistentStorage $Context.layout
    Assert-ClcIisStorage -Write
    $file=$Context.configurationFile
    $file.stream.Position=0
    try {
        $current=Read-ClcStream $file.stream 4194304 ([Diagnostics.Stopwatch]::StartNew()) -Seconds 30
        if ($current.sha256 -cne $file.sha256) { Stop-ClcError Clc.ConfigurationInvalid 'External application configuration changed during the attempt.' }
    } finally { $file.stream.Position=0 }
    $Context.bindings=$bindings
}

function Test-ClcIisStopped {
    param($Iis)
    return $Iis.siteState -ceq 'Stopped' -and $Iis.poolState -ceq 'Stopped' -and $Iis.workerCount -eq 0
}
function Assert-ClcRecoveryIisState {
    param($Iis)
    if ($Iis.siteState -cnotin @('Started','Stopped') -or $Iis.poolState -cnotin @('Started','Stopped') -or
        $Iis.workerCount -gt 1 -or ($Iis.poolState -ceq 'Stopped' -and $Iis.workerCount -ne 0)) {
        Stop-ClcError Clc.IisStateUnknown 'Wait for stable IIS state and reconcile unexpected workers before explicit recovery.'
    }
}
function Assert-ClcQuiescent {
    param($Context)
    $iis=Get-ClcLiveIisState $Context
    if (-not (Test-ClcIisStopped $iis) -or $iis.siteAutoStart -or $iis.poolAutoStart) {
        Stop-ClcError Clc.IisStateUnknown 'Replacement requires a stopped site, stopped pool, zero workers and disabled automatic startup.'
    }
}
function Assert-ClcReplacementSafe {
    param($Context)
    Assert-ClcEffectContext $Context
    Assert-ClcQuiescent $Context
}

function Stop-ClcApplication {
    param($Context)
    Invoke-ClcIisChange $Context DisableStartup
    Invoke-ClcIisChange $Context StopSite
    Invoke-ClcIisChange $Context StopPool
    $null=Wait-ClcIisState $Context Stopped
    Assert-ClcQuiescent $Context
}

function Get-ClcUnusedReadinessRecords {
    param([string] $DiagnosticPrefix)
    $records=@{startup=$DiagnosticPrefix+'-startup.json';commissioned=$DiagnosticPrefix+'-commissioned.json'}
    foreach ($path in $records.Values) {
        if (Test-ClcStorageEntry $path) {
            Stop-ClcError Clc.ContentDrift "The readiness record '$path' already exists. Preserve it and inspect the attempt."
        }
    }
    return $records
}

function Start-ClcApplication {
    param($Context,$Manifest,$Configuration,$ReadinessRecords)
    $Context.ignoreLiveWebConfig=$false
    Assert-ClcReplacementSafe $Context
    Invoke-ClcIisChange $Context StartPool
    Invoke-ClcIisChange $Context StartSite
    $null=Wait-ClcIisState $Context Started
    $null=Wait-ClcApplicationReady $Context $Manifest $Configuration $ReadinessRecords.startup
    Assert-ClcEffectContext $Context
    $null=Get-ClcTreeInventory $Context.layout.application $Manifest.files
    Invoke-ClcIisChange $Context EnableStartup
    $iis=Wait-ClcApplicationReady $Context $Manifest $Configuration $ReadinessRecords.commissioned
    if (-not $iis.siteAutoStart -or -not $iis.poolAutoStart -or $iis.siteState -cne 'Started' -or
        $iis.poolState -cne 'Started' -or $iis.workerCount -ne 1) {
        Stop-ClcError Clc.IisStateUnknown 'Could not confirm the commissioned IIS site, pool, worker and automatic-start flags.'
    }
    Assert-ClcEffectContext $Context
    return $iis
}

function Assert-ClcOrdering {
    param($State,$Tag,[string] $ArchiveSha256,$Previous,[string] $Repository)
    if ($null -ne $Previous -and $Previous.source.repository -cne $Repository) {
        Stop-ClcError Clc.ReleaseMismatch 'The candidate source repository differs from the current deployment.'
    }
    if ($null -eq $State.highWater) { return }
    $previousTag=Get-ClcDeploymentTag $State.highWater.tag
    if ($previousTag.channel -cne $Tag.channel -or $Tag.releaseSequence -lt $previousTag.releaseSequence) {
        Stop-ClcError Clc.SupersededRelease 'The target has already selected a higher release or a different deployment channel.'
    }
    if ($Tag.releaseSequence -eq $previousTag.releaseSequence -and
        ($Tag.tag -cne $previousTag.tag -or $ArchiveSha256 -cne $State.highWater.archiveSha256)) {
        Stop-ClcError Clc.ReleaseMismatch 'This release tag was already recorded with different artifact bytes.'
    }
}
function New-ClcCurrent {
    param($Reference,$Configuration)
    return @{release=$Reference;configurationRevision=$Configuration.revision;keyStoreCompatibilityId=$Configuration.keyStoreCompatibilityId;
        environment=$Configuration.runtimeEnvironment;readyUtc=(Get-ClcUtc)}
}
function New-ClcDeploymentResult {
    param([string] $Status,$Context,$Reference,$Paths,$Iis,[string] $ReleaseId)
    return [pscustomobject][ordered]@{status=$Status;applicationId=$Context.target.applicationId;targetId=$Context.target.targetId;
        releaseId=$ReleaseId;attemptId=$Reference.attemptId;retainedPath=$Paths.root;siteState=$Iis.siteState;poolState=$Iis.poolState;
        configuredBindings=$Context.bindings.configured;validBindings=$Context.bindings.valid;readiness=$Context.readiness;
        workerCount=$Iis.workerCount;siteAutoStart=$Iis.siteAutoStart;poolAutoStart=$Iis.poolAutoStart}
}
function Stop-ClcFailedAttempt {
    param($ErrorRecord,$Context,$Attempt,$Paths,[bool] $IisEffects,[switch] $PreserveJournal)
    $finding=Get-ClcSafeFinding $ErrorRecord
    if (-not $PreserveJournal) {
        $Attempt.errorCode=$finding.code
        try { Write-ClcLocalRecord $Paths.journal $Attempt -Replace } catch { }
    }
    if ($IisEffects) {
        # Each operation independently rechecks the dedicated IIS association.
        # Try both stops even if disabling startup or one stop failed.
        foreach ($operation in @('DisableStartup','StopSite','StopPool')) {
            try { Invoke-ClcIisChange $Context $operation } catch { }
        }
        try { $null=Wait-ClcIisState $Context Stopped } catch { }
    }
    $iis=@{siteState='Unknown';poolState='Unknown';workerCount='Unknown';siteAutoStart='Unknown';poolAutoStart='Unknown'}
    try { $iis=Get-ClcLiveIisState $Context } catch { }
    $message=$finding.message+' Attempt '+$Attempt.release.attemptId+' retained at '+$Paths.root+
        '. Site '+$iis.siteState+', pool '+$iis.poolState+', workers '+$iis.workerCount+
        ', site auto-start '+$iis.siteAutoStart+', pool auto-start '+$iis.poolAutoStart+
        '. Inspect the attempt and reconcile uncertain IIS state before explicit recovery.'
    Stop-ClcError $finding.code $message
}
