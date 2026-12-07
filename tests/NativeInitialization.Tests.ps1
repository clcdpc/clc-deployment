BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    function Get-NativeProbeState($Resource) {
        if ($null -eq $Resource) { return 'Absent' }
        try { $state=$Resource.get_State() }
        catch {
            $cause=$_.Exception.GetBaseException()
            return ('{0} 0x{1:X8}' -f $cause.GetType().Name,$cause.HResult)
        }
        if ($null -eq $state) { return 'Null' }
        return [string]$state
    }

    function Assert-NativeProbeAbsent($Layout,$Target) {
        (Invoke-TestPrivate Test-ClcStorageEntry @($Layout.root)) | Should -BeFalse
        $manager=Invoke-TestPrivate Open-ClcIis
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$Target)
            ($null -eq $resources.site) | Should -BeTrue
            ($null -eq $resources.pool) | Should -BeTrue
        } finally { $manager.Dispose() }
    }

    function Assert-NativeProbeDirectory([string] $Path) {
        & (Get-Module Clc.Deployment) { param($Path) Assert-ClcStoragePath $Path -Directory } $Path
        $acl=Get-Acl -LiteralPath $Path
        $sidType=[Security.Principal.SecurityIdentifier]
        $rules=@($acl.GetAccessRules($true,$true,$sidType))
        if ($acl.GetOwner($sidType).Value -cne 'S-1-5-32-544' -or -not $acl.AreAccessRulesProtected -or $rules.Count -ne 2) {
            throw 'The probe directory lacks the expected protected administrator ownership or access rules.'
        }
        foreach ($sid in 'S-1-5-18','S-1-5-32-544') {
            $matching=@($rules | Where-Object { $_.IdentityReference.Value -ceq $sid -and
                $_.AccessControlType -eq 'Allow' -and $_.FileSystemRights -eq 'FullControl' -and
                $_.InheritanceFlags -eq [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit' -and
                $_.PropagationFlags -eq 'None' -and -not $_.IsInherited })
            if ($matching.Count -ne 1) { throw 'The probe directory lacks inheritable Full Control for Administrators or SYSTEM.' }
        }
    }

    function Remove-NativeProbe($Target,[string] $Nonce,[string] $Root) {
        if ($Nonce -cnotmatch '^[a-f0-9]{32}$' -or $Target.ApplicationId -cne "iis-ci-$Nonce" -or
            $Target.TargetId -cne "dev-ci-$Nonce" -or $Target.SiteName -cne "site-ci-$Nonce" -or
            $Target.ApplicationPoolName -cne "pool-ci-$Nonce") { throw 'IIS qualification cleanup could not confirm the generated identifiers.' }
        $layout=Invoke-TestPrivate Get-ClcHostLayout @($Target.ApplicationId)
        if ($layout.root -cne $Root -or $Target.applicationRoot -cne $layout.application) {
            throw 'IIS qualification cleanup could not confirm the canonical namespace.'
        }
        $manager=Invoke-TestPrivate Open-ClcIis
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$Target)
            $site=$resources.site; $pool=$resources.pool
            Write-Information "Native initialization before cleanup. Site getter $(Get-NativeProbeState $site), pool getter $(Get-NativeProbeState $pool)." -InformationAction Continue
            $rootPresent=Invoke-TestPrivate Test-ClcStorageEntry @($Root)
            $hostPresent=Invoke-TestPrivate Test-ClcStorageEntry @($layout.hostRecord)
            $statePresent=Invoke-TestPrivate Test-ClcStorageEntry @($layout.state)
            Write-Information "Probe namespace present $rootPresent, host.json present $hostPresent, state.json present $statePresent." -InformationAction Continue
            if ($null -ne $site -or $null -ne $pool) {
                Invoke-TestPrivate Assert-ClcIisOwnership @($manager,$Target,$resources)
                $bindings=$site.Bindings
                if ($site.Name -cne $Target.siteName -or $pool.Name -cne $Target.applicationPoolName -or
                    $null -eq $bindings -or $bindings.Count -ne 0 -or $site.get_ServerAutoStart() -ne $false -or $pool.get_AutoStart() -ne $false -or
                    [string]$pool.ProcessModel.IdentityType -cne 'ApplicationPoolIdentity' -or -not (Invoke-TestPrivate Test-ClcIisPoolSettings @($pool))) {
                    throw 'IIS qualification cleanup could not confirm ownership of the unbound site and dedicated pool.'
                }
                $workers=$manager.get_WorkerProcesses()
                if ($null -eq $workers -or $workers.Count -gt 4096 -or @($workers | Where-Object { -not $_.AppPoolName -or $_.AppPoolName -ieq $pool.Name }).Count -ne 0) {
                    throw 'IIS qualification cleanup could not verify that the dedicated pool has zero workers.'
                }
            }
            $namespace=$Target.Clone()
            $namespace.applicationRoot=$Root
            Invoke-TestPrivate Assert-ClcIisPhysicalIsolation @($manager,$namespace)

            $directories=[Collections.Generic.List[string]]::new()
            $files=[Collections.Generic.List[string]]::new()
            if ($rootPresent) {
                Assert-NativeProbeDirectory $Root
                foreach ($child in [IO.DirectoryInfo]::new($Root).EnumerateFileSystemInfos()) {
                    if ($child.Name -cnotin @('Application','Config','Deployment','Inbox','Keys','Logs')) {
                        throw 'IIS qualification cleanup found an unexpected namespace entry.'
                    }
                    Assert-NativeProbeDirectory $child.FullName
                    foreach ($file in $child.EnumerateFileSystemInfos()) {
                        # The record writer generates this GUID independently of the probe.
                        if ($child.Name -ceq 'Deployment' -and $file.Name -cmatch '\A\.clc-record-[a-f0-9]{32}\.tmp\z') {
                            Invoke-TestPrivate Stop-ClcError @('Clc.RecordTemporaryPreserved',
                                'IIS qualification cleanup preserved the scaffold because it could not verify ownership of a record-publication temporary file.')
                        }
                        if ($child.Name -cne 'Deployment' -or $file.FullName -cnotin @($layout.hostRecord,$layout.state)) {
                            throw 'IIS qualification cleanup found unexpected scaffold data.'
                        }
                        Invoke-TestPrivate Assert-ClcStoragePath @($file.FullName)
                        $files.Add($file.FullName)
                    }
                    $directories.Add($child.FullName)
                }
                $directories.Add($Root)
            }
            if ($null -ne $site) {
                $null=$manager.Sites.Remove($site)
                $null=$manager.ApplicationPools.Remove($pool)
                $manager.CommitChanges()
            }
            foreach ($file in $files) { [IO.File]::Delete($file) }
            foreach ($directory in $directories) { [IO.Directory]::Delete($directory) }
        } catch {
            $finding=Invoke-TestPrivate Get-ClcSafeFinding @($_)
            if ($finding.code -ceq 'Clc.RecordTemporaryPreserved') { throw }
            throw "IIS qualification cleanup failed. $($finding.code). Inspect the disposable runner's qualification evidence."
        } finally { $manager.Dispose() }
    }
}

