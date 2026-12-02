
BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    function New-LifecycleFixture {
        param([string] $TargetId='probe-dev')
        $parent=New-TestWorkspace
        $appRoot=Join-Path $parent 'clc-probe'
        $deployment=Join-Path $appRoot 'Deployment'
        $layout=@{root=$appRoot;programData=$parent;deployment=$deployment;application=(Join-Path $appRoot 'Application');
            config=(Join-Path $appRoot 'Config\application.json');keys=(Join-Path $appRoot 'Keys');logs=(Join-Path $appRoot 'Logs');
            inbox=(Join-Path $appRoot 'Inbox');hostRecord=(Join-Path $deployment 'host.json');state=(Join-Path $deployment 'state.json');
            lock=(Join-Path $deployment 'deployment.lock')}
        $init=@{ApplicationId='probe';TargetId=$TargetId;SiteName='Probe Dev';ApplicationPoolName='Probe.Dev'}
        $identity=@{ApplicationId='probe';TargetId=$TargetId;ExpectedRuntimeAccount='example\probe-service';RuntimeEnvironment='Staging'}
        $pool=@{Name=$init.ApplicationPoolName;AutoStart=$false;State='Stopped';ManagedRuntimeVersion='';
            ManagedPipelineMode='Integrated';Enable32BitAppOnWin64=$false;
            ProcessModel=@{IdentityType='ApplicationPoolIdentity';UserName='';MaxProcesses=1;LoadUserProfile=$true;manualGroupMembership=$false;LogonType='LogonBatch'};
            Recycling=@{DisallowOverlappingRotation=$true}}
        $directory=@{Path='/';PhysicalPath=$layout.application}
        $app=@{Path='/';ApplicationPoolName=$pool.Name;VirtualDirectories=@{'/'=$directory}}
        $site=@{Name=$init.SiteName;Id=42;Applications=@{'/'=$app};State='Stopped';ServerAutoStart=$false;Bindings=@()}
        $iis=@{siteState='Stopped';poolState='Stopped';workerCount=0;siteAutoStart=$false;poolAutoStart=$false}
        $manager=[pscustomobject]@{Sites=@($site)}
        $manager | Add-Member ScriptMethod Dispose {}
        $global:ClcTestLifecycle=@{parent=$parent;layout=$layout;init=$init;identity=$identity;iis=$iis;manager=$manager;site=$site;pool=$pool;
            responses=@{};aliasHealthy=$false;created=$false;conflict=$false;stoppedScaffold=$true;environment=$false;unusableWebConfig=$false;acl=$true;health=$true;operations=[Collections.Generic.List[string]]::new()}
        $manager | Add-Member ScriptMethod CommitChanges { $global:ClcTestLifecycle.created=$true }
        return $global:ClcTestLifecycle
    }

    function Set-LifecycleMocks {
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        Mock Get-ClcHostLayout -ModuleName Clc.Deployment { $global:ClcTestLifecycle.layout }
        Mock Assert-ClcInitializationAccess -ModuleName Clc.Deployment {}
        Mock Open-ClcIis -ModuleName Clc.Deployment { $global:ClcTestLifecycle.manager }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'mock-dotnet' }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            if ($fixture.created) { return @{site=$fixture.site;pool=$fixture.pool} }
            if ($fixture.conflict) { return @{site=$fixture.site;pool=$null} }
            return @{site=$null;pool=$null}
        }
        Mock Add-ClcIisResources -ModuleName Clc.Deployment {}
        Mock Assert-ClcIisOwnership -ModuleName Clc.Deployment {}
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
        Mock Get-ClcIisState -ModuleName Clc.Deployment { $global:ClcTestLifecycle.iis.Clone() }
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment {
            if ($Account -ieq 'example\probe-service') { return 'S-1-5-21-1-2-3-42' }
            if ($Account -ieq 'IIS APPPOOL\Probe.Dev') { return 'S-1-5-82-1-2-3-4-5' }
            return 'S-1-5-21-1-2-3-43'
        }
        Mock Assert-ClcRuntimeIdentity -ModuleName Clc.Deployment {}
        Mock Test-ClcBindingCertificate -ModuleName Clc.Deployment { $true }
        Mock Test-ClcIisEnvironment -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            $webConfig=Join-Path $fixture.layout.application 'web.config'
            if ($fixture.unusableWebConfig -and -not $SkipApplicationConfiguration -and [IO.File]::Exists($webConfig)) { return $false }
            return $fixture.environment
        }
        Mock Get-ClcSecurityObservation -ModuleName Clc.Deployment { @{bytes=[byte[]]@();ownerSid='S-1-5-18'} }
        Mock Get-ClcEffectiveAccess -ModuleName Clc.Deployment { 0 }
        Mock Assert-ClcKeyAccess -ModuleName Clc.Deployment {}
        Mock Assert-ClcAccess -ModuleName Clc.Deployment {}
        Mock Assert-ClcApplicationAcl -ModuleName Clc.Deployment {}
        Mock Assert-ClcRuntimeAccess -ModuleName Clc.Deployment {
            if (-not $global:ClcTestLifecycle.acl) { throw 'private fixture sentinel' }
        }
        Mock New-ClcHostDirectory -ModuleName Clc.Deployment {
            if ([IO.Directory]::Exists($Path)) { throw 'Fixture already exists' }
            $null=[IO.Directory]::CreateDirectory($Path)
        }
        Mock Set-ClcManagedOwner -ModuleName Clc.Deployment {}
        Mock Set-ClcInstalledFileAcl -ModuleName Clc.Deployment {}
        Mock Invoke-ClcIisChange -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            $fixture.operations.Add($Operation)
            switch ($Operation) {
                DisableStartup { $fixture.iis.siteAutoStart=$false; $fixture.iis.poolAutoStart=$false }
                EnableStartup { $fixture.iis.siteAutoStart=$true; $fixture.iis.poolAutoStart=$true }
                StopSite { $fixture.iis.siteState='Stopped' }
                StopPool { $fixture.iis.poolState='Stopped'; $fixture.iis.workerCount=0 }
                StartPool { $fixture.iis.poolState='Started' }
                StartSite { $fixture.iis.siteState='Started'; $fixture.iis.workerCount=1 }
            }
        }
        Mock Invoke-ClcApplicationValidation -ModuleName Clc.Deployment {
            $global:ClcTestLifecycle.responses[$Manifest.releaseId]=@{readinessContractVersion=1;status='ready';applicationId=$Manifest.applicationId;releaseId=$Manifest.releaseId;
                sourceCommit=$Manifest.source.commit;runtimeEnvironment=$Context.environment;configurationRevision='revision-one'}
            return @{revision='revision-one';keyStoreCompatibilityId='key-store-one';runtimeEnvironment=$Context.environment}
        }
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            if (-not $global:ClcTestLifecycle.health) { throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new('Synthetic readiness failure.'),'Clc.ReadinessFailed','InvalidData',$null) }
            $fixture=$global:ClcTestLifecycle
            $state=Get-Content $fixture.layout.state -Raw | ConvertFrom-Json
            $journal=Get-Content (Join-Path $fixture.layout.deployment ('attempt-'+$state.pending.attemptId+'/attempt.json')) -Raw | ConvertFrom-Json
            $reference=if ($journal.phase -ceq 'Recovering') { $state.current.release } else { $state.pending }
            $body=$fixture.responses[$reference.tag.Replace('.','-')]
            foreach ($uri in $Endpoints) {
                if ($uri -notlike 'https://probe.invalid/*' -and -not $fixture.aliasHealthy) { @{Accepted=$false;Status='Timeout'} }
                else { @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))} }
            }

        }
    }

    function Set-TestBindings($Fixture) {
        $Fixture.site.Bindings=@(foreach ($hostname in @('probe.invalid','alias.invalid')) {
            @{Protocol='https';Host=$hostname;EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,443);
                SslFlags=1;CertificateHash=[byte[]](1,2,3);CertificateStoreName='My'}
        })
    }

    function Initialize-TestTarget {
        param($Fixture)
        $initialize=$Fixture.init
        $null=Initialize-ClcDeploymentHost -Operation Initialize @initialize
        $Fixture.pool.ProcessModel.IdentityType='SpecificUser'
        $Fixture.pool.ProcessModel.UserName='example\probe-service'
        Set-TestBindings $Fixture
        $Fixture.environment=$true
        [IO.File]::WriteAllText($Fixture.layout.config,'private fixture sentinel')
        [IO.File]::WriteAllText((Join-Path $Fixture.layout.keys 'key.xml'),'persistent-key')
        [IO.File]::WriteAllText((Join-Path $Fixture.layout.logs 'example.log'),'persistent-log')
    }

    function New-LifecycleRelease {
        param($Fixture,[int] $Sequence,[string] $ApplicationId='probe',[string] $ReleaseId,[string] $Tag)
        if (-not $Tag) { $Tag='v1.0.0-dev.'+$Sequence }
        $build=Join-Path $Fixture.parent ('build-'+[guid]::NewGuid().ToString('N'))
        $inputs=New-TestPublish $build
        $metadata=Get-TestMetadata
        $metadata.applicationId=$ApplicationId
        $metadata.targetId=$Fixture.identity.TargetId
        $metadata.releaseId=if ($ReleaseId) {$ReleaseId} else {$Tag.Replace('.','-')}
        Write-TestJson $inputs.MetadataPath $metadata
        [IO.File]::WriteAllText((Join-Path $inputs.PublishRoot 'Probe.dll'),('synthetic release '+$Sequence))
        $package=New-ClcRelease @inputs
        $parameters=$Fixture.identity.Clone()
        $parameters.ArchivePath=$package.archivePath
        $parameters.ExpectedSha256=$package.archiveSha256
        $parameters.ReleaseTag=$Tag
        $parameters.ExpectedSourceCommit=$metadata.source.commit
        $parameters.ExpectedRepository=$metadata.source.repository
        return $parameters
    }

    function Get-LifecycleState($Fixture) {
        Get-Content -LiteralPath $Fixture.layout.state -Raw | ConvertFrom-Json -AsHashtable
    }
    function Get-UnresolvedAttempt($Fixture) {
        $state=Get-LifecycleState $Fixture
        $attemptId=$state.pending.attemptId
        return @{id=$attemptId;root=(Join-Path $Fixture.layout.deployment ('attempt-'+$attemptId))}
    }
}
AfterAll { Remove-Variable ClcTestLifecycle -Scope Global -ErrorAction SilentlyContinue }

