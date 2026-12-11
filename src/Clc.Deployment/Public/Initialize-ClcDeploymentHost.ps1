
function Initialize-ClcDeploymentHost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Preview','Initialize')][string] $Operation,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ApplicationId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $TargetId,
        [ValidateNotNullOrEmpty()][string] $SiteName = $ApplicationId,
        [ValidateNotNullOrEmpty()][string] $ApplicationPoolName = $ApplicationId,
        [string] $ExpectedRuntimeAccount,
        [ValidateSet('Production','Staging')][string] $RuntimeEnvironment,
        [pscredential] $RuntimeCredential,
        [bool] $AnonymousAuthentication = $true,
        [ValidateRange(0,600)][Nullable[int]] $AncmShutdownSeconds,
        [bool] $LockAncmShutdown = $false,
        [ValidateRange(1,600)][Nullable[int]] $PoolShutdownSeconds,
        [ValidateRange(0,86400)][Nullable[int]] $PoolIdleSeconds,
        [ValidateSet('OnDemand','AlwaysRunning')][string] $PoolStartMode = 'OnDemand',
        [bool] $PreloadEnabled = $false,
        [Nullable[bool]] $ApplicationInitializationEnabled,
        [object[]] $HttpsBindings = @(),
        [switch] $AdoptExisting,
        [string] $ApplicationConfigurationPath
    )
    Assert-ClcId $TargetId
    Assert-ClcSiteName $SiteName
    Assert-ClcCode $ApplicationPoolName 64
    Assert-ClcId $ApplicationId
    if ($RuntimeEnvironment) { $RuntimeEnvironment=if ($RuntimeEnvironment -ieq 'Staging') { 'Staging' } else { 'Production' } }
    if ($AdoptExisting -and (@('AnonymousAuthentication','AncmShutdownSeconds','LockAncmShutdown','PoolShutdownSeconds',
        'PoolIdleSeconds','PoolStartMode','PreloadEnabled','ApplicationInitializationEnabled') | Where-Object { $PSBoundParameters.ContainsKey($_) })) {
        Stop-ClcError Clc.InvalidContract 'Set IIS tuning separately from existing-host adoption.'
    }
    $PoolStartMode=if ($PoolStartMode -ieq 'AlwaysRunning') { 'AlwaysRunning' } else { 'OnDemand' }
    $manager=$null; $mutex=$null; $held=$false; $mutating=$false
    $result=[ordered]@{status='Preview';applicationId=$ApplicationId;targetId=$TargetId;root=$null;site=$SiteName;applicationPool=$ApplicationPoolName;
        planned=@();created=@();present=@();findings=@();administratorActions=@()}
    try {
        Assert-ClcPlatform
        $layout=Get-ClcHostLayout $ApplicationId
        $result.root=$layout.root
        $target=[ordered]@{schemaVersion=3;recordKind='host';applicationId=$ApplicationId;targetId=$TargetId;
            siteName=$SiteName;applicationPoolName=$ApplicationPoolName;applicationRoot=$layout.application;siteId=0}
        if ($Operation -eq 'Initialize') {
            $mutex=[Threading.Mutex]::new($false,'Global\Clc.Deployment.Initialize')
            try { $held=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held=$true }
            if (-not $held) { Stop-ClcError Clc.DeploymentLocked 'Another initialization is running on this server.' }
        }
        $rootExists=Test-ClcStorageEntry $layout.root
        $manager=Open-ClcIis
        $null=Get-ClcHostingRuntime $manager
        if ($rootExists) {
            $result.present+=@($layout.root)
            Assert-ClcStoragePath $layout.root -Directory
            foreach ($name in $script:ClcHostDirectories) {
                $path=Join-Path $layout.root $name
                if (Test-ClcStorageEntry $path) { $result.present+=@($path) }
            }
        }
        $existing=$null
        if ($rootExists -and (Test-ClcStorageEntry $layout.hostRecord)) {
            $existing=Read-ClcLocalRecord $layout.hostRecord host
            if (-not $PSBoundParameters.ContainsKey('SiteName')) { $target.siteName=$existing.siteName }
            if (-not $PSBoundParameters.ContainsKey('ApplicationPoolName')) { $target.applicationPoolName=$existing.applicationPoolName }
            $result.site=$target.siteName
            $result.applicationPool=$target.applicationPoolName
        }
        $resources=Get-ClcIisResources $manager $target
        if ($null -ne $resources.site) { $result.present+=@('IIS site '+$target.siteName) }
        if ($null -ne $resources.pool) { $result.present+=@('IIS pool '+$target.applicationPoolName) }
        if ($null -ne $existing) {
            foreach ($key in @('applicationId','targetId','siteName','applicationPoolName','applicationRoot')) {
                if ($target[$key] -cne $existing[$key]) { Stop-ClcError Clc.TargetMismatch 'Initialization parameters differ from the recorded host. Inspect the existing host configuration.' }
            }
            Assert-ClcIisOwnership $manager $existing $resources
            Assert-ClcIisPhysicalIsolation $manager $existing
            if ($resources.site.Id -ne $existing.siteId) { Stop-ClcError Clc.IisConflict 'The existing IIS site ID differs from the recorded initialization.' }
            foreach ($name in $script:ClcHostDirectories) { Assert-ClcStoragePath (Join-Path $layout.root $name) -Directory }
            $state=Read-ClcLocalRecord $layout.state state
            if ($state.applicationId -cne $ApplicationId -or $state.targetId -cne $TargetId) { Stop-ClcError Clc.InvalidState }
            $result.status='AlreadyInitialized'
            $result.present+=@($layout.hostRecord,$layout.state)
            $result.administratorActions=@('Run Test-ClcDeploymentHost to inspect the current configuration and deployment state.')
            return [pscustomobject]$result
        }
        if ($AdoptExisting) {
            if (-not $rootExists -or $null -eq $resources.site -or $null -eq $resources.pool) {
                Stop-ClcError Clc.ExistingResources 'Adoption requires the existing application namespace, dedicated site and pool.'
            }
            if ($HttpsBindings.Count -or $null -ne $RuntimeCredential -or $ApplicationConfigurationPath) {
                Stop-ClcError Clc.InvalidContract 'Supply only existing host identity and environment when adopting an existing host.'
            }
            Assert-ClcIisOwnership $manager $target $resources
            Assert-ClcIisPhysicalIsolation $manager $target
            if (-not (Test-ClcIisPoolSettings $resources.pool) -or -not $ExpectedRuntimeAccount -or
                $resources.pool.ProcessModel.IdentityType.ToString() -cne 'SpecificUser' -or
                (Resolve-ClcRuntimeSid $resources.pool.ProcessModel.UserName) -cne (Resolve-ClcRuntimeSid $ExpectedRuntimeAccount)) {
                Stop-ClcError Clc.RuntimeIdentity 'Verify the existing dedicated x64 pool, one-worker configuration and expected SpecificUser account.'
            }
            foreach ($name in $script:ClcHostDirectories | Where-Object { $_ -cne 'Deployment' }) {
                Assert-ClcStoragePath (Join-Path $layout.root $name) -Directory
            }
            $deploymentExists=Test-ClcStorageEntry $layout.deployment
            if ($deploymentExists) {
                Assert-ClcStoragePath $layout.deployment -Directory
                if ([IO.Directory]::EnumerateFileSystemEntries($layout.deployment) | Select-Object -First 1) {
                    Stop-ClcError Clc.ExistingResources 'Preserve and archive the existing Deployment directory before adoption. Adoption requires empty deployment storage.'
                }
            }
            $result.planned=@($layout.state,$layout.hostRecord)
            if (-not $deploymentExists) { $result.planned=@($layout.deployment)+$result.planned }
            $result.administratorActions=@('Run Test-ClcDeploymentHost and check the existing application settings before deploying.')
            if ($Operation -eq 'Preview') { return [pscustomobject]$result }
            $mutating=$true
            if (-not $deploymentExists) { New-ClcHostDirectory $layout.deployment }
            $target.siteId=[long]$resources.site.Id
            Write-ClcInitializationRecords $layout $target
            $result.status='Adopted'
            $result.created=$result.planned
            $result.planned=@()
            return [pscustomobject]$result
        }
        if ($rootExists -or $null -ne $resources.site -or $null -ne $resources.pool) {
            Stop-ClcError Clc.ExistingResources 'The listed resources already exist without a matching completed initialization. Inspect them manually before choosing an unused target.'
        }
        foreach ($location in $manager.GetApplicationHostConfiguration().GetLocationPaths()) {
            if ($location -ieq $target.siteName -or $location.StartsWith(($target.siteName+'/'),[StringComparison]::OrdinalIgnoreCase)) {
                Stop-ClcError Clc.ExistingResources "IIS configuration already contains a location for site '$($target.siteName)'. Have the IIS administrator inspect the retained settings before commissioning."
            }
        }
        if ($LockAncmShutdown -and $null -eq $AncmShutdownSeconds) {
            Stop-ClcError Clc.IisSettings 'Supply AncmShutdownSeconds to lock the site shutdown timeout.'
        }
        if ($PreloadEnabled -and $PoolStartMode -ine 'AlwaysRunning') {
            Stop-ClcError Clc.IisSettings 'Use AlwaysRunning pool start mode when enabling preload.'
        }
        $sid=$null
        if ($ExpectedRuntimeAccount) { $sid=Resolve-ClcRuntimeSid $ExpectedRuntimeAccount }
        if ($null -ne $RuntimeCredential -and (-not $sid -or $RuntimeCredential.Password.Length -eq 0 -or
                (Resolve-ClcRuntimeSid $RuntimeCredential.UserName) -cne $sid)) {
            Stop-ClcError Clc.RuntimeCredential 'Supply a nonempty credential for the same Windows account as ExpectedRuntimeAccount.'
        }
        $configuration=if ($ApplicationConfigurationPath) { Read-ClcCommissioningConfiguration $ApplicationConfigurationPath }
        $bindings=@(Get-ClcCommissioningBinding $HttpsBindings)
        $plannedBindingSnapshot=$null
        if ($bindings.Count) {
            $plannedBindingSnapshot=Get-ClcIisBindingSnapshot $manager @{Name=$target.siteName;Bindings=$bindings} -Planning
            if ($plannedBindingSnapshot.findings.Count) { Stop-ClcError Clc.HttpsBinding ($plannedBindingSnapshot.findings.message -join ' ') }
            foreach ($binding in $bindings) { Assert-ClcTlsRegistrationAvailable $binding }
        }

        # Preview uses the same in-memory configuration, without a password write or TLS registration.
        try {
            $resources=Add-ClcIisResources $manager $target
            Assert-ClcIisOwnership $manager $target $resources
        } catch {
            if ($_.FullyQualifiedErrorId -like 'Clc.*') { throw }
            $cause=$_.Exception.GetBaseException()
            Stop-ClcError Clc.IisSettings ('Could not stage the dedicated IIS site and pool (0x{0:X8}). Check native IIS diagnostics.' -f $cause.HResult)
        }
        $result.planned=@($layout.root)+@($script:ClcHostDirectories | ForEach-Object { Join-Path $layout.root $_ })+
            @($layout.state,$layout.hostRecord,('IIS site '+$SiteName),('IIS pool '+$ApplicationPoolName))
        if ($null -ne $configuration) { $result.planned+=@($layout.config) }
        $runtimeRights=[ordered]@{Application='ReadAndExecute';Config='ReadAndExecute';Keys='Modify';Logs='Modify'}
        $result.runtimeAccount=$null
        $result.runtimeGrants=[ordered]@{}
        $logonSettings=$null
        if ($sid) {
            $result.runtimeAccount=$ExpectedRuntimeAccount
            $result.runtimeGrants=$runtimeRights
            $result.runtimeRootAccess='Traverse'
            $logonSettings=Get-ClcIisLogonSettings $resources.pool
        } else { $result.administratorActions+=@('Grant the expected IIS worker inherited Read and Execute on Application and Config and Modify on Keys and Logs.') }
        if ($null -eq $RuntimeCredential) { $result.administratorActions+=@('Set the dedicated pool to the expected specific Windows account using approved credentials.') }
        if (-not $RuntimeEnvironment) { $result.administratorActions+=@('Confirm or set the expected ASP.NET Core runtime environment on the dedicated pool.') }
        if (-not $bindings.Count) { $result.administratorActions+=@('Configure dedicated HTTPS bindings with existing trusted local certificates.') }
        if ($null -eq $configuration) { $result.administratorActions+=@('Provision the reviewed external Config\application.json.') }
        $result.administratorActions+=@('Provision application dependencies and any existing keys the application needs.',
            'Run Test-ClcDeploymentHost before the first release. Keep the site and pool stopped with automatic startup disabled.')
        $result.credentialsSupplied=$null -ne $RuntimeCredential
        $result.configurationProvisioned=$false
        $result.provisionApplicationConfiguration=$null -ne $configuration
        $result.iis=[ordered]@{siteState='Stopped';siteAutoStart=$false;bindings=@();physicalPath=$layout.application;
            poolState='Stopped';poolAutoStart=$false;managedRuntime='';pipeline='Integrated';enable32Bit=$false;
            maxWorkers=1;loadUserProfile=$true;setProfileEnvironment=$true;overlappingRecycling=$false;initialIdentity='ApplicationPoolIdentity';
            runtimeEnvironment=$RuntimeEnvironment;anonymousAuthentication=$AnonymousAuthentication;hostingModel='inprocess';
            ancmShutdownSeconds=$AncmShutdownSeconds;lockAncmShutdown=$LockAncmShutdown;poolShutdownSeconds=$PoolShutdownSeconds;
            poolIdleSeconds=$PoolIdleSeconds;poolStartMode=$PoolStartMode;preloadEnabled=$PreloadEnabled;
            applicationInitializationEnabled=$ApplicationInitializationEnabled}
        $result.iis.bindings=@(foreach ($binding in $bindings) {
            $address=if ($binding.BindingInformation.StartsWith('*:',[StringComparison]::Ordinal)) { '*' } else { $binding.EndPoint.Address.ToString() }
            [ordered]@{hostname=$binding.Host;bindingInformation=$binding.BindingInformation;address=$address;port=$binding.EndPoint.Port;sni=$binding.SslFlags -eq 1;
                certificateThumbprint=[Convert]::ToHexString($binding.CertificateHash);certificateStore=$binding.CertificateStoreName}
        })
        Set-ClcIisCommissioning $manager $resources $result.iis
        if ($null -ne $RuntimeCredential) {
            Set-ClcIisSpecificIdentity $resources.pool $RuntimeCredential $sid $logonSettings.logonType -Preview:($Operation -eq 'Preview')
            $result.iis.initialIdentity='SpecificUser'
        }
        if ($Operation -eq 'Preview') { return [pscustomobject]$result }

        $mutating=$true
        try {
            New-ClcHostDirectory $layout.root $sid Traverse
            foreach ($name in $script:ClcHostDirectories) {
                $rights=if ($runtimeRights.Contains($name)) { $runtimeRights[$name] } else { 0 }
                New-ClcHostDirectory (Join-Path $layout.root $name) $sid $rights -InheritRuntimeRights
            }
        } catch { Stop-ClcError Clc.IisInitializationFailed 'Could not create the protected host directories and their runtime grants.' }
        if ($null -ne $configuration) {
            try {
                Write-ClcLocalBytes $layout.config $configuration.bytes
                $stream=Open-ClcReadFile $layout.config
                try {
                    if ((Read-ClcStream $stream 4194304 ([Diagnostics.Stopwatch]::StartNew())).sha256 -cne $configuration.sha256) {
                        throw 'Configuration copy could not be verified.'
                    }
                } finally { $stream.Dispose() }
            } catch { Stop-ClcError Clc.ConfigurationInvalid 'Could not provision and verify the protected Config\application.json. Check the destination and its inherited permissions.' }
            $result.configurationProvisioned=$true
        }
        try {
            foreach ($binding in $bindings) {
                Assert-ClcTlsRegistrationAvailable $binding
                $null=$resources.site.Bindings.Add($binding.BindingInformation,$binding.CertificateHash,$binding.CertificateStoreName,$binding.SslFlags)
            }
            if ($null -eq $RuntimeCredential) { $manager.CommitChanges() }
            elseif (-not [Clc.Commissioning.Native]::CommitIisWithCredential($manager)) { throw 'IIS credential commit failed.' }
        } catch {
            if ($_.FullyQualifiedErrorId -like 'Clc.HttpsBinding,*') { throw }
            Stop-ClcError Clc.IisInitializationFailed 'IIS refused the stopped site or pool configuration. Inspect local IIS diagnostics.'
        }
        $manager.Dispose(); $manager=$null
        $manager=Open-ClcIis
        $resources=Get-ClcIisResources $manager $target
        Assert-ClcIisOwnership $manager $target $resources
        Assert-ClcIisPhysicalIsolation $manager $target
        if ($null -eq $resources.site.Bindings -or $resources.site.Bindings.Count -ne $bindings.Count) {
            Stop-ClcError Clc.IisInitializationFailed 'Could not verify the newly initialized IIS site binding count.'
        }
        $unbound=$bindings.Count -eq 0
        if (-not $unbound) {
            $observed=Get-ClcIisBindingSnapshot $manager $resources.site
            if ($observed.findings.Count -or $observed.valid -ne $plannedBindingSnapshot.valid) {
                Stop-ClcError Clc.HttpsBinding 'Could not verify the IIS bindings and selected certificates after commit.'
            }
        }
        $iis=Get-ClcIisState $manager $resources -UnboundInitialization:$unbound
        if ($iis.poolState -cne 'Stopped') {
            Stop-ClcError Clc.IisStateUnknown 'Could not verify that the newly initialized IIS pool is stopped.'
        }
        if ($iis.siteState -cne 'Stopped' -and (-not $unbound -or $iis.siteState -cnotin @('Unknown','Unavailable'))) {
            Stop-ClcError Clc.IisStateUnknown 'The newly initialized IIS site reported an unexpected runtime state.'
        }
        if ($iis.workerCount -ne 0) {
            Stop-ClcError Clc.IisInitializationFailed 'The newly initialized IIS pool has unexpected worker processes.'
        }
        if ($iis.siteAutoStart -or $iis.poolAutoStart) {
            Stop-ClcError Clc.IisInitializationFailed 'Automatic startup must be disabled on the newly initialized IIS site and pool.'
        }
        Assert-ClcIisCommissioning $manager $resources $result.iis
        if ($null -ne $RuntimeCredential -and ((Resolve-ClcRuntimeSid $resources.pool.ProcessModel.UserName) -cne $sid -or
                -not $resources.pool.ProcessModel.Attributes['password'].IsProtected)) {
            Stop-ClcError Clc.RuntimeCredential 'Could not verify the expected IIS account and protected credential storage after commit.'
        }
        if ($sid) {
            $observedLogonSettings=Get-ClcIisLogonSettings $resources.pool
            if ($null -ne $RuntimeCredential -and $observedLogonSettings.logonType -ne $logonSettings.logonType) {
                Stop-ClcError Clc.RuntimeCredential 'The committed IIS pool logon type differs from the one used to verify the credential.'
            }
        }
        $result.iis.siteState=$iis.siteState
        $result.iis.poolState=$iis.poolState
        $target.siteId=[long]$resources.site.Id
        Write-ClcInitializationRecords $layout $target
        $result.status='InitializedNeedsConfiguration'
        $result.created=$result.planned
        $result.planned=@()
        return [pscustomobject]$result
    } catch {
        $finding=Get-ClcSafeFinding $_
        if ($Operation -eq 'Preview') {
            $result.status='Blocked'
            $result.findings=@($finding)
            return [pscustomobject]$result
        }
        if ($mutating) {
            if ($finding.code -ceq 'Clc.OperationFailed') {
                $finding=@{code='Clc.IisInitializationFailed';message='Could not verify the committed IIS configuration.'}
            }
            $finding.message+=' Preserve and inspect the partial scaffold locally using the failed initialization procedure in the setup guide.'
        }
        Stop-ClcError $finding.code $finding.message
    } finally {
        if ($null -ne $manager) { $manager.Dispose() }
        if ($held) { $mutex.ReleaseMutex() }
        if ($null -ne $mutex) { $mutex.Dispose() }
    }
}


function Write-ClcInitializationRecords {
    param($Layout,$Target)
    $state=@{schemaVersion=2;recordKind='state';applicationId=$Target.applicationId;targetId=$Target.targetId;current=$null;pending=$null}
    Write-ClcLocalRecord $Layout.state $state
    Write-ClcLocalRecord $Layout.hostRecord $Target
    Sync-ClcLocalRecordVolume $Layout.state
}