Describe 'Native IIS probe cleanup' {
    It 'fails qualification and preserves a leftover record temporary file' {
        $nonce=[guid]::NewGuid().ToString('N')
        $deployment=Join-Path $TestDrive 'Deployment'
        $layout=@{root=$TestDrive;application=(Join-Path $TestDrive 'Application');
            hostRecord=(Join-Path $deployment 'host.json');state=(Join-Path $deployment 'state.json')}
        $target=@{ApplicationId="iis-ci-$nonce";TargetId="dev-ci-$nonce";SiteName="site-ci-$nonce";
            ApplicationPoolName="pool-ci-$nonce";applicationRoot=$layout.application}
        $temporary=Join-Path $deployment ('.clc-record-'+[guid]::NewGuid().ToString('N')+'.tmp')
        $null=[IO.Directory]::CreateDirectory($deployment)
        [IO.File]::WriteAllText($temporary,'partial record')
        [IO.File]::WriteAllText($layout.state,'state record')

        Mock Get-ClcHostLayout -ModuleName Clc.Deployment { $layout }
        Mock Open-ClcIis -ModuleName Clc.Deployment { [pscustomobject]@{} | Add-Member ScriptMethod Dispose {} -PassThru }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment { @{site=$null;pool=$null} }
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
        Mock Assert-NativeProbeDirectory {}

        { Remove-NativeProbe $target $nonce $layout.root } |
            Should -Throw -ExpectedMessage '*preserved the scaffold*record-publication temporary file*' -ErrorId 'Clc.RecordTemporaryPreserved*'
        [IO.File]::ReadAllText($temporary) | Should -BeExactly 'partial record'
        [IO.File]::ReadAllText($layout.state) | Should -BeExactly 'state record'
    }
}