Describe 'Host initialization and validation with synthetic IIS observations' {
    BeforeEach { $fixture=New-LifecycleFixture; Set-LifecycleMocks; $initialize=$fixture.init; $identity=$fixture.identity }
    AfterEach { Remove-TestWorkspace $fixture.parent }

    It 'previews the exact scaffold and stopped IIS settings without writing anything' {
        $result=Initialize-ClcDeploymentHost -Operation Preview @initialize
        $result.status | Should -BeExactly 'Preview'
        $result.root | Should -BeExactly $fixture.layout.root
        $result.planned.Count | Should -Be 11
        $result.iis.siteAutoStart | Should -BeFalse
        $result.iis.poolAutoStart | Should -BeFalse
        $result.iis.bindings | Should -BeNullOrEmpty
        $result.iis.initialIdentity | Should -Be 'ApplicationPoolIdentity'
        $result.iis.managedRuntime | Should -Be ''
        $result.iis.pipeline | Should -Be 'Integrated'
        $result.iis.enable32Bit | Should -BeFalse
        $result.iis.maxWorkers | Should -Be 1
        $result.iis.loadUserProfile | Should -BeTrue
        $result.iis.overlappingRecycling | Should -BeFalse
        $fixture.created | Should -BeFalse
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
        @(Get-ChildItem -LiteralPath $fixture.parent -Force).Count | Should -Be 0
    }

    It 'resolves independent overrides for a fresh host' -ForEach @(
        @{Overrides=@{};Site='probe';Pool='probe'},
        @{Overrides=@{SiteName='Reports Portal'};Site='Reports Portal';Pool='probe'},
        @{Overrides=@{ApplicationPoolName='Reports.Pool'};Site='probe';Pool='Reports.Pool'}
    ) {
        $result=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev @Overrides
        @($result.site,$result.applicationPool) | Should -Be @($Site,$Pool)
        { Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev -ApplicationPoolName 'bad/pool' } | Should -Throw
    }

    It 'creates only the scaffold and returns already initialized on the same request' {
        $sentinel=Join-Path $fixture.parent 'other-site.txt'
        [IO.File]::WriteAllText($sentinel,'preserve')
        $first=Initialize-ClcDeploymentHost -Operation Initialize @initialize
        $first.status | Should -Be 'InitializedNeedsConfiguration'
        $first.created.Count | Should -Be 11
        ($fixture.iis.siteState,$fixture.iis.poolState) | Should -Be @('Stopped','Stopped')
        (Get-ChildItem -LiteralPath $fixture.layout.root -Directory).Name | Sort-Object | Should -Be @('Application','Config','Deployment','Inbox','Keys','Logs')
        [IO.File]::Exists($fixture.layout.config) | Should -BeFalse
        $record=Get-Content $fixture.layout.hostRecord -Raw | ConvertFrom-Json -AsHashtable
        $record.schemaVersion | Should -Be 2
        $record.Contains('readinessUri') | Should -BeFalse
        $before=Get-TestTreeHashes $fixture.layout.root
        $initialize.Remove('SiteName')
        $initialize.Remove('ApplicationPoolName')
        (Initialize-ClcDeploymentHost -Operation Preview @initialize).site | Should -BeExactly 'Probe Dev'
        (Initialize-ClcDeploymentHost -Operation Preview @initialize -SiteName Other).status | Should -Be 'Blocked'
        (Initialize-ClcDeploymentHost -Operation Initialize @initialize).status | Should -Be 'AlreadyInitialized'
        (Get-TestTreeHashes $fixture.layout.root) | Should -BeExactly $before
        [IO.File]::ReadAllText($sentinel) | Should -BeExactly 'preserve'
        Should -Invoke Invoke-ClcIisChange -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'refuses a partial scaffold or a competing IIS name' -ForEach @(@{Case='Directory'},@{Case='IIS'}) {
        if ($Case -ceq 'Directory') { $null=[IO.Directory]::CreateDirectory($fixture.layout.root) }
        else { $fixture.conflict=$true }
        $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize
        $preview.status | Should -Be 'Blocked'
        $preview.present.Count | Should -Be 1
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'reports a missing host, missing manual settings and ready stopped host without exposing secrets' {
        (Test-ClcDeploymentHost @identity).status | Should -Be 'NotInitialized'
        $null=Initialize-ClcDeploymentHost -Operation Initialize @initialize
        $result=Test-ClcDeploymentHost @identity
        $result.status | Should -Be 'InitializedNeedsConfiguration'
        $result.findings.code | Should -Contain 'Clc.RuntimeIdentity'
        $result.findings.code | Should -Contain 'Clc.HttpsBinding'
        $result.findings.code | Should -Contain 'Clc.ConfigurationMissing'
        $fixture.pool.ProcessModel.IdentityType='SpecificUser'
        $fixture.pool.ProcessModel.UserName=$identity.ExpectedRuntimeAccount
        Set-TestBindings $fixture
        $fixture.environment=$true
        [IO.File]::WriteAllText($fixture.layout.config,'private fixture sentinel')
        $before=Get-TestTreeHashes $fixture.layout.root
        $ready=Test-ClcDeploymentHost @identity
        $ready.status | Should -Be 'ReadyForFirstDeployment'
        $ready.siteState | Should -Be 'Stopped'
        $ready.poolState | Should -Be 'Stopped'
        ($ready | ConvertTo-Json -Depth 6) | Should -Not -Match 'private fixture sentinel|example'
        (Get-TestTreeHashes $fixture.layout.root) | Should -BeExactly $before
        Should -Invoke Invoke-ClcIisChange -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'rejects mismatched identity, TLS, runtime access, environment, or application path' -ForEach @(
        @{Case='Account';Code='Clc.RuntimeIdentity'},@{Case='PoolGroups';Code='Clc.RuntimeIdentity'},@{Case='TLS';Code='Clc.HttpsBinding'},
        @{Case='ACL';Code='Clc.RuntimeAccess'},@{Case='Environment';Code='Clc.IisEnvironment'},@{Case='Path';Code='Clc.TargetMismatch'}
    ) {
        Initialize-TestTarget $fixture
        switch ($Case) {
            Account { $fixture.pool.ProcessModel.UserName='wrong\synthetic-account' }
            PoolGroups { $fixture.pool.ProcessModel.manualGroupMembership=$null }
            TLS { $fixture.site.Bindings[1].SslFlags=2 }
            ACL { $fixture.acl=$false }
            Environment { $fixture.environment=$false }
            Path { $fixture.layout.application=Join-Path $fixture.layout.root 'WrongApplication' }
        }
        $result=Test-ClcDeploymentHost @identity
        $result.ready | Should -BeFalse
        $result.findings.code | Should -Contain $Code
        ($result | ConvertTo-Json -Depth 5) | Should -Not -Match 'private fixture sentinel|wrong'
    }

    It 'blocks initialization when hosting components are unavailable' {
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new('Install the x64 Hosting Bundle.'),'Clc.HostingUnavailable','InvalidData',$null) }
        (Initialize-ClcDeploymentHost -Operation Preview @initialize).findings.code | Should -Contain 'Clc.HostingUnavailable'
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize } | Should -Throw -ErrorId 'Clc.HostingUnavailable*'
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'still enforces the Application inheritance guard and Config descendant write isolation' {
        Initialize-TestTarget $fixture
        [IO.File]::WriteAllText((Join-Path $fixture.layout.root 'Config\extra.json'),'{}')
        Mock Assert-ClcAccess -ModuleName Clc.Deployment -ParameterFilter {
            $Path -like '*\Config\extra.json' -and $DeniedWriters -contains 'S-1-5-21-1-2-3-42'
        } { throw 'synthetic writable configuration' }
        (Test-ClcDeploymentHost @identity).findings.code | Should -Contain 'Clc.RuntimeAccess'
        Should -Invoke Assert-ClcApplicationAcl -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter {
            $Path -eq $global:ClcTestLifecycle.layout.application -and $RuntimeSid -eq 'S-1-5-21-1-2-3-42'
        }
    }

    It 'checks key ACLs with the pool SID and the configured IIS_IUSRS membership' {
        Initialize-TestTarget $fixture
        (Test-ClcDeploymentHost @identity).ready | Should -BeTrue
        Should -Invoke Assert-ClcKeyAccess -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter {
            $Kind -eq 'File' -and ($WorkerGroups -join ',') -eq 'S-1-5-82-1-2-3-4-5,S-1-5-32-568,S-1-5-3'
        }
        $context=& (Get-Module Clc.Deployment) { param($inputs) Open-ClcHostContext @inputs } $identity
        $fixture.pool.ProcessModel.manualGroupMembership=$true
        { Invoke-TestPrivate Assert-ClcEffectContext @($context) } | Should -Throw -ErrorId 'Clc.IisSettings*'
        $fixture.pool.ProcessModel.LogonType=1 # IIS schema value for LogonService
        (Test-ClcDeploymentHost @identity).ready | Should -BeTrue
        Should -Invoke Assert-ClcKeyAccess -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter {
            $Kind -eq 'File' -and ($WorkerGroups -join ',') -eq 'S-1-5-82-1-2-3-4-5,S-1-5-6'
        }
    }
}

Describe 'Deployment admission by release tag and runtime' {
    BeforeEach {
        $fixture=New-LifecycleFixture -TargetId $Target
        Set-LifecycleMocks
        Initialize-TestTarget $fixture
        $fixture.identity.RuntimeEnvironment=$Runtime
        $deploy=New-LifecycleRelease $fixture 1 -Tag $Tag
    }
    AfterEach { Remove-TestWorkspace $fixture.parent }

    It 'deploys <Tag> to <Target> with the <Runtime> runtime' -ForEach @(
        @{Tag='v1.0.0-dev.1';Target='probe-dev';Runtime='Production'},
        @{Tag='v1.0.0-dev.1';Target='probe-dev';Runtime='Staging'},
        @{Tag='v1.0.0';Target='probe-production';Runtime='Production'}
    ) {
        (Invoke-ClcIisDeployment @deploy).status | Should -BeExactly 'Deployed'
        (Get-LifecycleState $fixture).current.environment | Should -BeExactly $Runtime
    }
    It 'rejects <Tag> with the <Runtime> runtime before locking or touching IIS' -ForEach @(
        @{Tag='v1.0.0';Target='probe-production';Runtime='Staging';ErrorId='Clc.ReleaseMismatch*'},
        @{Tag='v1.0.0-beta.1';Target='probe-dev';Runtime='Production';ErrorId='Clc.ReleaseMismatch*'},
        @{Tag='v1.0.0-beta.1';Target='probe-dev';Runtime='Staging';ErrorId='Clc.ReleaseMismatch*'},
        @{Tag='v1.0.0-rc.1';Target='probe-dev';Runtime='Production';ErrorId='Clc.ReleaseMismatch*'},
        @{Tag='v1.0.0-rc.1';Target='probe-dev';Runtime='Staging';ErrorId='Clc.ReleaseMismatch*'},
        @{Tag='v1.0.0-dev.1';Target='probe-dev';Runtime='Development';ErrorId='ParameterArgumentValidationError*'},
        @{Tag='v1.0.0-dev.1';Target='probe-dev';Runtime='production';ErrorId='ParameterArgumentValidationError*'}
    ) {
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId $ErrorId
        [IO.File]::Exists($fixture.layout.lock) | Should -BeFalse
        $fixture.operations.Count | Should -Be 0
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
    }
}

Describe 'Deployment and recovery with native NTFS and synthetic IIS' {
    BeforeEach {
        $fixture=New-LifecycleFixture
        Set-LifecycleMocks
        Initialize-TestTarget $fixture
        $identity=$fixture.identity
    }
    AfterEach { Remove-TestWorkspace $fixture.parent }

    It 'reports the affected key and blocks deployment before the validator or IIS runs' {
        Mock Assert-ClcKeyAccess -ModuleName Clc.Deployment -ParameterFilter { $Kind -eq 'File' } {
            throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new("Verify runtime read at '$Path'."),'Clc.KeyStoreAccess','InvalidData',$null)
        }
        $finding=(Test-ClcDeploymentHost @identity).findings
        $finding.code | Should -Contain 'Clc.KeyStoreAccess'
        $finding.message | Should -BeLike '*key.xml*'
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.HostNotReady*'
        Should -Invoke Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -Times 0 -Exactly
        $fixture.operations.Count | Should -Be 0
    }

    It 'rejects <Case> before locking, staging or touching IIS' -ForEach @(
        @{Case='hash';ErrorId='Clc.HashMismatch*'},@{Case='target';ErrorId='Clc.ReleaseMismatch*'},
        @{Case='application';ErrorId='Clc.ReleaseMismatch*'},@{Case='release';ErrorId='Clc.ReleaseMismatch*'},
        @{Case='commit';ErrorId='Clc.ReleaseMismatch*'},@{Case='repository';ErrorId='Clc.ReleaseMismatch*'},
        @{Case='structure';ErrorId='Clc.UnsafeArchive*'}
    ) {
        $deploy=New-LifecycleRelease $fixture 1
        switch ($Case) {
            hash { $deploy.ExpectedSha256='e'*64 }
            target { $deploy.TargetId='another-target' }
            application { $deploy.ApplicationId='another-app' }
            release { $deploy.ReleaseTag='v1.0.0-dev.2' }
            commit { $deploy.ExpectedSourceCommit='a'*40 }
            repository { $deploy.ExpectedRepository='another/repository' }
            structure {
                [IO.File]::WriteAllText($deploy.ArchivePath,'invalid zip')
                $deploy.ExpectedSha256=(Get-FileHash -LiteralPath $deploy.ArchivePath).Hash.ToLowerInvariant()
            }
        }
        foreach ($runtime in @('Staging','Production')) {
            $deploy.RuntimeEnvironment=$runtime
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId $ErrorId
        }
        [IO.File]::Exists($fixture.layout.lock) | Should -BeFalse
        $fixture.operations.Count | Should -Be 0
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
    }

    It 'commissions the first release then upgrades with a verified previous backup and untouched persistent files' {
        $first=New-LifecycleRelease $fixture 1
        $initial=Invoke-ClcIisDeployment @first
        $initial.status | Should -Be 'Deployed'
        $initial.siteState | Should -Be 'Started'
        $initial.poolState | Should -Be 'Started'
        $initial.workerCount | Should -Be 1
        $initial.readiness.verified | Should -Be 1
        $initial.readiness.unsuccessful | Should -Be 1
        ($initial | ConvertTo-Json) | Should -Not -Match 'alias.invalid'
        (Get-Content (Join-Path $initial.retainedPath 'deployment-readiness-commissioned.json') -Raw) | Should -Match 'Timeout'
        ($fixture.operations -join ',') | Should -BeExactly 'DisableStartup,StopSite,StopPool,StartPool,StartSite,EnableStartup'
        $initial.siteAutoStart | Should -BeTrue
        $initial.poolAutoStart | Should -BeTrue
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForDeployment'
        $before=Get-TestTreeHashes $fixture.layout.application
        $second=New-LifecycleRelease $fixture 2
        $fixture.site.Bindings[1].Host='moved-alias.invalid'
        $fixture.aliasHealthy=$true
        $upgraded=Invoke-ClcIisDeployment @second
        $upgraded.readiness.verified | Should -Be 2
        (Get-TestTreeHashes (Join-Path $upgraded.retainedPath 'backup')) | Should -BeExactly $before
        (Get-TestTreeHashes $fixture.layout.application) | Should -Not -BeExactly $before
        (Get-LifecycleState $fixture).current.release.attemptId | Should -BeExactly $upgraded.attemptId
        [IO.File]::ReadAllText($fixture.layout.config) | Should -BeExactly 'private fixture sentinel'
        [IO.File]::ReadAllText((Join-Path $fixture.layout.keys 'key.xml')) | Should -BeExactly 'persistent-key'
        [IO.File]::ReadAllText((Join-Path $fixture.layout.logs 'example.log')) | Should -BeExactly 'persistent-log'
    }

    It 'retains unsuccessful endpoint outcomes and fails when the readiness deadline expires' {
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            @{Accepted=$false;Status='Timeout'}
            @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes('{}')}
        }
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $failed=Get-UnresolvedAttempt $fixture
        $report=Get-Content (Join-Path $failed.root 'deployment-readiness-startup.json') -Raw | ConvertFrom-Json
        $report.counts.verified | Should -Be 0
        $report.counts.failures.IdentityMismatch | Should -Be 1
        $report.counts.failures.Timeout | Should -Be 1
        $report.endpoints.'https://probe.invalid/health/ready' | Should -Be 'IdentityMismatch'
    }

    It 'blocks an invalid secondary before recording deployment intent' {
        $fixture.site.Bindings[1].CertificateHash=$null
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.HostNotReady*'
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        $fixture.operations.Count | Should -Be 0
    }

    It 'retains a pending attempt when an otherwise valid binding drifts during activation' {
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            $global:ClcTestLifecycle.site.Bindings[1].EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,8443)
            foreach ($body in $global:ClcTestLifecycle.responses.Values) {
                @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))}
                @{Accepted=$false;Status='Timeout'}
            }
        }
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.IisSettings*'
        (Get-LifecycleState $fixture).pending | Should -Not -BeNullOrEmpty
        $fixture.iis.siteAutoStart | Should -BeFalse
    }

    It 'holds the real exclusive lock and refuses a competing deployment' {
        $held=Invoke-TestPrivate Enter-ClcDeploymentLock @($fixture.layout)
        try {
            $deploy=New-LifecycleRelease $fixture 1
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.DeploymentLocked*'
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            $fixture.operations.Count | Should -Be 0
        } finally { $held.Dispose() }
    }

    It 'rejects lower tags and changed bytes under an already recorded tag before IIS effects' {
        $newer=New-LifecycleRelease $fixture 2
        $null=Invoke-ClcIisDeployment @newer
        $older=New-LifecycleRelease $fixture 1
        $fixture.operations.Clear()
        { Invoke-ClcIisDeployment @older } | Should -Throw -ErrorId 'Clc.SupersededRelease*'
        $other=New-LifecycleRelease $fixture 3 -ReleaseId 'v1-0-0-dev-2'
        $other.ReleaseTag=$newer.ReleaseTag
        { Invoke-ClcIisDeployment @other } | Should -Throw -ErrorId 'Clc.ReleaseMismatch*'
        $fixture.operations.Count | Should -Be 0
    }

    It 'preserves a failed first install, blocks retries and explicitly restores an empty stopped site' {
        $deploy=New-LifecycleRelease $fixture 1
        $fixture.health=$false
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $failed=Get-UnresolvedAttempt $fixture
        (Get-LifecycleState $fixture).current | Should -BeNullOrEmpty
        (Test-ClcDeploymentHost @identity).status | Should -Be 'RecoveryRequired'
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.RecoveryRequired*'
        Test-Path -LiteralPath (Join-Path $failed.root 'stage\Probe.dll') | Should -BeTrue
        $fixture.unusableWebConfig=$true
        $fixture.iis.siteState | Should -Be 'Stopped'
        $fixture.iis.poolState | Should -Be 'Stopped'
        Mock Assert-ClcKeyAccess -ModuleName Clc.Deployment -ParameterFilter { $Kind -eq 'File' -and -not $global:ClcTestLifecycle.health } {
            throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new("Verify runtime read at '$Path'."),'Clc.KeyStoreAccess','InvalidData',$null)
        }
        $fixture.operations.Clear()
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-123' } | Should -Throw -ErrorId 'Clc.HostNotReady*'
        $fixture.operations.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $failed.root 'before-recovery.json') | Should -BeFalse
        $fixture.health=$true
        (Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-123').status | Should -Be 'RestoredEmpty'
        @(Get-ChildItem -LiteralPath $fixture.layout.application -Force).Count | Should -Be 0
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-123' } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForFirstDeployment'
    }

    It 'restores a verified prior release explicitly after failed activation' {
        $legacy=Get-Content $fixture.layout.hostRecord -Raw | ConvertFrom-Json -AsHashtable
        $legacy.schemaVersion=1
        $legacy.readinessUri='https://retired.invalid/health/ready'
        Write-TestJson $fixture.layout.hostRecord $legacy
        $originalHost=(Get-FileHash $fixture.layout.hostRecord).Hash
        $first=New-LifecycleRelease $fixture 1
        $former=Invoke-ClcIisDeployment @first
        $previous=Get-TestTreeHashes $fixture.layout.application
        $second=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $failed=Get-UnresolvedAttempt $fixture
        (Get-TestTreeHashes $fixture.layout.application) | Should -Not -BeExactly $previous
        (Get-LifecycleState $fixture).current.release.attemptId | Should -BeExactly $former.attemptId
        $fixture.health=$true
        $result=Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-456'
        $result.status | Should -Be 'RestoredPrevious'
        (Get-FileHash $fixture.layout.hostRecord).Hash | Should -BeExactly $originalHost
        $result.readiness.verified | Should -Be 1
        $originalJournal=Get-Content -LiteralPath (Join-Path $failed.root 'before-recovery.json') -Raw | ConvertFrom-Json
        $originalJournal.phase | Should -Be 'Checking'
        $originalJournal.errorCode | Should -Be 'Clc.ReadinessFailed'
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
        (Get-TestTreeHashes (Join-Path $failed.root 'backup')) | Should -BeExactly $previous
        [IO.File]::ReadAllText($fixture.layout.config) | Should -BeExactly 'private fixture sentinel'
        [IO.File]::ReadAllText((Join-Path $fixture.layout.keys 'key.xml')) | Should -BeExactly 'persistent-key'
        [IO.File]::ReadAllText((Join-Path $fixture.layout.logs 'example.log')) | Should -BeExactly 'persistent-log'
    }

    It 'refuses ambiguous recovery for <Case> while preserving application bytes and state' -ForEach @(
        @{Case='corrupt backup'},@{Case='missing backup'},@{Case='live drift'},@{Case='unrecognized file'},@{Case='helper intent'},@{Case='interrupted recovery'}
    ) {
        $first=New-LifecycleRelease $fixture 1
        $null=Invoke-ClcIisDeployment @first
        $second=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $failed=Get-UnresolvedAttempt $fixture
        $backup=Join-Path $failed.root 'backup\Probe.dll'
        $journal=Join-Path $failed.root 'attempt.json'
        switch ($Case) {
            'corrupt backup' { [IO.File]::WriteAllText($backup,'backup drift') }
            'missing backup' { [IO.File]::Delete($backup) }
            'live drift' { [IO.File]::WriteAllText((Join-Path $fixture.layout.application 'Probe.dll'),'unknown bytes') }
            'unrecognized file' { [IO.File]::WriteAllText((Join-Path $fixture.layout.application 'unknown.txt'),'unknown bytes') }
            'helper intent' {
                $record=Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json -AsHashtable
                $record.helper=@{status='Intent';processId=$null;creationUtc=$null}
                Write-TestJson $journal $record
            }
            'interrupted recovery' {
                $record=Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json -AsHashtable
                $record.phase='Recovering'
                $record.reason='prior-attempt'
                Write-TestJson $journal $record
            }
        }
        $fixture.operations.Clear()
        $before=Get-TestTreeHashes $fixture.layout.application
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-789' } | Should -Throw -ErrorId 'Clc.*'
        $fixture.operations.Count | Should -Be 0
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $before
        (Get-LifecycleState $fixture).pending.attemptId | Should -BeExactly $failed.id
    }
}


Describe 'Canonical host path layout' {
    It 'uses native ProgramData on a non-C volume' {
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { 'D:\NativeData' }
        Mock Assert-ClcPathSpelling -ModuleName Clc.Deployment {}
        $layout=Invoke-TestPrivate Get-ClcHostLayout @('probe')
        $layout.root | Should -BeExactly 'D:\NativeData\clc-probe'
        $layout.config | Should -BeExactly 'D:\NativeData\clc-probe\Config\application.json'
        $layout.deployment | Should -BeExactly 'D:\NativeData\clc-probe\Deployment'
    }
}
