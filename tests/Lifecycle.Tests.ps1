BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    function New-LifecycleRelease([int] $Version,[switch] $Validate) {
        $workspace=[IO.Directory]::CreateDirectory((Join-Path $TestDrive "$Version-$([guid]::NewGuid())")).FullName
        $package=New-TestPublish $workspace
        [IO.File]::WriteAllText((Join-Path $package.PublishRoot 'Probe.dll'),"release-$Version")
        $metadata=Get-TestMetadata
        $metadata.releaseId="v1-0-0-dev-$Version"
        $metadata.validateConfiguration=[bool]$Validate
        Write-TestJson $package.MetadataPath $metadata
        $archive=New-ClcRelease @package
        return $script:hostInput+@{ArchivePath=$archive.archivePath;ExpectedSha256=$archive.archiveSha256;
            ReleaseTag="v1.0.0-dev.$Version";ExpectedSourceCommit=$metadata.source.commit;ExpectedRepository=$metadata.source.repository}
    }

    function Get-LifecycleState {
        Get-Content -LiteralPath $global:ClcLifecycle.layout.state -Raw | ConvertFrom-Json -AsHashtable
    }
}

Describe 'Deployment lifecycle with real NTFS and a dedicated simulated IIS target' {
    BeforeEach {
        $script:hostInput=@{ApplicationId='probe';TargetId='probe-dev';ExpectedRuntimeAccount='test-worker';RuntimeEnvironment='Production'}
        $global:ClcLifecycle=@{root=(Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))}
        New-TestPrivateDirectory $global:ClcLifecycle.root
        Mock Get-ClcProgramDataRoot -ModuleName Clc.Deployment { $global:ClcLifecycle.root }
        $global:ClcLifecycle.layout=Invoke-TestPrivate Get-ClcHostLayout @('probe')
        $script:layout=$global:ClcLifecycle.layout
        foreach ($name in @('Application','Config','Keys','Logs','Inbox','Deployment')) {
            $null=[IO.Directory]::CreateDirectory((Join-Path $layout.root $name))
        }
        $target=@{schemaVersion=3;recordKind='host';applicationId='probe';targetId='probe-dev';siteName='probe';applicationPoolName='probe';
            applicationRoot=$layout.application;siteId=1}
        Write-TestJson $layout.hostRecord $target
        Write-TestJson $layout.state @{schemaVersion=2;recordKind='state';applicationId='probe';targetId='probe-dev';current=$null;pending=$null}
        [IO.File]::WriteAllText($layout.config,'{"allowed":true}')
        [IO.File]::WriteAllText((Join-Path $layout.keys 'key.xml'),'key evidence')
        [IO.File]::WriteAllText((Join-Path $layout.logs 'app.log'),'application evidence')
        $global:ClcLifecycle.iis=@{siteState='Stopped';poolState='Stopped';workerCount=0;workerIds=@();siteAutoStart=$false;poolAutoStart=$false}
        $global:ClcLifecycle.hostingModel='InProcess'
        $global:ClcLifecycle.operations=[Collections.Generic.List[string]]::new()
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment {}
        Mock Open-ClcIis -ModuleName Clc.Deployment {
            [pscustomobject]@{} | Add-Member ScriptMethod Dispose {} -PassThru | Add-Member ScriptMethod GetWebConfiguration {
                if ($global:ClcLifecycle.hostingModel -ceq 'Unreadable') { throw [IO.InvalidDataException]::new() }
                [pscustomobject]@{} | Add-Member ScriptMethod GetSection {
                    @{hostingModel=$global:ClcLifecycle.hostingModel}
                } -PassThru
            } -PassThru
        }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment {
            @{site=@{Id=1;Bindings=@()};pool=@{ProcessModel=@{IdentityType='SpecificUser';UserName='test-worker';ShutdownTimeLimit=[TimeSpan]::FromSeconds(30)}}}
        }
        Mock Assert-ClcIisOwnership -ModuleName Clc.Deployment {}
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
        Mock Test-ClcIisPoolSettings -ModuleName Clc.Deployment { $true }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'dotnet.exe' }
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment { 'test-sid' }
        Mock Get-ClcIisBindingSnapshot -ModuleName Clc.Deployment { @{findings=@();configured=1;valid=1} }
        Mock Get-ClcIisState -ModuleName Clc.Deployment { $global:ClcLifecycle.iis.Clone() }
        Mock Wait-ClcIisState -ModuleName Clc.Deployment {
            $global:ClcLifecycle.operations.Add("Confirm$State")
            $global:ClcLifecycle.iis.Clone()
        }
        Mock Invoke-ClcIisChange -ModuleName Clc.Deployment {
            $iis=$global:ClcLifecycle.iis
            $global:ClcLifecycle.operations.Add($Operation)
            if ($Operation -ceq $global:ClcLifecycle['failOperation']) {
                Invoke-TestPrivate Stop-ClcError @('Clc.IisOperationFailed',"Fixture $Operation failed.")
            }
            switch ($Operation) {
                DisableStartup { $iis.siteAutoStart=$false; $iis.poolAutoStart=$false }
                EnableStartup { $iis.siteAutoStart=$true; $iis.poolAutoStart=$true }
                RestoreStartup {
                    $iis.siteAutoStart=$HostContext.state.pending.previousIis.siteAutoStart
                    $iis.poolAutoStart=$HostContext.state.pending.previousIis.poolAutoStart
                }
                StopSite { $iis.siteState='Stopped' }
                StopPool { $iis.poolState='Stopped'; $iis.workerCount=0 }
                StartSite { $iis.siteState='Started'; $iis.workerCount=1 }
                StartPool { $iis.poolState='Started' }
            }
        }
        Mock Invoke-ClcApplicationValidation -ModuleName Clc.Deployment {
            if (-not (Get-Content -LiteralPath $Context.layout.config -Raw | ConvertFrom-Json).allowed) {
                Invoke-TestPrivate Stop-ClcError @('Clc.ConfigurationInvalid','Portal.Diagnostics.ShowDetailsInBrowser.MustBeFalse')
            }
        }
        Mock Wait-ClcApplicationReady -ModuleName Clc.Deployment {
            if ($global:ClcLifecycle['reject'] -eq $Manifest.releaseId) { Invoke-TestPrivate Stop-ClcError @('Clc.ReadinessFailed','Exact startup identity failed.') }
        }
    }

    AfterEach { Remove-Variable -Name ClcLifecycle -Scope Global -ErrorAction SilentlyContinue }

    It 'preserves release ordering, restore and repair-forward across a flat host migration' {
        Add-TestAccess $layout.parent 'S-1-5-32-545' Write
        Add-TestAccess $layout.parent 'S-1-5-21-123-456-789-1001' Traverse Deny
        $prior=New-LifecycleRelease 2
        $null=Invoke-ClcIisDeployment @prior
        $receipt=(Get-FileHash $layout.state).Hash
        $flat=& (Get-Module Clc.Deployment) { Get-ClcHostLayout probe -Flat }
        $record=Get-Content $layout.hostRecord -Raw | ConvertFrom-Json -AsHashtable
        $record.applicationRoot=$flat.application
        [IO.Directory]::Move($layout.root,$flat.root)
        Write-TestJson $flat.hostRecord $record
        $backup=Join-Path $TestDrive ([guid]::NewGuid())
        New-TestPrivateDirectory $backup
        Get-ChildItem -LiteralPath $flat.root | Copy-Item -Destination $backup -Recurse
        $global:ClcLifecycle.iis=@{siteState='Stopped';poolState='Stopped';workerCount=0;workerIds=@();siteAutoStart=$false;poolAutoStart=$false}
        $global:ClcLifecycle.directory=@{PhysicalPath=$flat.application}
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment { 'S-1-5-21-123-456-789-1001' }
        Mock Open-ClcIis -ModuleName Clc.Deployment -ParameterFilter { $global:ClcLifecycle.ContainsKey('directory') } {
            [pscustomobject]@{} | Add-Member ScriptMethod Dispose {} -PassThru | Add-Member ScriptMethod CommitChanges {} -PassThru
        }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment -ParameterFilter { $global:ClcLifecycle.ContainsKey('directory') } {
            @{site=@{Id=1;Bindings=@();Applications=@{'/'=@{VirtualDirectories=@{'/'=$global:ClcLifecycle.directory}}}}
                pool=@{ProcessModel=@{IdentityType='SpecificUser';UserName='test-worker'}}}
        }
        $migration=@{ApplicationId='probe';TargetId='probe-dev';ExpectedRuntimeAccount='test-worker';BackupRoot=$backup}
        (& "$PSScriptRoot/../tools/Move-ClcDeploymentLayout.ps1" @migration -Operation Apply -MaintenanceConfirmed).status | Should -Be Migrated
        $global:ClcLifecycle.directory.PhysicalPath | Should -BeExactly $layout.application
        $global:ClcLifecycle.Remove('directory')
        (Get-FileHash $layout.state).Hash | Should -BeExactly $receipt
        $parent=(Get-Acl $layout.parent).Sddl
        $root=(Get-Acl $layout.root).Sddl
        $before=Get-TestTreeHashes $layout.root
        (Test-ClcDeploymentHost @hostInput).status | Should -Be ReadyForDeployment
        (Get-TestTreeHashes $layout.root) | Should -BeExactly $before
        $older=New-LifecycleRelease 1
        { Invoke-ClcIisDeployment @older } | Should -Throw -ErrorId 'Clc.SupersededRelease*'
        $upgrade=New-LifecycleRelease 3
        $global:ClcLifecycle.reject='v1-0-0-dev-3'
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        (Restore-ClcIisDeployment @hostInput -AttemptId (Get-LifecycleState).pending.attemptId -Reason rehearsal).status | Should -Be RestoredPrevious
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixed=New-LifecycleRelease 4
        $result=Invoke-ClcIisDeployment @fixed -RepairFromAttempt (Get-LifecycleState).pending.attemptId
        [IO.File]::ReadAllText((Join-Path $result.backupPath 'Probe.dll')) | Should -BeExactly 'release-2'
        (Get-LifecycleState).current.release.tag | Should -BeExactly $fixed.ReleaseTag
        (Get-Acl $layout.parent).Sddl | Should -BeExactly $parent
        (Get-Acl $layout.root).Sddl | Should -BeExactly $root
        $flat.root | Should -Not -Exist
    }

    It 'reports hostname validation on success without pinning it in the receipt' {
        Mock Get-ClcIisBindingSnapshot -ModuleName Clc.Deployment -ParameterFilter { $Hostname -ceq 'app.example.org' } {
            @{findings=@();configured=1;valid=1;https=@{hostname=$Hostname;certificateThumbprint='F'*40}}
        }
        $candidate=New-LifecycleRelease 1
        $result=Invoke-ClcIisDeployment @candidate -Hostname app.example.org
        $result.https.hostname | Should -BeExactly 'app.example.org'
        (Get-Content $layout.state -Raw) | Should -Not -Match 'app.example.org|certificateThumbprint'
    }

    It 'blocks hostname drift before staging, validation, intent or IIS shutdown' {
        Mock Get-ClcIisBindingSnapshot -ModuleName Clc.Deployment -ParameterFilter { $Hostname -ceq 'app.example.org' } {
            @{findings=@(@{code='Clc.HttpsBinding';message='Missing configured hostname.'});configured=1;valid=0;https=$null}
        }
        $candidate=New-LifecycleRelease 1 -Validate
        $before=(Get-FileHash $layout.state).Hash
        (Test-ClcDeploymentHost @hostInput -Hostname APP.example.org).ready | Should -BeFalse
        { Invoke-ClcIisDeployment @candidate -Hostname APP.example.org } | Should -Throw '*Host preflight*Missing configured hostname*'
        (Get-FileHash $layout.state).Hash | Should -Be $before
        Get-ChildItem $layout.deployment -Filter 'attempt-*' | Should -BeNullOrEmpty
        Should -Invoke Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -Times 0 -Exactly
        Should -Invoke Invoke-ClcIisChange -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'installs without validation, backs up the actual edited application on upgrade and preserves persistent data' {
        $old=[IO.Directory]::CreateDirectory((Join-Path $layout.programData 'CLC/probe/Config'))
        [IO.File]::WriteAllText("$old\application.json",'unrelated')
        $prior=Get-TestTreeHashes $old.Parent.FullName
        $security=(Get-Acl $old.FullName).Sddl
        $first=New-LifecycleRelease 1
        (Invoke-ClcIisDeployment @first).status | Should -Be 'Deployed'
        (Test-ClcDeploymentHost @hostInput).status | Should -Be ReadyForDeployment
        Should -Invoke Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -Times 0 -Exactly
        $dll=Join-Path $layout.application 'Probe.dll'
        [IO.File]::WriteAllText($dll,'administrator edit')
        Set-Content -LiteralPath $dll -Stream 'fixture-note' -Value 'harmless metadata'
        $upgrade=New-LifecycleRelease 2
        $result=Invoke-ClcIisDeployment @upgrade
        [IO.File]::ReadAllText((Join-Path $result.backupPath 'Probe.dll')) | Should -BeExactly 'administrator edit'
        [IO.File]::ReadAllText($dll) | Should -BeExactly 'release-2'
        [IO.File]::ReadAllText($layout.config) | Should -BeExactly '{"allowed":true}'
        [IO.File]::ReadAllText((Join-Path $layout.keys 'key.xml')) | Should -BeExactly 'key evidence'
        [IO.File]::ReadAllText((Join-Path $layout.logs 'app.log')) | Should -BeExactly 'application evidence'
        (Get-TestTreeHashes $old.Parent.FullName) | Should -BeExactly $prior
        (Get-Acl $old.FullName).Sddl | Should -BeExactly $security
        $state=Get-LifecycleState
        $state.current.release.archiveSha256 | Should -BeExactly $upgrade.ExpectedSha256
        $state.current.workflow.runId | Should -Be 1
        $state.current.readyUtc | Should -Not -BeNullOrEmpty
        $state.pending | Should -BeNullOrEmpty
    }

    It 'rejects substituted bytes and retries validation without a recovery marker' {
        $candidate=New-LifecycleRelease 1 -Validate
        $wrong=$candidate.Clone()
        $wrong.ExpectedSha256='e'*64
        { Invoke-ClcIisDeployment @wrong } | Should -Throw -ErrorId 'Clc.HashMismatch*'
        [IO.File]::WriteAllText($layout.config,'{"allowed":false}')
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*' -ExpectedMessage '*ShowDetailsInBrowser*'
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
        Should -Invoke Invoke-ClcIisChange -ModuleName Clc.Deployment -Times 0 -Exactly
        [IO.File]::WriteAllText($layout.config,'{"allowed":true}')
        (Invoke-ClcIisDeployment @candidate).status | Should -Be 'Deployed'
    }

    It 'can edit configuration while the toolkit owns the deployment lock' {
        $candidate=New-LifecycleRelease 1 -Validate
        Mock Wait-ClcApplicationReady -ModuleName Clc.Deployment {
            [IO.File]::WriteAllText($Context.layout.config,'{"allowed":true,"changed":true}')
        }
        (Invoke-ClcIisDeployment @candidate).status | Should -Be 'Deployed'
        [IO.File]::ReadAllText($layout.config) | Should -Match 'changed'
    }

    It 'leaves the prior app intact and restores IIS when backup fails' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $upgrade=New-LifecycleRelease 2
        Mock New-ClcBackup -ModuleName Clc.Deployment { Invoke-TestPrivate Stop-ClcError @('Clc.BackupFailed','Backup disk is full.') }
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.BackupFailed*' -ExpectedMessage '*files are intact*prior IIS state was restored*'
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((Join-Path $layout.application 'Probe.dll')) | Should -BeExactly 'release-1'
        $global:ClcLifecycle.iis.poolState | Should -Be 'Started'
    }

    It 'rejects replacement while IIS still reports an active worker' {
        $candidate=New-LifecycleRelease 1
        Mock Get-ClcIisState -ModuleName Clc.Deployment {
            $observed=$global:ClcLifecycle.iis.Clone()
            $observed.workerCount=1
            return $observed
        }
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.IisStateUnknown*'
        (Join-Path $layout.application 'Probe.dll') | Should -Not -Exist
        (Get-LifecycleState).current | Should -BeNullOrEmpty
    }

    It 'retains the original verified backup across failed readiness and explicit repair-forward' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $bad=New-LifecycleRelease 2
        $global:ClcLifecycle.reject='v1-0-0-dev-2'
        { Invoke-ClcIisDeployment @bad } | Should -Throw -ErrorId 'Clc.ReadinessFailed*' -ExpectedMessage '*Cutover needs recovery*'
        (Get-LifecycleState).current.release.tag | Should -BeExactly $first.ReleaseTag
        $pending=(Get-LifecycleState).pending
        $fixed=New-LifecycleRelease 3
        { Invoke-ClcIisDeployment @fixed } | Should -Throw -ErrorId 'Clc.RecoveryRequired*'
        $result=Invoke-ClcIisDeployment @fixed -RepairFromAttempt $pending.attemptId
        [IO.File]::ReadAllText((Join-Path $result.backupPath 'Probe.dll')) | Should -BeExactly 'release-1'
        (Get-LifecycleState).current.release.tag | Should -BeExactly $fixed.ReleaseTag
        { Invoke-ClcIisDeployment @first } | Should -Throw -ErrorId 'Clc.SupersededRelease*'
        (Invoke-ClcIisDeployment @fixed).status | Should -Be 'Deployed'
    }

    It 'restores verified prior bytes and requires exact prior readiness on interrupted replacement' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $bad=New-LifecycleRelease 2
        $dll=Join-Path $layout.application 'Probe.dll'
        Mock Set-ClcApplicationFiles -ModuleName Clc.Deployment {
            [IO.File]::WriteAllText((Join-Path $Application 'Probe.dll'),'interrupted')
            Invoke-TestPrivate Stop-ClcError @('Clc.ReplacementFailed','Fixture interrupted replacement.')
        } -ParameterFilter { $Source -like '*\stage' }
        { Invoke-ClcIisDeployment @bad } | Should -Throw -ErrorId 'Clc.ReplacementFailed*'
        [IO.File]::ReadAllText($dll) | Should -BeExactly 'interrupted'
        $pending=(Get-LifecycleState).pending
        $result=Restore-ClcIisDeployment @hostInput -AttemptId $pending.attemptId -Reason maintenance
        $result.status | Should -Be 'RestoredPrevious'
        [IO.File]::ReadAllText($dll) | Should -BeExactly 'release-1'
        Should -Invoke Wait-ClcApplicationReady -ModuleName Clc.Deployment -Times 2 -Exactly -ParameterFilter { $Manifest.releaseId -eq 'v1-0-0-dev-1' }
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
    }

    It 'serializes even if a second deployment uses another package' {
        $candidate=New-LifecycleRelease 1
        $locked=Invoke-TestPrivate Open-ClcDeploymentLock @($layout)
        try {
            $result=Test-ClcDeploymentHost @hostInput
            $result.ready | Should -BeFalse
            $result.findings.code | Should -BeExactly 'Clc.DeploymentLocked'
            $result.findings.message | Should -BeLike "*'$($layout.lock)'*busy*"
            { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.DeploymentLocked*'
        } finally { $locked.Dispose() }
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
    }

    It 'attempts all shutdown operations after readiness fails with <Fault> state' -ForEach @(
        @{Fault='unreadable'},@{Fault='missing'},@{Fault='invalid'},@{Fault='ambiguous'}
    ) {
        $candidate=New-LifecycleRelease 1
        $global:ClcLifecycle.fault=$Fault
        Mock Wait-ClcApplicationReady -ModuleName Clc.Deployment {
            $statePath=$Context.layout.state
            $state=Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
            $global:ClcLifecycle.attempt=$state.pending.attemptId
            switch ($global:ClcLifecycle.fault) {
                'unreadable' {
                    $global:ClcLifecycle.reader=[IO.File]::Open($statePath,'Open','Read','None')
                    $global:ClcLifecycle.failOperation='DisableStartup'
                }
                'missing' { [IO.File]::Move($statePath,$statePath+'.fixture-original') }
                'invalid' { [IO.File]::WriteAllText($statePath,'incomplete') }
                'ambiguous' {
                    $state.pending.backupSha256=$null
                    [IO.File]::WriteAllText($statePath,($state | ConvertTo-Json -Depth 8))
                }
            }
            Invoke-TestPrivate Stop-ClcError @('Clc.ReadinessFailed','Fixture candidate failed readiness.')
        }
        try {
            $message='*candidate failed readiness*Could not confirm the cutover record*'
            if ($Fault -eq 'unreadable') { $message+='DisableStartup failed*' }
            { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ReadinessFailed*' -ExpectedMessage $message
        } finally {
            if ($global:ClcLifecycle['reader']) { $global:ClcLifecycle.reader.Dispose() }
        }
        ($global:ClcLifecycle.operations[-4..-1] -join ',') | Should -BeExactly 'DisableStartup,StopSite,StopPool,ConfirmStopped'
        $global:ClcLifecycle.iis.workerCount | Should -Be 0
        Join-Path $layout.deployment ('attempt-'+$global:ClcLifecycle.attempt+'\backup') | Should -Exist
        switch ($Fault) {
            'unreadable' { (Get-LifecycleState).pending.attemptId | Should -BeExactly $global:ClcLifecycle.attempt }
            'missing' { $layout.state | Should -Not -Exist }
            'invalid' { [IO.File]::ReadAllText($layout.state) | Should -BeExactly 'incomplete' }
            'ambiguous' { (Get-LifecycleState).pending.backupSha256 | Should -BeNullOrEmpty }
        }
    }

    It 'stops IIS and preserves a final receipt whose durability could not be confirmed' {
        $candidate=New-LifecycleRelease 1
        Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment {
            $state=Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
            if ($null -ne $state.current -and $null -eq $state.pending) {
                $global:ClcLifecycle.startupAtFailure=$global:ClcLifecycle.iis.siteAutoStart -and $global:ClcLifecycle.iis.poolAutoStart
                $global:ClcLifecycle.receiptHash=(Get-FileHash -LiteralPath $Path).Hash
                throw [IO.IOException]::new('Fixture failed to flush the final receipt.')
            }
        }
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.RecordWriteFailed*' -ExpectedMessage '*Could not confirm the cutover record*'
        $global:ClcLifecycle.startupAtFailure | Should -BeTrue
        $global:ClcLifecycle.iis.siteAutoStart | Should -BeFalse
        $global:ClcLifecycle.iis.poolAutoStart | Should -BeFalse
        $global:ClcLifecycle.iis.workerCount | Should -Be 0
        (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $global:ClcLifecycle.receiptHash
    }

    It 'stops IIS after a restore readiness failure even when state cannot be read' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $candidate=New-LifecycleRelease 2
        $global:ClcLifecycle.reject='v1-0-0-dev-2'
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $attempt=(Get-LifecycleState).pending.attemptId
        $recordHash=(Get-FileHash -LiteralPath $layout.state).Hash
        Mock Wait-ClcApplicationReady -ModuleName Clc.Deployment {
            $global:ClcLifecycle.reader=[IO.File]::Open($Context.layout.state,'Open','Read','None')
            Invoke-TestPrivate Stop-ClcError @('Clc.ReadinessFailed','Fixture restore failed readiness.')
        }
        try {
            { Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason test } |
                Should -Throw -ErrorId 'Clc.ReadinessFailed*' -ExpectedMessage '*restore failed readiness*Could not confirm the cutover record*'
        } finally {
            if ($global:ClcLifecycle['reader']) { $global:ClcLifecycle.reader.Dispose() }
        }
        $global:ClcLifecycle.iis.workerCount | Should -Be 0
        $global:ClcLifecycle.iis.siteState | Should -BeExactly 'Stopped'
        (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $recordHash
    }

    It 'leaves an installed release running when preparation or the initial intent fails' -ForEach @(
        @{Failure='validation';Code='Clc.ConfigurationInvalid*'},@{Failure='intent';Code='Clc.RecordWriteFailed*'}
    ) {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $global:ClcLifecycle.operations.Clear()
        $candidate=New-LifecycleRelease 2 -Validate
        if ($Failure -eq 'validation') {
            [IO.File]::WriteAllText($layout.config,'{"allowed":false}')
        } else {
            Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment { throw [IO.IOException]::new('Fixture could not flush intent.') }
        }
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId $Code
        $global:ClcLifecycle.operations.Count | Should -Be 0
        $global:ClcLifecycle.iis.siteAutoStart | Should -BeTrue
        $global:ClcLifecycle.iis.siteState | Should -BeExactly 'Started'
        [IO.File]::ReadAllText((Join-Path $layout.application 'Probe.dll')) | Should -BeExactly 'release-1'
    }

    It 'refuses to use worker shutdown for a running site with <Model> hosting' -ForEach @(
        @{Model='OutOfProcess'},@{Model='Unreadable'}
    ) {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $global:ClcLifecycle.operations.Clear()
        $global:ClcLifecycle.hostingModel=$Model
        $candidate=New-LifecycleRelease 2
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*confirm the application process has exited*'
        $global:ClcLifecycle.operations.Count | Should -Be 0
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
    }

    It 'rejects out-of-process activation after installing on an empty stopped target' {
        $global:ClcLifecycle.hostingModel='OutOfProcess'
        $first=New-LifecycleRelease 1
        { Invoke-ClcIisDeployment @first } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core hosting*'
        $global:ClcLifecycle.operations | Should -Not -Contain 'StartPool'
        (Get-LifecycleState).pending.backupSha256 | Should -Not -BeNullOrEmpty
    }

    It 'restores changed and missing files while leaving an identical file open and untouched' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $candidate=New-LifecycleRelease 2
        $global:ClcLifecycle.reject='v1-0-0-dev-2'
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $attempt=(Get-LifecycleState).pending.attemptId
        $config=Join-Path $layout.application 'web.config'
        $stamp=[DateTime]::new(2001,1,1,0,0,0,[DateTimeKind]::Utc)
        [IO.File]::SetLastWriteTimeUtc($config,$stamp)
        $missing=Join-Path $layout.application 'empty.txt'
        $extra=Join-Path $layout.application 'extra.txt'
        [IO.File]::Delete($missing)
        [IO.File]::WriteAllText($extra,'extra file')
        $reader=[IO.File]::Open($config,'Open','Read','Read')
        try { (Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason test).status | Should -BeExactly 'RestoredPrevious' }
        finally { $reader.Dispose() }
        [IO.File]::GetLastWriteTimeUtc($config) | Should -Be $stamp
        [IO.File]::ReadAllText((Join-Path $layout.application 'Probe.dll')) | Should -BeExactly 'release-1'
        $missing | Should -Exist
        $extra | Should -Not -Exist
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
    }

    It 'leaves recovery pending when a changed file cannot be replaced' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $candidate=New-LifecycleRelease 2
        $global:ClcLifecycle.reject='v1-0-0-dev-2'
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $attempt=(Get-LifecycleState).pending.attemptId
        $reader=[IO.File]::Open((Join-Path $layout.application 'Probe.dll'),'Open','Read','Read')
        try {
            { Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason test } |
                Should -Throw -ErrorId 'Clc.ReplacementFailed*' -ExpectedMessage '*Probe.dll*'
        } finally { $reader.Dispose() }
        (Get-LifecycleState).pending.attemptId | Should -BeExactly $attempt
        $global:ClcLifecycle.iis.siteState | Should -BeExactly 'Stopped'
    }

    It 'requires both the restored inventory and the effective in-process hosting model before activation' {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $candidate=New-LifecycleRelease 2
        $global:ClcLifecycle.reject='v1-0-0-dev-2'
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $attempt=(Get-LifecycleState).pending.attemptId
        $global:ClcLifecycle.operations.Clear()
        Mock Set-ClcApplicationFiles -ModuleName Clc.Deployment {} -ParameterFilter { $global:ClcLifecycle['skipCopy'] }
        $global:ClcLifecycle.skipCopy=$true
        { Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason test } | Should -Throw -ErrorId 'Clc.BackupInvalid*'
        $global:ClcLifecycle.skipCopy=$false
        $global:ClcLifecycle.hostingModel='OutOfProcess'
        { Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason test } |
            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core hosting*'
        $global:ClcLifecycle.operations | Should -Not -Contain 'StartPool'
        (Get-LifecycleState).pending.attemptId | Should -BeExactly $attempt
        $global:ClcLifecycle.hostingModel='InProcess'
        (Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason test).status | Should -BeExactly 'RestoredPrevious'
    }

    It 'preserves a key redirected into Application when <Operation> is blocked' -ForEach @(
        @{Operation='deploy'},@{Operation='restore or repair-forward'}
    ) {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $second=New-LifecycleRelease 2
        if ($Operation -cne 'deploy') {
            $global:ClcLifecycle.reject='v1-0-0-dev-2'
            { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            $attempt=(Get-LifecycleState).pending.attemptId
        }
        $directory=[IO.Directory]::CreateDirectory((Join-Path $layout.application 'old-keys')).FullName
        $link=Join-Path $layout.keys 'store'
        [IO.File]::WriteAllText((Join-Path $directory 'key.xml'),'persistent key')
        $null=New-Item -ItemType Junction -Path $link -Target $directory
        try {
            $before=(Get-FileHash -LiteralPath $layout.state).Hash
            $global:ClcLifecycle.operations.Clear()
            $expected="*'$link'*'$($layout.application)'*"
            $result=Test-ClcDeploymentHost @hostInput
            $result.ready | Should -BeFalse
            $result.findings.code | Should -BeExactly 'Clc.UnsafePath'
            $result.findings.message | Should -BeLike $expected
            if ($Operation -ceq 'deploy') {
                { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage $expected
            } else {
                { Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason fixture } |
                    Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage $expected
                { Invoke-ClcIisDeployment @second -RepairFromAttempt $attempt } |
                    Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage $expected
            }
            [IO.File]::ReadAllText((Join-Path $link 'key.xml')) | Should -BeExactly 'persistent key'
            (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $before
            $global:ClcLifecycle.operations.Count | Should -Be 0
        } finally { [IO.Directory]::Delete($link) }
    }

    It 'isolates an unchanged linked web.config during <Operation>' -ForEach @(
        @{Operation='deployment'},@{Operation='restore'}
    ) {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $second=New-LifecycleRelease 2
        if ($Operation -ceq 'restore') {
            $global:ClcLifecycle.reject='v1-0-0-dev-2'
            { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            $attempt=(Get-LifecycleState).pending.attemptId
        }
        $path=Join-Path $layout.application 'web.config'
        $outside=Join-Path $layout.inbox 'other-web.config'
        $original=[IO.File]::ReadAllText($path)
        $null=New-Item -ItemType HardLink -Path $outside -Target $path
        if ($Operation -ceq 'deployment') {
            (Invoke-ClcIisDeployment @second).status | Should -BeExactly 'Deployed'
        } else {
            (Restore-ClcIisDeployment @hostInput -AttemptId $attempt -Reason fixture).status | Should -BeExactly 'RestoredPrevious'
        }
        [IO.File]::ReadAllText($outside) | Should -BeExactly $original
        [IO.File]::AppendAllText($outside,'<!-- external edit -->')
        [IO.File]::ReadAllText($path) | Should -BeExactly $original
    }

    It 'rejects a <Kind> lock entry during Validate' -ForEach @(
        @{Kind='directory';Message='regular file'},
        @{Kind='redirect';Message='redirected path'},
        @{Kind='nonempty';Message='empty lock file'}
    ) {
        switch ($Kind) {
            directory { $null=[IO.Directory]::CreateDirectory($layout.lock) }
            redirect { $null=New-Item -ItemType Junction -Path $layout.lock -Target $layout.keys }
            nonempty { [IO.File]::WriteAllText($layout.lock,'keep this evidence') }
        }
        try {
            $result=Test-ClcDeploymentHost @hostInput
            $result.ready | Should -BeFalse
            $result.findings.code | Should -BeExactly 'Clc.UnsafePath'
            $result.findings.message | Should -BeLike "*$Message*"
            $result.findings.message | Should -BeLike "*'$($layout.lock)'*"
            if ($Kind -ceq 'nonempty') { [IO.File]::ReadAllText($layout.lock) | Should -BeExactly 'keep this evidence' }
        } finally {
            if ($Kind -ceq 'redirect') { [IO.Directory]::Delete($layout.lock) }
        }
    }

    It 'reports actual lock write denial and accepts the corrected permissions' {
        [IO.File]::WriteAllBytes($layout.lock,[byte[]]::new(0))
        $file=[IO.FileInfo]::new($layout.lock)
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($file)
        $original=$acl.GetSecurityDescriptorSddlForm('Access')
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity.User,'WriteData','Deny'))
        } finally { $identity.Dispose() }
        [IO.FileSystemAclExtensions]::SetAccessControl($file,$acl)
        try {
            $result=Test-ClcDeploymentHost @hostInput
            $result.ready | Should -BeFalse
            $result.findings.code | Should -BeExactly 'Clc.InsufficientAccess'
            $result.findings.message | Should -BeLike "*'$($layout.lock)'*for writing*"
        } finally {
            $acl.SetSecurityDescriptorSddlForm($original,'Access')
            [IO.FileSystemAclExtensions]::SetAccessControl($file,$acl)
        }
        (Test-ClcDeploymentHost @hostInput).ready | Should -BeTrue
        $candidate=New-LifecycleRelease 1
        (Invoke-ClcIisDeployment @candidate).status | Should -BeExactly 'Deployed'
    }

    It 'checks Deployment directory <Right> access during Validate' -ForEach @(
        @{Right='CreateFiles';ExistingLock=$false},@{Right='CreateDirectories';ExistingLock=$true}
    ) {
        if ($ExistingLock) { [IO.File]::WriteAllBytes($layout.lock,[byte[]]::new(0)) }
        (Test-ClcDeploymentHost @hostInput).ready | Should -BeTrue
        $directory=[IO.DirectoryInfo]::new($layout.deployment)
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($directory)
        $original=$acl.GetSecurityDescriptorSddlForm('Access')
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity.User,$Right,'Deny'))
        } finally { $identity.Dispose() }
        [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
        try {
            $permissions=[IO.FileSystemAclExtensions]::GetAccessControl($directory).GetSecurityDescriptorSddlForm('Access')
            $entries=([IO.Directory]::GetFileSystemEntries($layout.deployment) | Sort-Object) -join '|'
            $before=Get-TestTreeHashes $layout.deployment
            $result=Test-ClcDeploymentHost @hostInput
            $result.ready | Should -BeFalse
            $result.findings.code | Should -BeExactly 'Clc.InsufficientAccess'
            $result.findings.message | Should -BeLike "*create files and subdirectories*'$($layout.deployment)'*"
            ([IO.Directory]::GetFileSystemEntries($layout.deployment) | Sort-Object) -join '|' | Should -BeExactly $entries
            (Get-TestTreeHashes $layout.deployment) | Should -BeExactly $before
            [IO.FileSystemAclExtensions]::GetAccessControl($directory).GetSecurityDescriptorSddlForm('Access') | Should -BeExactly $permissions
        } finally {
            $acl.SetSecurityDescriptorSddlForm($original,'Access')
            [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
        }
        (Test-ClcDeploymentHost @hostInput).ready | Should -BeTrue
        $candidate=New-LifecycleRelease 1
        (Invoke-ClcIisDeployment @candidate).status | Should -BeExactly 'Deployed'
    }

    It 'checks effective <Model> hosting for a running application during Validate' -ForEach @(
        @{Model='InProcess';Ready=$true},@{Model='OutOfProcess';Ready=$false}
    ) {
        $first=New-LifecycleRelease 1
        $null=Invoke-ClcIisDeployment @first
        $global:ClcLifecycle.operations.Clear()
        $global:ClcLifecycle.hostingModel=$Model
        $result=Test-ClcDeploymentHost @hostInput
        $result.ready | Should -Be $Ready
        if (-not $Ready) {
            $result.findings.code | Should -BeExactly 'Clc.IisSettings'
            $result.findings.message | Should -BeLike '*in-process ASP.NET Core hosting*confirm the application process has exited*'
        }
        $global:ClcLifecycle.operations.Count | Should -Be 0
    }

    It 'validates an empty stopped target before IIS has usable application configuration' {
        $global:ClcLifecycle.hostingModel='Unreadable'
        $result=Test-ClcDeploymentHost @hostInput
        $result.ready | Should -BeTrue
        $result.status | Should -BeExactly 'ReadyForFirstDeployment'
        $global:ClcLifecycle.operations.Count | Should -Be 0
    }

    It 'checks a read-only lock during Validate without creating or changing it' {
        (Test-ClcDeploymentHost @hostInput).ready | Should -BeTrue
        $layout.lock | Should -Not -Exist
        [IO.File]::WriteAllBytes($layout.lock,[byte[]]::new(0))
        $reader=[IO.File]::Open($layout.lock,'Open','Read','ReadWrite')
        try { (Test-ClcDeploymentHost @hostInput).ready | Should -BeTrue }
        finally { $reader.Dispose() }
        $attributes=[IO.File]::GetAttributes($layout.lock)
        try {
            [IO.File]::SetAttributes($layout.lock,($attributes -bor [IO.FileAttributes]::ReadOnly))
            $result=Test-ClcDeploymentHost @hostInput
            $result.ready | Should -BeFalse
            $result.findings.code | Should -Contain 'Clc.InsufficientAccess'
            $result.findings.message | Should -BeLike ("*Read-only*"+$layout.lock+"*")
            [IO.File]::GetAttributes($layout.lock) -band [IO.FileAttributes]::ReadOnly | Should -Be ([IO.FileAttributes]::ReadOnly)
        } finally { [IO.File]::SetAttributes($layout.lock,$attributes) }
        (Test-ClcDeploymentHost @hostInput).ready | Should -BeTrue
        $candidate=New-LifecycleRelease 1
        (Invoke-ClcIisDeployment @candidate).status | Should -BeExactly 'Deployed'
    }
}