Describe 'Public native IIS initialization' {
    if ($env:CLC_REQUIRE_NATIVE_INITIALIZE -cne '1') {
        Write-Information 'Native IIS Initialize NOT RUN. Mutation is reserved for the designated disposable hosted qualification.' -InformationAction Continue
        return
    }

    It 'initializes, validates both records, repeats and cleans up an unbound native IIS site' {
        if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
            throw 'Native IIS Initialize requires the designated disposable GitHub-hosted runner.'
        }
        Invoke-TestPrivate Assert-ClcPlatform
        $nonce=[guid]::NewGuid().ToString('N')
        $inputs=@{ApplicationId="iis-ci-$nonce";TargetId="dev-ci-$nonce";SiteName="site-ci-$nonce";ApplicationPoolName="pool-ci-$nonce"}
        $layout=Invoke-TestPrivate Get-ClcHostLayout @($inputs.ApplicationId)
        $target=$inputs.Clone()
        $target.applicationRoot=$layout.application
        $paths=@($layout.root,$layout.application,[IO.Path]::GetDirectoryName($layout.config),$layout.deployment,$layout.inbox,$layout.keys,$layout.logs)
        $planned=$paths+@($layout.hostRecord,$layout.state,"IIS site $($inputs.SiteName)","IIS pool $($inputs.ApplicationPoolName)")
        Assert-NativeProbeAbsent $layout $target

        try {
            $configPath=Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
            $before=(Get-FileHash -LiteralPath $configPath).Hash
            $preview=@(Initialize-ClcDeploymentHost -Operation Preview @inputs)
            $preview.Count | Should -Be 1
            $preview[0] | Should -BeOfType ([pscustomobject])
            $codes=($preview[0].findings | ForEach-Object { $_.code }) -join ', '
            $preview[0].status | Should -BeExactly 'Preview' -Because "the unused probe should pass Preview. Findings $codes"
            $preview[0].findings | Should -BeNullOrEmpty
            $preview[0].created | Should -BeNullOrEmpty
            $preview[0].present | Should -BeNullOrEmpty
            $preview[0].planned.Count | Should -Be 11
            @($preview[0].planned | Sort-Object) | Should -Be @($planned | Sort-Object)
            (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $before
            Assert-NativeProbeAbsent $layout $target

            $initialized=@(Initialize-ClcDeploymentHost -Operation Initialize @inputs)
            $initialized.Count | Should -Be 1
            $initialized[0] | Should -BeOfType ([pscustomobject])
            $initialized[0].status | Should -BeExactly 'InitializedNeedsConfiguration'
            $initialized[0].created | Should -Be $preview[0].planned
            $manager=Invoke-TestPrivate Open-ClcIis
            try {
                $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
                Invoke-TestPrivate Assert-ClcIisOwnership @($manager,$target,$resources)
                $siteState=Get-NativeProbeState $resources.site
                $poolState=Get-NativeProbeState $resources.pool
                $siteId=[long]$resources.site.Id
                $siteState | Should -BeIn @('Stopped','Unknown','Null','COMException 0x800710D8')
                $poolState | Should -BeExactly 'Stopped'
                $expectedSiteState=if ($siteState -cin @('Stopped','Unknown')) { $siteState } else { 'Unavailable' }
                $initialized[0].iis.siteState | Should -BeExactly $expectedSiteState
                $initialized[0].iis.poolState | Should -BeExactly $poolState
                $resources.site.Bindings.Count | Should -Be 0
                $resources.site.get_ServerAutoStart() | Should -BeFalse
                $resources.pool.get_AutoStart() | Should -BeFalse
                $workers=$manager.get_WorkerProcesses()
                ($null -ne $workers) | Should -BeTrue
                @($workers | Where-Object AppPoolName -IEQ $inputs.ApplicationPoolName).Count | Should -Be 0
                Write-Information "Native Initialize. Site ID $siteId, site getter $siteState (reported $expectedSiteState), pool getter $poolState, zero bindings, both startup flags disabled and zero dedicated workers." -InformationAction Continue
            } finally { $manager.Dispose() }

            foreach ($path in $paths) { Assert-NativeProbeDirectory $path }
            $hostRecord=Invoke-TestPrivate Read-ClcLocalRecord @($layout.hostRecord,'host')
            $state=Invoke-TestPrivate Read-ClcLocalRecord @($layout.state,'state')
            $hostRecord.schemaVersion | Should -Be 2
            foreach ($key in 'applicationId','targetId','siteName','applicationPoolName','applicationRoot') {
                $hostRecord[$key] | Should -BeExactly $target[$key]
            }
            $hostRecord.siteId | Should -Be $siteId
            $state.schemaVersion | Should -Be 1
            $state.applicationId | Should -BeExactly $inputs.ApplicationId
            $state.targetId | Should -BeExactly $inputs.TargetId
            foreach ($key in 'current','highWater','pending') { ($null -eq $state[$key]) | Should -BeTrue }

            $records=@($layout.hostRecord,$layout.state)
            $recordHashes=(Get-FileHash -LiteralPath $records).Hash
            $iisHash=(Get-FileHash -LiteralPath $configPath).Hash
            foreach ($operation in 'Preview','Initialize') {
                $repeat=@(Initialize-ClcDeploymentHost -Operation $operation @inputs)
                $repeat.Count | Should -Be 1
                $repeat[0].status | Should -BeExactly 'AlreadyInitialized'
                (Get-FileHash -LiteralPath $records).Hash | Should -Be $recordHashes
                (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisHash
            }
            Write-Information 'Native Initialize verified all protected directories and both record contracts, including the actual IIS site ID and empty state. Repeated Preview and Initialize returned AlreadyInitialized with unchanged records and IIS configuration.' -InformationAction Continue
        } finally {
            Remove-NativeProbe $target $nonce $layout.root
            Assert-NativeProbeAbsent $layout $target
            Write-Information 'Native IIS qualification cleanup verified the test site, pool and namespace are absent.' -InformationAction Continue
        }
    }
}
