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
        $global:ClcLifecycle=@{root=[IO.Directory]::CreateDirectory((Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName}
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
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment {}
        Mock Open-ClcIis -ModuleName Clc.Deployment { [pscustomobject]@{} | Add-Member ScriptMethod Dispose {} -PassThru }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment {
            @{site=@{Id=1};pool=@{ProcessModel=@{IdentityType='SpecificUser';UserName='test-worker';ShutdownTimeLimit=[TimeSpan]::FromSeconds(30)}}}
        }
        Mock Assert-ClcIisOwnership -ModuleName Clc.Deployment {}
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
        Mock Test-ClcIisPoolSettings -ModuleName Clc.Deployment { $true }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'dotnet.exe' }
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment { 'test-sid' }
        Mock Get-ClcIisBindingSnapshot -ModuleName Clc.Deployment { @{findings=@();configured=1;valid=1} }
        Mock Get-ClcIisState -ModuleName Clc.Deployment { $global:ClcLifecycle.iis.Clone() }
        Mock Wait-ClcIisState -ModuleName Clc.Deployment { $global:ClcLifecycle.iis.Clone() }
        Mock Invoke-ClcIisChange -ModuleName Clc.Deployment {
            $iis=$global:ClcLifecycle.iis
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

    It 'installs without validation, backs up the actual edited application on upgrade and preserves persistent data' {
        $first=New-LifecycleRelease 1
        (Invoke-ClcIisDeployment @first).status | Should -Be 'Deployed'
        Should -Invoke Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -Times 0 -Exactly
        $dll=Join-Path $layout.application 'Probe.dll'
        [IO.File]::WriteAllText($dll,'administrator edit')
        $upgrade=New-LifecycleRelease 2
        $result=Invoke-ClcIisDeployment @upgrade
        [IO.File]::ReadAllText((Join-Path $result.backupPath 'Probe.dll')) | Should -BeExactly 'administrator edit'
        [IO.File]::ReadAllText($dll) | Should -BeExactly 'release-2'
        [IO.File]::ReadAllText($layout.config) | Should -BeExactly '{"allowed":true}'
        [IO.File]::ReadAllText((Join-Path $layout.keys 'key.xml')) | Should -BeExactly 'key evidence'
        [IO.File]::ReadAllText((Join-Path $layout.logs 'app.log')) | Should -BeExactly 'application evidence'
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
        $locked=Invoke-TestPrivate Enter-ClcDeploymentLock @($layout)
        try { { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.DeploymentLocked*' }
        finally { $locked.Dispose() }
        (Get-LifecycleState).pending | Should -BeNullOrEmpty
    }
}
