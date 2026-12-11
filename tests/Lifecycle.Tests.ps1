
BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    if ($null -eq ('Clc.Test.LifecycleApplications' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Clc.Test {
    public sealed class LifecycleApplications : List<Hashtable> {
        public Hashtable this[string path] => Find(app => (string)app["Path"] == path);
    }
    public sealed class LifecycleBindings : List<Hashtable> {
        public Hashtable Add(string information, byte[] hash, string store, int flags) {
            var parts=information.Split(':');
            var entry=new Hashtable { ["BindingInformation"]=information, ["CertificateHash"]=hash, ["CertificateStoreName"]=store,
                ["SslFlags"]=flags, ["Protocol"]="https", ["Host"]=parts[2],
                ["EndPoint"]=new System.Net.IPEndPoint(System.Net.IPAddress.Any,int.Parse(parts[1])) };
            base.Add(entry);
            return entry;
        }
    }
    public static class MappedFixture {
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern SafeMemoryMappedFileHandle CreateFileMappingW(SafeFileHandle file, IntPtr security,
            uint protection, uint high, uint low, IntPtr name);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern SafeMemoryMappedViewHandle MapViewOfFile(SafeMemoryMappedFileHandle section,
            uint access, uint high, uint low, UIntPtr size);
        public static SafeMemoryMappedViewHandle Open(string path, string kind) {
            bool writable = kind == "WritableData";
            using var file = File.OpenHandle(path, FileMode.Open, writable ? FileAccess.ReadWrite : FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var section = CreateFileMappingW(file, IntPtr.Zero, kind == "Image" ? 0x1000002u : writable ? 4u : 2u, 0, 0, IntPtr.Zero);
            if (section.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            var view = MapViewOfFile(section, writable ? 2u : 4u, 0, 0, UIntPtr.Zero);
            if (view.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            return view;
        }
    }
    public static class LifecycleDirectory {
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, FileShare share, IntPtr security,
            uint disposition, uint flags, IntPtr template);
        public static SafeFileHandle OpenForListing(string path, FileShare share) {
            var handle=CreateFileW(path,1,share,IntPtr.Zero,3,0x02000000,IntPtr.Zero);
            if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            return handle;
        }
    }
}
'@
    }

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
        $pool=[pscustomobject]@{Name=$init.ApplicationPoolName;AutoStart=$false;State='Stopped';ManagedRuntimeVersion='';
            ManagedPipelineMode='Integrated';Enable32BitAppOnWin64=$false;
            ProcessModel=@{IdentityType='ApplicationPoolIdentity';UserName='';MaxProcesses=1;LoadUserProfile=$true;manualGroupMembership=$false;
                LogonType='LogonBatch';ShutdownTimeLimit=[TimeSpan]::FromSeconds(30)};
            Recycling=@{DisallowOverlappingRotation=$true}}
        $directory=@{Path='/';PhysicalPath=$layout.application}
        $app=@{Path='/';ApplicationPoolName=$pool.Name;VirtualDirectories=@{'/'=$directory}}
        $applications=[Clc.Test.LifecycleApplications]::new()
        $applications.Add($app)
        $site=[pscustomobject]@{Name=$init.SiteName;Id=42;Applications=$applications;State='Stopped';ServerAutoStart=$false;Bindings=@()}
        $site | Add-Member ScriptMethod get_State { $this.State }
        $pool | Add-Member ScriptMethod get_State { $this.State }
        $ancm=@{hostingModel='inprocess';OverrideModeEffective='Allow';lockAttributes='';Schema=@{AttributeSchemas=@(
            foreach ($name in 'processPath','arguments','hostingModel','stdoutLogEnabled','startupTimeLimit','shutdownTimeLimit') { @{Name=$name} }
        )}}
        $ancm | Add-Member ScriptMethod GetMetadata { param($Name) $this[$Name] }
        $defaults=[pscustomobject]@{} | Add-Member ScriptMethod GetCollection { @() } -PassThru
        $manager=[pscustomobject]@{Sites=@($site);WorkerProcesses=@();locations=@();ApplicationPoolDefaults=$defaults}
        $manager | Add-Member ScriptMethod GetApplicationHostConfiguration { $this }
        $manager | Add-Member ScriptMethod GetLocationPaths { $this.locations }
        $manager | Add-Member ScriptMethod GetSection { $global:ClcTestLifecycle.ancm }
        $manager | Add-Member ScriptMethod Dispose { $global:ClcTestLifecycle.staged=$false }
        $global:ClcTestLifecycle=@{parent=$parent;layout=$layout;init=$init;identity=$identity;manager=$manager;site=$site;pool=$pool;ancm=$ancm;
            runtimeSid='S-1-5-21-1-2-3-42';callerSid=(Invoke-TestPrivate Get-ClcCallerSid);
            responses=@{};aliasHealthy=$false;staged=$false;created=$false;conflict=$false;stoppedScaffold=$true;environment=$false;unusableWebConfig=$false;health=$true;operations=[Collections.Generic.List[string]]::new()}
        $manager | Add-Member ScriptMethod CommitChanges { $global:ClcTestLifecycle.created=$true }
        return $global:ClcTestLifecycle
    }

    function Set-LifecycleMocks {
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        if (-not (Invoke-TestPrivate Test-ClcAdministratorToken)) {
            # Native volume flush requires an administrator token. Keep offline fixtures usable without one.
            Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment {}
        }
        Mock Get-ClcHostLayout -ModuleName Clc.Deployment { $global:ClcTestLifecycle.layout }
        Mock Assert-ClcInitializationAccess -ModuleName Clc.Deployment -ParameterFilter { -not $global:ClcTestLifecycle['iisConfigDirectory'] } {}
        Mock Open-ClcIis -ModuleName Clc.Deployment { $global:ClcTestLifecycle.manager }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'mock-dotnet' }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            if ($fixture.staged -or $fixture.created) { return @{site=$fixture.site;pool=$fixture.pool} }
            if ($fixture.conflict) { return @{site=$fixture.site;pool=$null} }
            return @{site=$null;pool=$null}
        }
        Mock Add-ClcIisResources -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            $fixture.site.Name=$Target.siteName
            $fixture.pool.Name=$Target.applicationPoolName
            $fixture.site.Applications['/'].ApplicationPoolName=$Target.applicationPoolName
            $fixture.staged=$true
            return @{site=$fixture.site;pool=$fixture.pool}
        }
        Mock Set-ClcIisCommissioning -ModuleName Clc.Deployment {}
        Mock Assert-ClcIisCommissioning -ModuleName Clc.Deployment {
            & (Get-Module Clc.Deployment) {
                param($Observed,$Expected)
                if ([string]$Observed.pool.ProcessModel.IdentityType -cne $Expected.initialIdentity -or -not (Test-ClcIisPoolSettings $Observed.pool)) {
                    Stop-ClcError Clc.IisSettings 'Could not verify the new pool settings, site authentication or ASP.NET Core Module policy.'
                }
            } $Resources $Plan
        }
        Mock Assert-ClcIisStorage -ModuleName Clc.Deployment -ParameterFilter { -not $global:ClcTestLifecycle['iisConfigDirectory'] } {}
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment {
            if ($Account -ieq 'example\probe-service') { return $global:ClcTestLifecycle.runtimeSid }
            if ($Account -ilike 'IIS APPPOOL\*') { throw 'Unexpected virtual pool SID lookup.' }
            return 'S-1-5-21-1-2-3-43'
        }
        Mock Test-ClcBindingCertificate -ModuleName Clc.Deployment { $true }
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback }
        Mock Get-ClcIisAncmConfiguration -ModuleName Clc.Deployment -ParameterFilter { -not $global:ClcTestLifecycle['inspectIisEnvironment'] } {
            $fixture=$global:ClcTestLifecycle
            $webConfig=Join-Path $fixture.layout.application 'web.config'
            if ($fixture.unusableWebConfig -and -not $SkipApplicationConfiguration -and [IO.File]::Exists($webConfig)) { Stop-ClcError Clc.IisSettings }
            return $fixture.ancm
        }
        Mock Get-ClcIisEnvironmentMismatch -ModuleName Clc.Deployment -ParameterFilter { -not $global:ClcTestLifecycle['inspectIisEnvironment'] } {
            if (-not $global:ClcTestLifecycle.environment) { 'Synthetic IIS environment mismatch.' }
        }
        Mock Get-ClcEffectiveAccess -ModuleName Clc.Deployment -ParameterFilter { $Sid -cne $global:ClcTestLifecycle.callerSid } {
            throw 'The synthetic runtime SID cannot initialize an authorization context.'
        }
        Mock New-ClcHostDirectory -ModuleName Clc.Deployment {
            if ([IO.Directory]::Exists($Path)) { throw 'Fixture already exists' }
            $null=[IO.Directory]::CreateDirectory($Path)
        }
        Mock Invoke-ClcIisChange -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            $fixture.operations.Add($Operation)
            switch ($Operation) {
                DisableStartup { $fixture.site.ServerAutoStart=$false; $fixture.pool.AutoStart=$false }
                EnableStartup { $fixture.site.ServerAutoStart=$true; $fixture.pool.AutoStart=$true }
                StopSite { $fixture.site.State='Stopped' }
                StopPool { $fixture.pool.State='Stopped'; $fixture.manager.WorkerProcesses=@() }
                StartPool { $fixture.pool.State='Started' }
                StartSite { $fixture.site.State='Started'; $fixture.manager.WorkerProcesses=@(@{AppPoolName=$fixture.pool.Name}) }
            }
        }
        Mock Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -ParameterFilter {
            $Attempt.phase -cne 'PreparingRecovery' -or -not $global:ClcTestLifecycle['trackRecoveryValidator']
        } {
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
            foreach ($uri in $Endpoints.Keys) {
                if ($Endpoints[$uri].Count -ne 1 -or -not $Endpoints[$uri][0].Equals([ipaddress]::Loopback)) { throw 'Expected a local binding address.' }
                if ($uri -notlike 'https://probe.invalid/*' -and -not $fixture.aliasHealthy) { @{Accepted=$false;Status='Timeout'} }
                else { @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))} }
            }

        }
    }

    function Set-TestBindings($Fixture) {
        $Fixture.site.Bindings=@(foreach ($hostname in @('probe.invalid','alias.invalid')) {
            @{Protocol='https';Host=$hostname;BindingInformation="*:443:$hostname";EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,443);
                SslFlags=1;CertificateHash=[byte[]](1,2,3);CertificateStoreName='My'}
        })
    }

    function Set-LifecycleEnvironmentMocks($Fixture) {
        $Fixture.inspectIisEnvironment=$true
        $Fixture.machineEnvironment=@{}
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment { $global:ClcTestLifecycle.machineEnvironment[$Name] }
        $Fixture.pool | Add-Member ScriptMethod GetCollection { @() }
        $Fixture.ancm | Add-Member ScriptMethod GetCollection { @() }
        $Fixture.manager | Add-Member ScriptMethod GetWebConfiguration {
            $f=$global:ClcTestLifecycle
            $webConfig=[xml][IO.File]::ReadAllText((Join-Path $f.layout.application 'web.config'))
            $node=$webConfig.SelectSingleNode('/configuration/location/system.webServer/aspNetCore')
            $section=$f.ancm
            if ($null -ne $node) {
                if ($node.GetAttribute('processPath') -ceq 'unusable') { throw 'IIS cannot load the failed release configuration.' }
                $section=$f.ancm.Clone()
                foreach ($name in 'hostingModel','processPath','arguments') {
                    if ($node.HasAttribute($name)) { $section[$name]=$node.GetAttribute($name) }
                }
                $section.variables=@(foreach ($entry in $node.SelectNodes('environmentVariables/environmentVariable')) {
                    @{name=$entry.GetAttribute('name');value=$entry.GetAttribute('value')}
                })
                $section | Add-Member ScriptMethod GetCollection { $this.variables } -Force
            }
            [pscustomobject]@{section=$section} | Add-Member ScriptMethod GetSection { $this.section } -PassThru
        }
    }

    function Get-LifecycleStagingWebConfig {
        $selector='<environmentVariables><environmentVariable name="ASPNETCORE_ENVIRONMENT" value="Staging" /></environmentVariables>'
        (Get-TestWebConfig).Replace('hostingModel="inprocess" />',('hostingModel="inprocess">'+$selector+'</aspNetCore>'))
    }

    function Get-LifecycleStagingArgumentWebConfig {
        (Get-TestWebConfig).Replace('arguments=".\Probe.dll"','arguments=".\Probe.dll --environment Staging"')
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
        param($Fixture,[int] $Sequence,[string] $ApplicationId='probe',[string] $ReleaseId,[string] $Tag,[string[]] $ExtraPath,[string] $WebConfig,[switch] $NativeImage)
        if (-not $Tag) { $Tag='v1.0.0-dev.'+$Sequence }
        $build=Join-Path $Fixture.parent ('build-'+[guid]::NewGuid().ToString('N'))
        $inputs=New-TestPublish $build
        $metadata=Get-TestMetadata
        $metadata.applicationId=$ApplicationId
        $metadata.targetId=$Fixture.identity.TargetId
        $metadata.releaseId=if ($ReleaseId) {$ReleaseId} else {$Tag.Replace('.','-')}
        Write-TestJson $inputs.MetadataPath $metadata
        [IO.File]::WriteAllText((Join-Path $inputs.PublishRoot 'Probe.dll'),('synthetic release '+$Sequence))
        if ($NativeImage) { [IO.File]::Copy((Join-Path ([Environment]::SystemDirectory) 'version.dll'),(Join-Path $inputs.PublishRoot 'Probe.dll'),$true) }
        if ($WebConfig) { [IO.File]::WriteAllText((Join-Path $inputs.PublishRoot 'web.config'),$WebConfig) }
        foreach ($relative in $ExtraPath) {
            $extra=Join-Path $inputs.PublishRoot $relative
            $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($extra))
            [IO.File]::WriteAllBytes($extra,[Security.Cryptography.RandomNumberGenerator]::GetBytes(4096))
        }
        $package=New-ClcRelease @inputs
        $parameters=$Fixture.identity.Clone()
        $parameters.ArchivePath=$package.archivePath
        $parameters.ExpectedSha256=$package.archiveSha256
        $parameters.ReleaseTag=$Tag
        $parameters.ExpectedSourceCommit=$metadata.source.commit
        $parameters.ExpectedRepository=$metadata.source.repository
        return $parameters
    }

    function Protect-LifecycleAcl([string[]] $Paths) {
        foreach ($path in $Paths) {
            $acl=Get-Acl -LiteralPath $path
            $acl.SetAccessRuleProtection($true,$true)
            Set-Acl -LiteralPath $path -AclObject $acl
        }
    }

    function Set-LifecycleDacl([string] $Path,[string] $Aces) {
        $item=Get-Item -LiteralPath $Path
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($item,'Access')
        $acl.SetSecurityDescriptorSddlForm("D:P$Aces",'Access')
        [IO.FileSystemAclExtensions]::SetAccessControl($item,$acl)
    }

    function Get-LifecycleFileRules([string[]] $Paths) {
        foreach ($path in $Paths) {
            foreach ($rule in (Get-Acl -LiteralPath $path).GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
                "$path/$($rule.IdentityReference)/$($rule.FileSystemRights)/$($rule.AccessControlType)/$($rule.IsInherited)"
            }
        }
    }

    function Test-LifecycleReadOnlyValidation($Fixture) {
        $layout=$Fixture.layout
        $snapshot={
            foreach ($item in @(Get-Item -LiteralPath $layout.root)+@(Get-ChildItem -LiteralPath $layout.root -Recurse -Force | Sort-Object FullName)) {
                $hash=if (-not $item.PSIsContainer) { (Get-FileHash -LiteralPath $item.FullName).Hash }
                "$($item.FullName)|$($item.Attributes)|$((Get-Acl -LiteralPath $item.FullName).Sddl)|$hash"
            }
            ConvertTo-Json -InputObject @($Fixture.site,$Fixture.pool) -Depth 10 -Compress
            $Fixture.manager.WorkerProcesses.Count; $Fixture.operations.Count
        }
        $lockReader=if ([IO.File]::Exists($layout.lock)) { [IO.File]::Open($layout.lock,'Open','Read','Read') }
        $watcher=[IO.FileSystemWatcher]::new($layout.root)
        $watcher.IncludeSubdirectories=$true
        $eventId=[guid]::NewGuid().ToString()
        try {
            $null=Register-ObjectEvent $watcher Created -SourceIdentifier $eventId
            $watcher.EnableRaisingEvents=$true
            $before=@(& $snapshot)
            $identity=$Fixture.identity
            $result=Test-ClcDeploymentHost @identity
            @(& $snapshot) | Should -Be $before
            Get-Event -SourceIdentifier $eventId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            return $result
        } finally {
            Unregister-Event -SourceIdentifier $eventId -ErrorAction SilentlyContinue
            Remove-Event -SourceIdentifier $eventId -ErrorAction SilentlyContinue
            $watcher.Dispose()
            if ($lockReader) { $lockReader.Dispose() }
        }
    }

    function Get-LifecycleState($Fixture) {
        Get-Content -LiteralPath $Fixture.layout.state -Raw | ConvertFrom-Json -AsHashtable
    }
    function Get-UnresolvedAttempt($Fixture) {
        $state=Get-LifecycleState $Fixture
        $attemptId=$state.pending.attemptId
        return @{id=$attemptId;root=(Join-Path $Fixture.layout.deployment ('attempt-'+$attemptId))}
    }

    function New-LifecycleIisConfig($Fixture) {
        $directory=Join-Path $Fixture.parent 'iis-config'
        $null=[IO.Directory]::CreateDirectory($directory)
        $config=Join-Path $directory 'applicationHost.config'
        [IO.File]::WriteAllText($config,'<configuration />')
        $Fixture.iisConfigDirectory=$directory
        Mock Join-Path -ModuleName Clc.Deployment -ParameterFilter { $ChildPath -ceq 'System32\inetsrv\config' } {
            $global:ClcTestLifecycle.iisConfigDirectory
        }
        Invoke-TestPrivate Assert-ClcCallerAccess @($config,2,'write fixture IIS configuration')
        return $config
    }

    function Start-LifecycleIisFixture($Fixture) {
        $Fixture.site.State=$Fixture.pool.State='Started'
        $Fixture.site.ServerAutoStart=$Fixture.pool.AutoStart=$true
        $Fixture.manager.WorkerProcesses=@(@{AppPoolName=$Fixture.pool.Name})
        $Fixture.operations.Clear()
    }
}
AfterAll { Remove-Variable ClcTestLifecycle -Scope Global -ErrorAction SilentlyContinue }

Describe 'Native NTFS mapping behavior' {
    BeforeEach { $workspace=New-TestWorkspace }
    AfterEach { Remove-TestWorkspace $workspace }

    It 'observes native <Operation> with a retained <Mapping> view' -Tag MappedFiles -ForEach @(
        @{Operation='Remove';Mapping='Image'},@{Operation='Replace';Mapping='Image'},
        @{Operation='Remove';Mapping='Data'},@{Operation='Replace';Mapping='Data'},
        @{Operation='Remove';Mapping='WritableData'},@{Operation='Replace';Mapping='WritableData'}
    ) {
        $path=Join-Path $workspace 'mapped.dll'
        [IO.File]::Copy((Join-Path ([Environment]::SystemDirectory) 'version.dll'),$path)
        $hash=(Get-FileHash $path).Hash
        $attributes=[IO.File]::GetAttributes($path)
        $descriptor=Invoke-TestPrivate Get-ClcSecurityDescriptor @($path)
        $temporary=Join-Path $workspace 'replacement.tmp'
        [IO.File]::WriteAllText($temporary,'replacement')
        $replace=$Operation -eq 'Replace'
        $publish={
            if ($replace) { [Clc.Foundation.NativePaths]::PublishFile($temporary,$path,$descriptor,$true) }
            else { [IO.File]::Delete($path) }
        }
        $image=$Mapping -eq 'image'
        $view=[Clc.Test.MappedFixture]::Open($path,$Mapping)
        try {
            if ($Mapping -eq 'WritableData') {
                # Inventory must exclude writers while reading the bytes.
                { [IO.File]::Open($path,'Open','Read','Read').Dispose() } | Should -Throw
            } else {
                $handle=[Clc.Foundation.NativePaths]::OpenForDelete($path,$false,$replace)
                try { $detected=[Clc.Foundation.NativePaths]::DetectsImageSharingConflict($handle,$replace) }
                finally { $handle.Dispose() }
                (Get-FileHash $path).Hash | Should -BeExactly $hash
            }
            [IO.File]::GetAttributes($path) | Should -Be $attributes
            (Invoke-TestPrivate Get-ClcSecurityDescriptor @($path)) | Should -Be $descriptor
            $blocked=try { & $publish; $false } catch {
                $cause=$_.Exception.GetBaseException()
                if ($cause -isnot [UnauthorizedAccessException] -and
                    ($cause -isnot [ComponentModel.Win32Exception] -or $cause.NativeErrorCode -ne 5)) { throw }
                $true
            }
            Write-Host "Native NTFS $Operation with a retained $Mapping view on build $([Environment]::OSVersion.Version.Build): blocked=$blocked"
            if ($image) { $detected | Should -BeTrue }
            if (-not $blocked -and $Mapping -ne 'WritableData') { $detected | Should -BeFalse }
            if ($image -or ([Environment]::OSVersion.Version.Build -eq 20348 -and $Mapping -eq 'Data' -and -not $replace)) {
                $blocked | Should -BeTrue
            }
        } finally { $view.Dispose() }
        if ($blocked) {
            (Get-FileHash $path).Hash | Should -BeExactly $hash
            & $publish
        }
        [IO.File]::Exists($path) | Should -Be $replace
        if ($replace) { [IO.File]::ReadAllText($path) | Should -BeExactly 'replacement' }
    }

    It 'gets the same write access denial with and without an image view on a removable file' -Tag MappedFiles {
        $path=Join-Path $workspace 'restricted.dll'
        [IO.File]::Copy((Join-Path ([Environment]::SystemDirectory) 'version.dll'),$path)
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        Set-LifecycleDacl $path "(D;;0x2;;;$sid)(A;;FA;;;$sid)"
        $view=[Clc.Test.MappedFixture]::Open($path,'Image')
        try {
            foreach ($mapped in $true,$false) {
                if (-not $mapped) { $view.Dispose() }
                $errorCode=try { [Clc.Foundation.NativePaths]::OpenForWriteData($path).Dispose(); 0 }
                    catch { $_.Exception.GetBaseException().NativeErrorCode }
                $errorCode | Should -Be 5
                if ($mapped) { { [IO.File]::Delete($path) } | Should -Throw }
                else { [IO.File]::Delete($path) }
            }
        } finally { $view.Dispose() }
        [IO.File]::Exists($path) | Should -BeFalse
    }
}

Describe 'Host initialization and validation with synthetic IIS observations' {
    BeforeEach { $fixture=New-LifecycleFixture; Set-LifecycleMocks; $initialize=$fixture.init; $identity=$fixture.identity }
    AfterEach { Remove-TestWorkspace $fixture.parent }

    It 'blocks fresh commissioning with read-only IIS configuration and preserves matching initialization' -Tag IisConfigAttributes {
        $config=New-LifecycleIisConfig $fixture
        $attributes=[IO.File]::GetAttributes($config)
        $configHash=(Get-FileHash -LiteralPath $config).Hash
        $message="*Clear the Read-only attribute on '$config'*"
        try {
            [IO.File]::SetAttributes($config,($attributes -bor [IO.FileAttributes]::ReadOnly))
            $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize
            $preview.status | Should -BeExactly 'Blocked'
            $preview.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $preview.findings[0].message | Should -BeLike $message
            { Initialize-ClcDeploymentHost -Operation Initialize @initialize } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $message
            [IO.Directory]::Exists($fixture.layout.root) | Should -BeFalse
            $fixture.created | Should -BeFalse
            Should -Invoke Open-ClcIis -ModuleName Clc.Deployment -Times 0 -Exactly

            [IO.File]::SetAttributes($config,$attributes)
            (Initialize-ClcDeploymentHost -Operation Preview @initialize).status | Should -BeExactly 'Preview'
            (Initialize-ClcDeploymentHost -Operation Initialize @initialize).status | Should -BeExactly 'InitializedNeedsConfiguration'
            $records=@($fixture.layout.hostRecord,$fixture.layout.state)
            $recordHashes=(Get-FileHash -LiteralPath $records).Hash
            [IO.File]::SetAttributes($config,($attributes -bor [IO.FileAttributes]::ReadOnly))
            (Initialize-ClcDeploymentHost -Operation Initialize @initialize).status | Should -BeExactly 'AlreadyInitialized'
            (Get-FileHash -LiteralPath $records).Hash | Should -Be $recordHashes
            (Get-FileHash -LiteralPath $config).Hash | Should -BeExactly $configHash
            [IO.File]::GetAttributes($config).HasFlag([IO.FileAttributes]::ReadOnly) | Should -BeTrue
        } finally { [IO.File]::SetAttributes($config,$attributes) }
    }

    It 'checks IIS write sharing only for fresh commissioning' -Tag IisConfigSharing {
        $config=New-LifecycleIisConfig $fixture
        $hash=(Get-FileHash $config).Hash
        $attributes=[IO.File]::GetAttributes($config)
        $reader=[IO.File]::Open($config,'Open','Read','Read')
        try {
            $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize
            $preview.status | Should -BeExactly 'Blocked'
            $preview.findings[0].message | Should -BeLike "*'$config'*write sharing*"
            { Initialize-ClcDeploymentHost -Operation Initialize @initialize } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*write sharing*'
            [IO.Directory]::Exists($fixture.layout.root) | Should -BeFalse
            Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Exactly -Times 0
        } finally { $reader.Dispose() }

        $reader=[IO.File]::Open($config,'Open','Read','ReadWrite')
        try {
            (Initialize-ClcDeploymentHost -Operation Preview @initialize).status | Should -BeExactly 'Preview'
            (Initialize-ClcDeploymentHost -Operation Initialize @initialize).status | Should -BeExactly 'InitializedNeedsConfiguration'
        } finally { $reader.Dispose() }
        $reader=[IO.File]::Open($config,'Open','Read','Read')
        try { (Initialize-ClcDeploymentHost -Operation Initialize @initialize).status | Should -BeExactly 'AlreadyInitialized' }
        finally { $reader.Dispose() }
        (Get-FileHash $config).Hash | Should -BeExactly $hash
        [IO.File]::GetAttributes($config) | Should -Be $attributes
    }

    It 'previews the exact scaffold and stopped IIS settings without writing anything' {
        $results=@(Initialize-ClcDeploymentHost -Operation Preview @initialize)
        $results.Count | Should -Be 1
        $result=$results[0]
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

    It 'rejects the absent pool referenced at <AppPath> before <Operation> commits' -Tag CommissioningPreflight -ForEach @(
        @{Operation='Preview';AppPath='/'},@{Operation='Initialize';AppPath='/'},
        @{Operation='Preview';AppPath='/child'},@{Operation='Initialize';AppPath='/child'}
    ) {
        if ($AppPath -ceq '/') {
            $initialize.Remove('ApplicationPoolName')
        }
        $poolName=$initialize['ApplicationPoolName'] ?? $initialize.ApplicationId
        $competing=@{Path=$AppPath;ApplicationPoolName=$poolName.ToUpperInvariant()}
        $other=@{Name='Unrelated Site';Applications=@($competing)}
        if ($AppPath -cne '/') { $other.Applications=@(@{Path='/';ApplicationPoolName='Unrelated.Pool'},$competing) }
        $fixture.manager.Sites+=@($other)
        $before=$other | ConvertTo-Json -Depth 5 -Compress

        if ($Operation -ceq 'Preview') {
            $result=Initialize-ClcDeploymentHost -Operation Preview @initialize
            $result.status | Should -BeExactly 'Blocked'
            $result.findings.code | Should -BeExactly 'Clc.IisConflict'
            $result.findings.message | Should -BeLike '*competing IIS applications*'
        } else {
            { Initialize-ClcDeploymentHost -Operation Initialize @initialize } |
                Should -Throw -ErrorId 'Clc.IisConflict*' -ExpectedMessage '*competing IIS applications*'
        }
        Should -Invoke Set-ClcIisCommissioning -ModuleName Clc.Deployment -Times 0 -Exactly
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
        $fixture.created | Should -BeFalse
        [IO.Directory]::Exists($fixture.layout.root) | Should -BeFalse
        ($other | ConvertTo-Json -Depth 5 -Compress) | Should -BeExactly $before
    }

    It 'refuses a retained IIS location <Location> before staging or creating resources' -ForEach @(
        @{Location='Probe Dev';Overrides=@{SiteName='Probe Dev'}},
        @{Location='pRoBe dEv/reports';Overrides=@{SiteName='Probe Dev'}},
        @{Location='PROBE';Overrides=@{}}
    ) {
        $fixture.manager.locations=@($Location)
        $preview=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev @Overrides
        $preview.status | Should -BeExactly 'Blocked'
        $preview.findings.code | Should -BeExactly 'Clc.ExistingResources'
        $preview.findings.message | Should -Match 'inspect the retained settings'
        { Initialize-ClcDeploymentHost -Operation Initialize -ApplicationId probe -TargetId probe-dev @Overrides } |
            Should -Throw -ErrorId 'Clc.ExistingResources*'
        Should -Invoke Add-ClcIisResources -ModuleName Clc.Deployment -Times 0 -Exactly
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
        $fixture.created | Should -BeFalse
        $fixture.manager.locations | Should -BeExactly $Location
        [IO.Directory]::Exists($fixture.layout.root) | Should -BeFalse
    }

    It 'allows unrelated locations for an explicit site name' {
        $fixture.manager.locations=@('probe','Probe Development/reports','Probe Dev-Other','.')
        (Initialize-ClcDeploymentHost -Operation Preview @initialize).status | Should -BeExactly 'Preview'
    }

    It 'preserves the exact external configuration bytes with UTF-8 BOM set to <Bom>' -ForEach @(
        @{Bom=$false},@{Bom=$true}
    ) {
        $source=Join-Path $fixture.parent 'prepared.json'
        $json='/* reviewed */ {"credential":"private-configuration-sentinel", "label":"caf'+[char]0xE9+'",}'
        [IO.File]::WriteAllText($source,$json,[Text.UTF8Encoding]::new($Bom))
        $options=@{ExpectedRuntimeAccount=$identity.ExpectedRuntimeAccount;RuntimeEnvironment='Production';ApplicationConfigurationPath=$source;
            AncmShutdownSeconds=60;LockAncmShutdown=$true;PoolShutdownSeconds=90;PoolIdleSeconds=0}
        $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize @options
        $preview.status | Should -BeExactly 'Preview'
        $preview.runtimeAccount | Should -BeExactly $identity.ExpectedRuntimeAccount
        $preview.runtimeGrants.Logs | Should -BeExactly 'Modify'
        $preview.runtimeRootAccess | Should -BeExactly 'Traverse'
        $preview.iis.runtimeEnvironment | Should -BeExactly 'Production'
        $preview.iis.ancmShutdownSeconds | Should -Be 60
        $preview.iis.poolIdleSeconds | Should -Be 0
        $preview.provisionApplicationConfiguration | Should -BeTrue
        $preview.configurationProvisioned | Should -BeFalse
        $preview.credentialsSupplied | Should -BeFalse
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
        $result=@(Initialize-ClcDeploymentHost -Operation Initialize @initialize @options)
        $result.Count | Should -Be 1
        $result[0].configurationProvisioned | Should -BeTrue
        $result[0].administratorActions -join ' ' | Should -Match 'approved credentials'
        $result[0].administratorActions -join ' ' | Should -Not -Match 'Grant|runtime environment|application.json'
        (Get-FileHash -LiteralPath $fixture.layout.config).Hash | Should -BeExactly (Get-FileHash -LiteralPath $source).Hash
        if ((ConvertTo-Json -InputObject @($preview,$result[0]) -Depth 8).Contains('private-configuration-sentinel')) { throw 'Configuration contents leaked.' }
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter {
            $Path -ceq $global:ClcTestLifecycle.layout.root -and $RuntimeSid -ceq $global:ClcTestLifecycle.runtimeSid -and
                $RuntimeRights -eq 'Traverse' -and -not $InheritRuntimeRights
        }
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 2 -Exactly -ParameterFilter {
            $RuntimeRights -eq 'Modify' -and $InheritRuntimeRights -and $RuntimeSid -ceq $global:ClcTestLifecycle.runtimeSid
        }
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 2 -Exactly -ParameterFilter {
            $RuntimeRights -eq 'ReadAndExecute' -and $InheritRuntimeRights -and $RuntimeSid -ceq $global:ClcTestLifecycle.runtimeSid
        }
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 2 -Exactly -ParameterFilter {
            $Path -cin @($global:ClcTestLifecycle.layout.inbox,$global:ClcTestLifecycle.layout.deployment) -and $RuntimeRights -eq 0
        }
        Should -Invoke Get-ClcEffectiveAccess -ModuleName Clc.Deployment -Times 0 -Exactly -ParameterFilter {
            $Sid -cne $global:ClcTestLifecycle.callerSid
        }
        [IO.File]::WriteAllText($source,'{"changed":true}')
        $before=Get-TestTreeHashes $fixture.layout.root
        (Initialize-ClcDeploymentHost -Operation Initialize @initialize @options).status | Should -BeExactly 'AlreadyInitialized'
        (Get-TestTreeHashes $fixture.layout.root) | Should -BeExactly $before
    }

    It 'rejects malformed UTF-8 in <Case> without publishing configuration or creating a scaffold' -ForEach @(
        @{Case='a value';Before='{"key":"';Invalid=[byte[]](255);After='"}'},
        @{Case='a property name';Before='{"';Invalid=[byte[]](255);After='":"value"}'},
        @{Case='a truncated multibyte sequence';Before='{"key":"';Invalid=[byte[]](0xE2,0x82);After='"}'}
    ) {
        $source=Join-Path $fixture.parent 'prepared.json'
        $utf8=[Text.Encoding]::UTF8
        [IO.File]::WriteAllBytes($source,($utf8.GetBytes($Before)+$Invalid+$utf8.GetBytes($After)))
        $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize -ApplicationConfigurationPath $source
        $preview.status | Should -BeExactly 'Blocked'
        $preview.findings.code | Should -BeExactly 'Clc.ConfigurationInvalid'
        $preview.findings.message | Should -BeLike '*reviewed, readable local NTFS configuration file*'
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize -ApplicationConfigurationPath $source } |
            Should -Throw -ErrorId 'Clc.ConfigurationInvalid*'
        Should -Invoke Add-ClcIisResources -ModuleName Clc.Deployment -Times 0 -Exactly
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
        [IO.Directory]::Exists($fixture.layout.root) | Should -BeFalse
        [IO.File]::Exists($fixture.layout.config) | Should -BeFalse
    }

    It 'blocks an unresolved account before touching the scaffold' {
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment {
            & (Get-Module Clc.Deployment) { Stop-ClcError Clc.RuntimeIdentity 'Verify the requested Windows service account.' }
        }
        $result=Initialize-ClcDeploymentHost -Operation Preview @initialize -ExpectedRuntimeAccount 'missing\worker'
        $result.findings.code | Should -BeExactly 'Clc.RuntimeIdentity'
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize -ExpectedRuntimeAccount 'missing\worker' } |
            Should -Throw -ErrorId 'Clc.RuntimeIdentity*'
        Should -Invoke Add-ClcIisResources -ModuleName Clc.Deployment -Times 0 -Exactly
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'requires a positively stopped site for supplied HTTPS when IIS reports <Reported>' -ForEach @(
        @{ reported='Stopped'; succeeds=$true },@{ reported='Unknown'; succeeds=$false },@{ reported=$null; succeeds=$false }
    ) {
        $fixture.site.State=$reported
        $fixture.site.Bindings=[Clc.Test.LifecycleBindings]::new()
        Mock Assert-ClcTlsRegistrationAvailable -ModuleName Clc.Deployment {}
        $bindings=@(@{hostname='unit.invalid';port=8443;certificateThumbprint='7'*40})
        $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize -HttpsBindings $bindings
        $preview.status | Should -BeExactly 'Preview'
        $preview.iis.bindings[0].bindingInformation | Should -BeExactly '*:8443:unit.invalid'
        $preview.iis.bindings[0].address | Should -BeExactly '*'
        $preview.iis.bindings[0].port | Should -Be 8443
        $preview.iis.bindings[0].sni | Should -BeTrue
        $fixture.site.Bindings.Count | Should -Be 0
        if ($succeeds) {
            $result=Initialize-ClcDeploymentHost -Operation Initialize @initialize -HttpsBindings $bindings
            $result.status | Should -BeExactly 'InitializedNeedsConfiguration'
            $result.iis.siteState | Should -BeExactly 'Stopped'
            $result.administratorActions -join ' ' | Should -Not -Match 'Configure dedicated HTTPS'
        } else {
            { Initialize-ClcDeploymentHost -Operation Initialize @initialize -HttpsBindings $bindings } | Should -Throw -ErrorId 'Clc.IisStateUnknown*'
            [IO.File]::Exists($fixture.layout.hostRecord) | Should -BeFalse
            [IO.File]::Exists($fixture.layout.state) | Should -BeFalse
        }
    }

    It 'rejects untrusted certificates and competing planned names before mutation' -ForEach @(
        @{ failTrust=$true; expected='*trusted server certificate*' },@{ failTrust=$false; expected='*duplicate hostname*' }
    ) {
        if ($failTrust) { Mock Test-ClcBindingCertificate -ModuleName Clc.Deployment { $false } }
        $bindings=@(@{hostname='unit.invalid';certificateThumbprint='7'*40})
        if (-not $failTrust) { $bindings+=@{hostname='UNIT.invalid';certificateThumbprint='8'*40} }
        $preview=Initialize-ClcDeploymentHost -Operation Preview @initialize -HttpsBindings $bindings
        $preview.findings.code | Should -BeExactly 'Clc.HttpsBinding'
        $preview.findings.message | Should -BeLike $expected
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'writes both records and repeats idempotently with an unbound <ObservedSiteState> site' -ForEach @(
        @{SiteState='Stopped';ObservedSiteState='Stopped'},
        @{SiteState='Unknown';ObservedSiteState='Unknown'},
        @{SiteState=$null;ObservedSiteState='Unavailable'}
    ) {
        $sentinel=Join-Path $fixture.parent 'other-site.txt'
        [IO.File]::WriteAllText($sentinel,'preserve')
        $fixture.site.State=$SiteState
        $results=@(Initialize-ClcDeploymentHost -Operation Initialize @initialize)
        $results.Count | Should -Be 1
        $first=$results[0]
        $first.status | Should -Be 'InitializedNeedsConfiguration'
        $first.created.Count | Should -Be 11
        $first.iis.siteState | Should -BeExactly $ObservedSiteState
        $first.iis.poolState | Should -BeExactly 'Stopped'
        (Get-ChildItem -LiteralPath $fixture.layout.root -Directory).Name | Sort-Object | Should -Be @('Application','Config','Deployment','Inbox','Keys','Logs')
        [IO.File]::Exists($fixture.layout.config) | Should -BeFalse
        $record=Invoke-TestPrivate Read-ClcLocalRecord @($fixture.layout.hostRecord,'host')
        $record.schemaVersion | Should -Be 2
        $record.siteId | Should -Be $fixture.site.Id
        $record.applicationId | Should -BeExactly $initialize.ApplicationId
        $record.targetId | Should -BeExactly $initialize.TargetId
        $record.Contains('readinessUri') | Should -BeFalse
        $state=Invoke-TestPrivate Read-ClcLocalRecord @($fixture.layout.state,'state')
        $state.schemaVersion | Should -Be 1
        $state.applicationId | Should -BeExactly $initialize.ApplicationId
        $state.targetId | Should -BeExactly $initialize.TargetId
        foreach ($key in 'current','highWater','pending') { ($null -eq $state[$key]) | Should -BeTrue }
        $before=Get-TestTreeHashes $fixture.layout.root
        $fixture.manager.locations=@('Probe Dev','Probe Dev/reports')
        $initialize.Remove('SiteName')
        $initialize.Remove('ApplicationPoolName')
        $existing=@(Initialize-ClcDeploymentHost -Operation Preview @initialize)
        $existing.Count | Should -Be 1
        $existing[0].status | Should -BeExactly 'AlreadyInitialized'
        $existing[0].site | Should -BeExactly 'Probe Dev'
        (Initialize-ClcDeploymentHost -Operation Preview @initialize -SiteName Other).status | Should -Be 'Blocked'
        $repeated=@(Initialize-ClcDeploymentHost -Operation Initialize @initialize)
        $repeated.Count | Should -Be 1
        $repeated[0].status | Should -BeExactly 'AlreadyInitialized'
        (Get-TestTreeHashes $fixture.layout.root) | Should -BeExactly $before
        [IO.File]::ReadAllText($sentinel) | Should -BeExactly 'preserve'
        Should -Invoke Invoke-ClcIisChange -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'rejects <Case> during post-commit initialization and preserves the partial scaffold' -ForEach @(
        @{Case='a bound unknown site';Code='Clc.IisInitializationFailed';Message='*site binding count*'},
        @{Case='unknown pool';Code='Clc.IisStateUnknown';Message='*pool is stopped*'},
        @{Case='unavailable pool';Code='Clc.IisStateUnknown';Message='*pool is stopped*'},
        @{Case='started site';Code='Clc.IisStateUnknown';Message='*unexpected runtime state*'},
        @{Case='transitional site';Code='Clc.IisStateUnknown';Message='*unexpected runtime state*'},
        @{Case='started pool';Code='Clc.IisStateUnknown';Message='*pool is stopped*'},
        @{Case='transitional pool';Code='Clc.IisStateUnknown';Message='*pool is stopped*'},
        @{Case='site autostart';Code='Clc.IisInitializationFailed';Message='*Automatic startup*'},
        @{Case='pool autostart';Code='Clc.IisInitializationFailed';Message='*Automatic startup*'},
        @{Case='unknown autostart';Code='Clc.IisStateUnknown';Message='*automatic-start settings*'},
        @{Case='unexpected worker';Code='Clc.IisInitializationFailed';Message='*unexpected worker*'},
        @{Case='wrong physical path';Code='Clc.IisConflict';Message='*canonical Application directory*'},
        @{Case='unexpected virtual directory';Code='Clc.IisConflict';Message='*canonical Application directory*'},
        @{Case='wrong identity';Code='Clc.IisSettings';Message='*new pool settings*'},
        @{Case='wrong pool settings';Code='Clc.IisSettings';Message='*new pool settings*'},
        @{Case='unknown pool settings';Code='Clc.IisSettings';Message='*new pool settings*'},
        @{Case='failed configuration observation';Code='Clc.IisInitializationFailed';Message='*verify the committed IIS configuration*'}
    ) {
        $fixture.site.State='Unknown'
        switch ($Case) {
            'a bound unknown site' { Set-TestBindings $fixture }
            'unknown pool' { $fixture.pool.State='Unknown' }
            'unavailable pool' { $fixture.pool.State=$null }
            'started site' { $fixture.site.State='Started' }
            'transitional site' { $fixture.site.State='Starting' }
            'started pool' { $fixture.pool.State='Started' }
            'transitional pool' { $fixture.pool.State='Stopping' }
            'site autostart' { $fixture.site.ServerAutoStart=$true }
            'pool autostart' { $fixture.pool.AutoStart=$true }
            'unknown autostart' { $fixture.pool.AutoStart=$null }
            'unexpected worker' { $fixture.manager.WorkerProcesses=@(@{AppPoolName=$fixture.pool.Name}) }
            { $_ -in 'wrong physical path','unexpected virtual directory' } {
                $fixture.postCommitFault=$Case
                $fixture.manager | Add-Member ScriptMethod CommitChanges {
                    $f=$global:ClcTestLifecycle
                    $f.created=$true
                    $directories=$f.site.Applications['/'].VirtualDirectories
                    if ($f.postCommitFault -ceq 'wrong physical path') { $directories['/'].PhysicalPath=$f.layout.root }
                    else { $directories['/other']=@{} }
                } -Force
            }
            'wrong identity' { $fixture.pool.ProcessModel.IdentityType='SpecificUser' }
            'wrong pool settings' { $fixture.pool.ProcessModel.MaxProcesses=2 }
            'unknown pool settings' { $fixture.pool.Enable32BitAppOnWin64=$null }
            'failed configuration observation' {
                Mock Open-ClcIis -ModuleName Clc.Deployment -ParameterFilter { $global:ClcTestLifecycle.created } { throw 'private IIS configuration sentinel' }
            }
        }
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize } |
            Should -Throw -ErrorId "$Code*" -ExpectedMessage "$Message*Preserve and inspect the partial scaffold*"
        $fixture.created | Should -BeTrue
        [IO.Directory]::Exists($fixture.layout.application) | Should -BeTrue
        [IO.File]::Exists($fixture.layout.hostRecord) | Should -BeFalse
        [IO.File]::Exists($fixture.layout.state) | Should -BeFalse
    }

    It 'reports an initialization record write failure without adopting the incomplete scaffold' {
        Mock Write-ClcLocalRecord -ModuleName Clc.Deployment -ParameterFilter { $Record.recordKind -ceq 'host' } { throw 'private write sentinel' }
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize } |
            Should -Throw -ErrorId 'Clc.IisInitializationFailed*' -ExpectedMessage 'Could not write the required initialization records.*Preserve and inspect the partial scaffold*'
        [IO.File]::Exists($fixture.layout.state) | Should -BeTrue
        [IO.File]::Exists($fixture.layout.hostRecord) | Should -BeFalse
        (Initialize-ClcDeploymentHost -Operation Preview @initialize).findings.code | Should -BeExactly 'Clc.ExistingResources'
    }

    It 'reports a failed <Operation> while creating the scaffold' -ForEach @(
        @{Operation='directory creation';Failure=[IO.IOException]::new('fixture storage failure')},
        @{Operation='ACL assignment';Failure=[UnauthorizedAccessException]::new('fixture ACL failure')}
    ) {
        $fixture.scaffoldError=$Failure
        Mock New-ClcHostDirectory -ModuleName Clc.Deployment -ParameterFilter {
            $Path -ceq $global:ClcTestLifecycle.layout.application
        } { throw $global:ClcTestLifecycle.scaffoldError }
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize -ExpectedRuntimeAccount $identity.ExpectedRuntimeAccount } |
            Should -Throw -ErrorId 'Clc.IisInitializationFailed*' -ExpectedMessage '*protected host directories*Preserve and inspect the partial scaffold*'
        $fixture.created | Should -BeFalse
        [IO.Directory]::Exists($fixture.layout.root) | Should -BeTrue
        [IO.File]::Exists($fixture.layout.state) | Should -BeFalse
        [IO.File]::Exists($fixture.layout.hostRecord) | Should -BeFalse
    }

    It 'refuses a partial scaffold or a competing IIS name' -ForEach @(@{Case='Directory'},@{Case='IIS'}) {
        if ($Case -ceq 'Directory') { $null=[IO.Directory]::CreateDirectory($fixture.layout.root) }
        else { $fixture.conflict=$true }
        $results=@(Initialize-ClcDeploymentHost -Operation Preview @initialize)
        $results.Count | Should -Be 1
        $preview=$results[0]
        $preview.status | Should -Be 'Blocked'
        $preview.findings.code | Should -BeExactly 'Clc.ExistingResources'
        $preview.present.Count | Should -Be 1
        { Initialize-ClcDeploymentHost -Operation Initialize @initialize } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        Should -Invoke New-ClcHostDirectory -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'reports a sanitized hard-link finding for an ordinary deployment record' {
        $null=Initialize-ClcDeploymentHost -Operation Initialize @initialize
        $null=New-Item -ItemType HardLink -Path (Join-Path $fixture.parent 'private-record-alias.json') -Target $fixture.layout.hostRecord
        $result=Initialize-ClcDeploymentHost -Operation Preview @initialize
        $result.status | Should -BeExactly 'Blocked'
        @($result.findings[0].Keys | Sort-Object) | Should -Be @('code','message') -Because 'existing workflow summaries read those two fields'
        $result.findings[0].code | Should -BeExactly 'Clc.UnsafePath'
        $result.findings[0].message | Should -BeExactly 'Deployment record. A managed file must have exactly one hard link.'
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

    It 'allows the observed pool shutdown grace before requiring a stopped IIS state' {
        Initialize-TestTarget $fixture
        $fixture.pool.ProcessModel.ShutdownTimeLimit=[TimeSpan]::FromSeconds(90)
        $context=Invoke-TestPrivate Open-ClcHostContext @($identity.ApplicationId,$identity.TargetId,$identity.ExpectedRuntimeAccount,$identity.RuntimeEnvironment)
        $context.iisStopSeconds | Should -Be 95
    }

    It 'blocks ordinary host validation and deployment with an indeterminate <Kind> state' -ForEach @(
        @{Kind='site';Observation='Unknown'},@{Kind='pool';Observation=$null}
    ) {
        Initialize-TestTarget $fixture
        $fixture[$Kind].State=$Observation
        $result=Test-ClcDeploymentHost @identity
        $result.ready | Should -BeFalse
        $result.findings.code | Should -BeExactly 'Clc.IisStateUnknown'
        $before=(Get-FileHash -LiteralPath $fixture.layout.state).Hash
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.IisStateUnknown*'
        (Get-FileHash -LiteralPath $fixture.layout.state).Hash | Should -BeExactly $before
        @(Get-ChildItem -LiteralPath $fixture.layout.deployment -Directory).Count | Should -Be 0
        Should -Invoke Invoke-ClcIisChange -ModuleName Clc.Deployment -Times 0 -Exactly
    }

    It 'waits for a positively stopped site and then for its pool to drain' {
        Initialize-TestTarget $fixture
        $context=@{target=@{siteName=$initialize.SiteName;applicationPoolName=$initialize.ApplicationPoolName;applicationRoot=$fixture.layout.application};siteId=$fixture.site.Id}
        $fixture.site.State='Unknown'
        $fixture.manager.WorkerProcesses=@(@{AppPoolName=$fixture.pool.Name})
        { Invoke-TestPrivate Assert-ClcQuiescent @($context) } | Should -Throw -ErrorId 'Clc.IisStateUnknown*'
        Mock Start-Sleep -ModuleName Clc.Deployment {
            $probe=$global:ClcTestLifecycle
            if ($probe.site.State -ceq 'Unknown') { $probe.site.State='Stopped' }
            else { $probe.manager.WorkerProcesses=@() }
        }
        $observed=Invoke-TestPrivate Wait-ClcIisState @($context,'Stopped')
        $observed.siteState | Should -BeExactly 'Stopped'
        $observed.workerCount | Should -Be 0
        Should -Invoke Start-Sleep -ModuleName Clc.Deployment -Times 2 -Exactly -ParameterFilter { $Milliseconds -eq 500 }
    }

    It 'waits for a positively started pool even after an exact readiness response' {
        Initialize-TestTarget $fixture
        $context=Invoke-TestPrivate Open-ClcHostContext @($identity.ApplicationId,$identity.TargetId,$identity.ExpectedRuntimeAccount,$identity.RuntimeEnvironment)
        $ready=Get-Content -LiteralPath (Join-Path $script:FixtureRoot 'readiness.json') -Raw | ConvertFrom-Json -AsHashtable
        $manifest=@{applicationId=$ready.applicationId;releaseId=$ready.releaseId;source=@{commit=$ready.sourceCommit}}
        $configuration=@{runtimeEnvironment=$ready.runtimeEnvironment;revision=$ready.configurationRevision}
        $fixture.readinessBytes=[Text.Encoding]::UTF8.GetBytes(($ready | ConvertTo-Json -Compress))
        $fixture.site.State='Started'
        $fixture.pool.State=$null
        $fixture.manager.WorkerProcesses=@(@{AppPoolName=$fixture.pool.Name})
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            foreach ($uri in $Endpoints.Keys) { @{Accepted=$true;Bytes=$global:ClcTestLifecycle.readinessBytes;Status=''} }
        }
        Mock Start-Sleep -ModuleName Clc.Deployment { $global:ClcTestLifecycle.pool.State='Started' }
        $observed=Invoke-TestPrivate Wait-ClcApplicationReady @($context,$manifest,$configuration,(Join-Path $fixture.layout.deployment 'readiness.json'))
        $observed.poolState | Should -BeExactly 'Started'
        Should -Invoke Start-Sleep -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter { $Milliseconds -eq 2000 }
        Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 2 -Exactly
    }

    It 'rejects invalid host settings for <Case>' -ForEach @(
        @{Case='Account';Code='Clc.RuntimeIdentity'},@{Case='ManualGroupMembership';Code='Clc.RuntimeIdentity'},@{Case='LogonType';Code='Clc.RuntimeIdentity'},
        @{Case='TLS';Code='Clc.HttpsBinding'},@{Case='Environment';Code='Clc.IisEnvironment'},@{Case='Path';Code='Clc.TargetMismatch'},
        @{Case='x86';Code='Clc.IisSettings'},@{Case='Classic pipeline';Code='Clc.IisSettings'},
        @{Case='Web garden';Code='Clc.IisSettings'},@{Case='Overlapping recycling';Code='Clc.IisSettings'}
    ) {
        Initialize-TestTarget $fixture
        switch ($Case) {
            Account { $fixture.pool.ProcessModel.UserName='wrong\synthetic-account' }
            ManualGroupMembership { $fixture.pool.ProcessModel.manualGroupMembership=$null }
            LogonType { $fixture.pool.ProcessModel.LogonType='Interactive' }
            TLS { $fixture.site.Bindings[1].SslFlags=2 }
            Environment { $fixture.environment=$false }
            Path { $fixture.layout.application=Join-Path $fixture.layout.root 'WrongApplication' }
            x86 { $fixture.pool.Enable32BitAppOnWin64=$true }
            'Classic pipeline' { $fixture.pool.ManagedPipelineMode='Classic' }
            'Web garden' { $fixture.pool.ProcessModel.MaxProcesses=2 }
            'Overlapping recycling' { $fixture.pool.Recycling.DisallowOverlappingRotation=$false }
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

    It 'checks Config descendants during Validate' {
        Initialize-TestTarget $fixture
        $extra=Join-Path (Split-Path -Parent $fixture.layout.config) 'extra.json'
        $other=Join-Path $fixture.parent 'other.json'
        [IO.File]::WriteAllText($other,'{}')
        $null=New-Item -ItemType HardLink -Path $extra -Target $other
        (Test-ClcDeploymentHost @identity).findings.code | Should -Contain 'Clc.UnsafePath'
        [IO.File]::Delete($extra)
        [IO.File]::WriteAllText($extra,'{}')
        [IO.File]::WriteAllText(($extra+':foreign'),'fixture')
        (Test-ClcDeploymentHost @identity).findings.code | Should -Contain 'Clc.UnsafePath'
    }

    It 'accepts Batch and Service logon settings and detects pool setting drift' {
        Initialize-TestTarget $fixture
        (Test-ClcDeploymentHost @identity).ready | Should -BeTrue
        $context=& (Get-Module Clc.Deployment) { param($inputs) Open-ClcHostContext @inputs } $identity
        $fixture.pool.ProcessModel.manualGroupMembership=$true
        { Invoke-TestPrivate Assert-ClcEffectContext @($context) } | Should -Throw -ErrorId 'Clc.IisSettings*'
        $fixture.pool.ProcessModel.manualGroupMembership=$false
        $fixture.pool.ProcessModel.LogonType=1 # IIS schema value for LogonService
        { Invoke-TestPrivate Assert-ClcEffectContext @($context) } | Should -Throw -ErrorId 'Clc.IisSettings*'
        (Test-ClcDeploymentHost @identity).ready | Should -BeTrue
    }

    It 'preserves administrator-selected CLR and profile settings through validation and deployment' {
        Initialize-TestTarget $fixture
        $fixture.pool.ManagedRuntimeVersion='v4.0'
        $fixture.pool.ProcessModel.LoadUserProfile=$false
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForFirstDeployment'
        (Initialize-ClcDeploymentHost -Operation Initialize @initialize).status | Should -BeExactly 'AlreadyInitialized'
        $deploy=New-LifecycleRelease $fixture 1
        (Invoke-ClcIisDeployment @deploy).status | Should -BeExactly 'Deployed'
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForDeployment'
        $fixture.pool.ManagedRuntimeVersion | Should -BeExactly 'v4.0'
        $fixture.pool.ProcessModel.LoadUserProfile | Should -BeFalse
    }
    It 'keeps built-in pool identities out of deployment admission' {
        Initialize-TestTarget $fixture
        foreach ($type in @('ApplicationPoolIdentity','NetworkService','LocalService','LocalSystem')) {
            $fixture.pool.ProcessModel.IdentityType=$type
            (Test-ClcDeploymentHost @identity).findings.code | Should -Contain 'Clc.RuntimeIdentity'
        }
    }

    It 'preserves administrator-managed runtime ACLs during read-only Validate and matching Initialize' {
        Initialize-TestTarget $fixture
        $layout=$fixture.layout
        $caller=$fixture.callerSid
        $runtime=$fixture.runtimeSid
        Set-LifecycleDacl $layout.root "(A;OICI;FA;;;$caller)"
        Set-LifecycleDacl $layout.application "(A;;0x1200a9;;;$runtime)(A;OICI;FA;;;$caller)"
        Set-LifecycleDacl $layout.config "(D;;0x1;;;$runtime)(A;;FA;;;$caller)"
        Set-LifecycleDacl (Join-Path $layout.keys 'key.xml') "(D;;0x1;;;$runtime)(A;;FA;;;$caller)"
        Set-LifecycleDacl $layout.logs "(A;;0x1301bf;;;$runtime)(A;OICI;FA;;;$caller)"

        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForFirstDeployment'
        $paths=@($layout.root)+@([IO.Directory]::GetFileSystemEntries($layout.root,'*','AllDirectories'))
        $acls=(Get-Acl -LiteralPath $paths).Sddl
        $files=Get-TestTreeHashes $layout.root
        $iis=ConvertTo-Json -InputObject @($fixture.site,$fixture.pool) -Depth 10 -Compress
        (Initialize-ClcDeploymentHost -Operation Initialize @initialize -ExpectedRuntimeAccount $identity.ExpectedRuntimeAccount).status |
            Should -BeExactly 'AlreadyInitialized'
        (Get-Acl -LiteralPath $paths).Sddl | Should -Be $acls
        (Get-TestTreeHashes $layout.root) | Should -BeExactly $files
        (ConvertTo-Json -InputObject @($fixture.site,$fixture.pool) -Depth 10 -Compress) | Should -BeExactly $iis
        Should -Invoke Get-ClcEffectiveAccess -ModuleName Clc.Deployment -Times 0 -Exactly -ParameterFilter {
            $Sid -cne $global:ClcTestLifecycle.callerSid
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
    BeforeAll {
        $childLocation='<location path="assets"><system.webServer><httpProtocol><customHeaders><add name="X-Fixture" value="assets" /></customHeaders></httpProtocol></system.webServer></location>'
    }
    BeforeEach {
        $fixture=New-LifecycleFixture
        Set-LifecycleMocks
        Initialize-TestTarget $fixture
        $identity=$fixture.identity
    }
    AfterEach { Remove-TestWorkspace $fixture.parent }

    It 'validates an empty Staging host and deploys an application selector with <HostEnvironment>' -Tag EnvironmentTiming -ForEach @(
        @{HostEnvironment='no host selector';Selector=$null},@{HostEnvironment='an overrideable machine selector';Selector='Production'}
    ) {
        Set-LifecycleEnvironmentMocks $fixture
        $fixture.machineEnvironment['ASPNETCORE_ENVIRONMENT']=$Selector
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForFirstDeployment'

        $webConfig=Get-LifecycleStagingWebConfig
        $first=New-LifecycleRelease $fixture 1 -WebConfig $webConfig
        $installed=Invoke-ClcIisDeployment @first
        $installed.status | Should -BeExactly 'Deployed'
        $installed.readiness.verified | Should -Be 1
        (Get-LifecycleState $fixture).current.environment | Should -BeExactly 'Staging'
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForDeployment'
        $upgrade=New-LifecycleRelease $fixture 2 -WebConfig $webConfig
        (Invoke-ClcIisDeployment @upgrade).status | Should -BeExactly 'Deployed'
    }

    It 'deploys a first Staging release with <ArgumentScope> startup arguments' -Tag EnvironmentTiming -ForEach @(
        @{ArgumentScope='application'},@{ArgumentScope='inherited locked site'}
    ) {
        Set-LifecycleEnvironmentMocks $fixture
        $webConfig=Get-LifecycleStagingArgumentWebConfig
        if ($ArgumentScope -ceq 'inherited locked site') {
            $fixture.ancm.OverrideModeEffective='Deny'
            $fixture.ancm['processPath']='dotnet'
            $fixture.ancm['arguments']='.\Probe.dll --environment Staging'
            $fixture.machineEnvironment['ASPNETCORE_ENVIRONMENT']='Production'
            $webConfig=(Get-TestWebConfig) -creplace '<aspNetCore [^>]+ />',''
        }
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForFirstDeployment'
        $first=New-LifecycleRelease $fixture 1 -WebConfig $webConfig
        $installed=Invoke-ClcIisDeployment @first
        $installed.status | Should -BeExactly 'Deployed'
        $installed.readiness.verified | Should -Be 1
        (Get-LifecycleState $fixture).current.environment | Should -BeExactly 'Staging'
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForDeployment'
    }

    It 'keeps the running release for a clear staged environment mismatch with <Configuration>' -Tag EnvironmentTiming -ForEach @(
        @{Configuration='installed application startup arguments'},
        @{Configuration='installed site startup arguments'},
        @{Configuration='an omitted unlocked ANCM section'},
        @{Configuration='a location without a path'},
        @{Configuration='a location with an empty path'},
        @{Configuration='an unrelated child URL location'}
    ) {
        Set-LifecycleEnvironmentMocks $fixture
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Production'
        $webConfig=Get-LifecycleStagingArgumentWebConfig
        $candidateWebConfig=Get-TestWebConfig
        switch ($Configuration) {
            'installed site startup arguments' {
                $fixture.ancm['processPath']='dotnet'
                $fixture.ancm['arguments']='.\Probe.dll --environment Staging'
                $webConfig=$candidateWebConfig.Replace(' arguments=".\Probe.dll"','')
            }
            'an omitted unlocked ANCM section' {
                $fixture.ancm['processPath']='dotnet'
                $fixture.ancm['arguments']='.\Probe.dll'
                $candidateWebConfig=$candidateWebConfig -creplace '<aspNetCore [^>]+ />',''
            }
            'a location without a path' {
                $candidateWebConfig=$candidateWebConfig.Replace(' path="."','')
            }
            'a location with an empty path' {
                $candidateWebConfig=$candidateWebConfig.Replace(' path="."',' path=""')
            }
            'an unrelated child URL location' {
                $candidateWebConfig=$candidateWebConfig.Replace('</configuration>',"$childLocation</configuration>")
            }
        }
        $first=New-LifecycleRelease $fixture 1 -WebConfig $webConfig
        $installed=Invoke-ClcIisDeployment @first
        $installed.status | Should -BeExactly 'Deployed'
        $installed.readiness.verified | Should -Be 1
        $prior=Get-TestTreeHashes $fixture.layout.application
        $fixture.operations.Clear()

        $upgrade=New-LifecycleRelease $fixture 2 -WebConfig $candidateWebConfig
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage "*DOTNET_ENVIRONMENT*machine environment*specifies 'Production'*"

        $fixture.operations | Should -BeNullOrEmpty
        $fixture.site.State | Should -BeExactly 'Started'
        $fixture.pool.State | Should -BeExactly 'Started'
        $fixture.manager.WorkerProcesses.Count | Should -Be 1
        $fixture.site.ServerAutoStart | Should -BeTrue
        $fixture.pool.AutoStart | Should -BeTrue
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $prior
        (Get-LifecycleState $fixture).current.release.attemptId | Should -BeExactly $installed.attemptId
        $failed=Get-UnresolvedAttempt $fixture
        $journal=Invoke-TestPrivate Read-ClcLocalRecord @((Join-Path $failed.root 'attempt.json'),'attempt')
        $journal.release.tag | Should -BeExactly $upgrade.ReleaseTag
        $journal.phase | Should -BeExactly 'Preparing'
        $journal.errorCode | Should -BeExactly 'Clc.IisSettings'
    }

    It 'keeps other read-only findings and enforces the hosting model before activation' -Tag EnvironmentTiming {
        Set-LifecycleEnvironmentMocks $fixture
        $webConfig=Get-LifecycleStagingWebConfig
        $first=New-LifecycleRelease $fixture 1 -WebConfig ($webConfig.Replace(' hostingModel="inprocess"',''))
        $installed=Invoke-ClcIisDeployment @first
        $installed.status | Should -BeExactly 'Deployed'

        $config=[IO.File]::ReadAllBytes($fixture.layout.config)
        [IO.File]::Delete($fixture.layout.config)
        $fixture.ancm.hostingModel='outofprocess'
        $validation=Test-LifecycleReadOnlyValidation $fixture
        $validation.ready | Should -BeFalse
        $validation.status | Should -BeExactly 'InvalidConfiguration'
        @($validation.findings.code) | Should -Be @('Clc.ConfigurationMissing','Clc.IisSettings')
        $validation.siteState | Should -BeExactly 'Started'
        $validation.poolState | Should -BeExactly 'Started'
        $validation.workerCount | Should -Be 1
        $validation.configuredBindings | Should -Be 2
        $validation.validBindings | Should -Be 2

        [IO.File]::WriteAllBytes($fixture.layout.config,$config)
        $upgrade=New-LifecycleRelease $fixture 2 -WebConfig ($webConfig.Replace('hostingModel="inprocess"','hostingModel="outofprocess"'))
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.IisSettings*'
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        $fixture.ancm.hostingModel='inprocess'
        $fixture.operations.Clear()
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core Module hosting*'
        $fixture.operations | Should -Not -Contain 'StartPool'
        (Get-LifecycleState $fixture).current.release.attemptId | Should -BeExactly $installed.attemptId
    }

    It 'blocks Validate, deploy and recovery while a reader denies IIS write sharing' -Tag IisConfigSharing {
        $config=New-LifecycleIisConfig $fixture
        $layout=$fixture.layout
        $release=New-LifecycleRelease $fixture 1
        $state=(Get-FileHash $layout.state).Hash
        $reader=[IO.File]::Open($config,'Open','Read','Read')
        try {
            $result=Test-ClcDeploymentHost @identity
            $result.ready | Should -BeFalse
            $result.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $result.findings[0].message | Should -BeLike "*'$config'*write sharing*"
            { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*write sharing*'
            (Get-FileHash $layout.state).Hash | Should -BeExactly $state
            [IO.Directory]::GetDirectories($layout.deployment,'attempt-*') | Should -BeNullOrEmpty
            $fixture.operations.Count | Should -Be 0
        } finally { $reader.Dispose() }
        $reader=[IO.File]::Open($config,'Open','Read','ReadWrite')
        try {
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
            $fixture.health=$false
            { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        } finally { $reader.Dispose() }
        $fixture.health=$true
        $attempt=Get-UnresolvedAttempt $fixture
        $records=@($layout.state,(Join-Path $attempt.root 'attempt.json'))
        $hashes=(Get-FileHash $records).Hash
        $fixture.operations.Clear()
        $reader=[IO.File]::Open($config,'Open','Read','Read')
        try {
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'sharing' } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*write sharing*'
            (Get-FileHash $records).Hash | Should -Be $hashes
            [IO.File]::Exists((Join-Path $attempt.root 'before-recovery.json')) | Should -BeFalse
            $fixture.operations.Count | Should -Be 0
        } finally { $reader.Dispose() }
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'released').status | Should -BeExactly 'RestoredEmpty'
    }

    It 'requires writable IIS configuration for Validate, deployment and recovery' -Tag IisConfigAttributes {
        $config=New-LifecycleIisConfig $fixture
        $null=New-Item -ItemType HardLink -Path (Join-Path $fixture.iisConfigDirectory 'config-link') -Target $config
        Set-Content -LiteralPath $config -Stream 'fixture' -Value 'IIS system stream'
        $attributes=[IO.File]::GetAttributes($config)
        $configHash=(Get-FileHash -LiteralPath $config).Hash
        $message="*Clear the Read-only attribute on '$config'*"
        $layout=$fixture.layout
        $deploy=New-LifecycleRelease $fixture 1
        $stateHash=(Get-FileHash -LiteralPath $layout.state).Hash
        try {
            [IO.File]::SetAttributes($config,($attributes -bor [IO.FileAttributes]::ReadOnly))
            $writeError=try { [IO.File]::Open($config,'Open','Write','None').Dispose() }
                catch { $_.Exception.GetBaseException() }
            $writeError | Should -BeOfType ([UnauthorizedAccessException])
            $validation=Test-ClcDeploymentHost @identity
            $validation.status | Should -BeExactly 'InvalidConfiguration'
            $validation.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $validation.findings[0].message | Should -BeLike $message
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $message
            (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $stateHash
            @(Get-ChildItem -LiteralPath $layout.deployment -Directory -Filter 'attempt-*').Count | Should -Be 0
            $fixture.operations.Count | Should -Be 0

            [IO.File]::SetAttributes($config,$attributes)
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
            $fixture.health=$false
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            $fixture.health=$true
            Start-LifecycleIisFixture $fixture
            $attempt=Get-UnresolvedAttempt $fixture
            $journal=Join-Path $attempt.root 'attempt.json'
            $records=@($layout.state,$journal)
            $hashes=(Get-FileHash -LiteralPath $records).Hash
            $tree=Get-TestTreeHashes $layout.application
            [IO.File]::SetAttributes($config,($attributes -bor [IO.FileAttributes]::ReadOnly))
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'readonly' } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $message
            (Get-FileHash -LiteralPath $records).Hash | Should -Be $hashes
            $fixture.operations.Count | Should -Be 0

            [IO.File]::SetAttributes($config,$attributes)
            $fixture.markConfigAtPreparation=$true
            $fixture.iisConfig=$config
            Mock Assert-ClcReplacementCapacity -ModuleName Clc.Deployment -ParameterFilter {
                $Recovery -and $global:ClcTestLifecycle.markConfigAtPreparation
            } {
                $file=$global:ClcTestLifecycle.iisConfig
                [IO.File]::SetAttributes($file,([IO.File]::GetAttributes($file) -bor [IO.FileAttributes]::ReadOnly))
            }
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'readonly' } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $message
            $fixture.operations.Count | Should -Be 0
            (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $hashes[0]
            (Get-TestTreeHashes $layout.application) | Should -BeExactly $tree
            [IO.File]::Exists((Join-Path $attempt.root 'before-recovery.json')) | Should -BeFalse

            $fixture.markConfigAtPreparation=$false
            [IO.File]::SetAttributes($config,$attributes)
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'corrected').status | Should -BeExactly 'RestoredEmpty'
            (Invoke-ClcIisDeployment @deploy).status | Should -BeExactly 'Deployed'
            (Get-FileHash -LiteralPath $config).Hash | Should -BeExactly $configHash
            (Get-Content -LiteralPath $config -Stream 'fixture') | Should -BeExactly 'IIS system stream'
        } finally { [IO.File]::SetAttributes($config,$attributes) }
    }

    It 'publishes state with Delete supplied by <Grant>' -Tag ClosureRecords -ForEach @(
        @{Grant='the record';ParentMask='0x1f01bf';StateMask='FRSD'},
        @{Grant='its parent';ParentMask='FA';StateMask='FR'}
    ) {
        $layout=$fixture.layout
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        Set-LifecycleDacl $layout.deployment "(A;;$ParentMask;;;$sid)(A;OICIIO;FA;;;$sid)"
        Set-LifecycleDacl $layout.state "(A;;$StateMask;;;$sid)"
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForFirstDeployment'
        $deploy=New-LifecycleRelease $fixture 1
        (Invoke-ClcIisDeployment @deploy).status | Should -Be 'Deployed'
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForDeployment'
    }

    It 'keeps readable state and rejects <Defect> before selecting a release' -Tag ClosureRecords -ForEach @(
        @{Defect='inherited record read denial'},@{Defect='inherited record rename denial'},
        @{Defect='missing record creation'},@{Defect='read-only state'},@{Defect='nonreplaceable state'}
    ) {
        $layout=$fixture.layout
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $full="(A;OICI;FA;;;$sid)"
        $lock=Invoke-TestPrivate Enter-ClcDeploymentLock @($layout)
        $lock.Dispose()
        Protect-LifecycleAcl @($layout.hostRecord,$layout.state,$layout.lock)
        $hash=(Get-FileHash $layout.state).Hash
        $deploy=New-LifecycleRelease $fixture 1
        try {
            switch ($Defect) {
                'inherited record read denial' { Set-LifecycleDacl $layout.deployment "(D;OINPIO;0x1;;;$sid)$full" }
                'inherited record rename denial' { Set-LifecycleDacl $layout.deployment "(A;;0x1f01bf;;;$sid)(A;CIIO;FA;;;$sid)(A;OIIO;FRFW;;;$sid)" }
                'missing record creation' { Set-LifecycleDacl $layout.deployment "(D;;0x2;;;$sid)$full" }
                'read-only state' { [IO.File]::SetAttributes($layout.state,'ReadOnly') }
                'nonreplaceable state' {
                    Set-LifecycleDacl $layout.deployment "(A;;0x1f01bf;;;$sid)(A;OICIIO;FA;;;$sid)"
                    Set-LifecycleDacl $layout.state "(A;;FR;;;$sid)"
                }
            }
            $entries=@([IO.Directory]::EnumerateFileSystemEntries($layout.deployment))
            $result=Test-ClcDeploymentHost @identity
            $result.status | Should -Be 'InvalidConfiguration'
            $result.findings.code | Should -Contain 'Clc.InsufficientAccess'
            @([IO.Directory]::EnumerateFileSystemEntries($layout.deployment)) | Should -Be $entries
            if ($Defect -eq 'inherited record read denial') {
                { & (Get-Module Clc.Deployment) { param($Path) Write-ClcLocalBytes $Path ([byte[]]@(42)) -Replace } $layout.state } |
                    Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*reopen*state.json*'
                $created=Join-Path $layout.deployment 'new-record.json'
                { Invoke-TestPrivate Write-ClcLocalBytes @($created,[byte[]]@(42)) } |
                    Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*reopen*new-record.json*'
                [IO.File]::Exists($created) | Should -BeFalse
            }
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.InsufficientAccess*'
            (Get-FileHash $layout.state).Hash | Should -BeExactly $hash
            $fixture.operations.Count | Should -Be 0
            if ($Defect -eq 'read-only state') { ([IO.File]::GetAttributes($layout.state) -band 1) | Should -Be 1 }
        } finally {
            Set-LifecycleDacl $layout.deployment $full
            Set-LifecycleDacl $layout.state "(A;;FA;;;$sid)"
            [IO.File]::SetAttributes($layout.state,'Normal')
        }
        (Invoke-ClcIisDeployment @deploy).status | Should -Be 'Deployed'
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForDeployment'
    }

    It 'rejects <Defect> before the recovery marker and retries the same attempt after correction' -Tag ClosureRecords -ForEach @(
        @{Defect='read-only state'},@{Defect='nonreplaceable state'},@{Defect='missing state creation'},
        @{Defect='unreadable new state'},@{Defect='unrenamable new state'},@{Defect='nonreplaceable journal'},
        @{Defect='blocked readiness record'},@{Defect='occupied restoration temporary'},@{Defect='delete-sharing state reader'},
        @{Defect='metadata-only state handle'}
    ) {
        $layout=$fixture.layout
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $full="(A;OICI;FA;;;$sid)"
        $prior=New-LifecycleRelease $fixture 1
        $null=Invoke-ClcIisDeployment @prior
        $previous=Get-TestTreeHashes $layout.application
        $deploy=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $attempt=Get-UnresolvedAttempt $fixture
        $journal=Join-Path $attempt.root 'attempt.json'
        $marker=Join-Path $attempt.root 'before-recovery.json'
        $obstruction=$null
        $reader=$null
        Protect-LifecycleAcl @($layout.hostRecord,$layout.state,$layout.lock,$attempt.root)
        $hash=(Get-FileHash $layout.state).Hash
        $failedTree=Get-TestTreeHashes $layout.application
        $fixture.operations.Clear()
        try {
            switch ($Defect) {
                'read-only state' { [IO.File]::SetAttributes($layout.state,'ReadOnly') }
                'nonreplaceable state' {
                    Set-LifecycleDacl $layout.deployment "(A;;0x1f01bf;;;$sid)(A;OICIIO;FA;;;$sid)"
                    Set-LifecycleDacl $layout.state "(A;;FR;;;$sid)"
                }
                'missing state creation' { Set-LifecycleDacl $layout.deployment "(D;;0x2;;;$sid)$full" }
                'unreadable new state' { Set-LifecycleDacl $layout.deployment "(D;OINPIO;0x1;;;$sid)$full" }
                'unrenamable new state' { Set-LifecycleDacl $layout.deployment "(A;;0x1f01bf;;;$sid)(A;CIIO;FA;;;$sid)(A;OIIO;FRFW;;;$sid)" }
                'nonreplaceable journal' {
                    Set-LifecycleDacl $attempt.root "(A;;0x1f01bf;;;$sid)(A;OICIIO;FA;;;$sid)"
                    Set-LifecycleDacl $journal "(A;;FR;;;$sid)"
                }
                'blocked readiness record' { $obstruction=Join-Path $attempt.root 'recovery-readiness-commissioned.json' }
                'occupied restoration temporary' { $obstruction=Join-Path $attempt.root 'restore.tmp' }
                'delete-sharing state reader' { $reader=[IO.File]::Open($layout.state,'Open','Read','ReadWrite,Delete') }
                'metadata-only state handle' { $reader=[Clc.Foundation.NativePaths]::Open($layout.state) }
            }
            if ($obstruction) { [IO.File]::WriteAllText($obstruction,'retained evidence') }
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'publication-check' } | Should -Throw -ErrorId 'Clc.*'
            [IO.File]::Exists($marker) | Should -BeFalse
            (Get-FileHash $layout.state).Hash | Should -BeExactly $hash
            (Get-TestTreeHashes $layout.application) | Should -BeExactly $failedTree
            $fixture.operations.Count | Should -Be 0
            if ($obstruction) { [IO.File]::ReadAllText($obstruction) | Should -BeExactly 'retained evidence' }
        } finally {
            if ($reader) { $reader.Dispose() }
            Set-LifecycleDacl $layout.deployment $full
            Set-LifecycleDacl $layout.state "(A;;FA;;;$sid)"
            Set-LifecycleDacl $attempt.root $full
            Set-LifecycleDacl $journal "(A;;FA;;;$sid)"
            [IO.File]::SetAttributes($layout.state,'Normal')
            if ($obstruction) { [IO.File]::Delete($obstruction) }
        }
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'publication-corrected').status | Should -Be 'RestoredPrevious'
        (Get-TestTreeHashes $layout.application) | Should -BeExactly $previous
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForDeployment'
        (Invoke-ClcIisDeployment @deploy).status | Should -Be 'Deployed'
    }

    It 'honors <Handle> when recovering to <Recovery> from <SiteState>' -Tag ApplicationSharing -ForEach @(
        foreach ($case in @(
            @{ Handle='a mapped executable image'; Entry='Probe.dll'; Share='Image'; Recovery='RestoredEmpty'; Blocked=$true; Running=$true },
            @{ Handle='a mapped executable image'; Entry='Probe.dll'; Share='Image'; Recovery='RestoredPrevious'; Blocked=$true; Running=$true },
            @{ Handle='a reader that permits delete but denies write'; Entry='Probe.dll'; Share='Read,Delete'; Recovery='RestoredEmpty'; Blocked=$false },
            @{ Handle='a read-sharing file reader'; Entry='static\candidate.bin'; Share='Read'; Recovery='RestoredEmpty'; Blocked=$true; Running=$true },
            @{ Handle='a delete-sharing file reader'; Entry='static\candidate.bin'; Share='ReadWrite,Delete'; Recovery='RestoredEmpty'; Blocked=$false; Running=$true },
            @{ Handle='a read-sharing directory handle'; Entry='static'; Share='Read'; Recovery='RestoredEmpty'; Blocked=$true },
            @{ Handle='a delete-sharing directory handle'; Entry='static'; Share='ReadWrite,Delete'; Recovery='RestoredEmpty'; Blocked=$false },
            @{ Handle='a delete-sharing file reader'; Entry='Probe.dll'; Share='ReadWrite,Delete'; Recovery='RestoredPrevious'; Blocked=$true; Running=$true },
            @{ Handle='a metadata-only file handle'; Entry='Probe.dll'; Share=$null; Recovery='RestoredPrevious'; Blocked=$true; Running=$true },
            @{ Handle='a directory reader that blocks publication'; Entry='static'; Share='Read'; Recovery='RestoredPrevious'; Blocked=$true; Running=$true },
            @{ Handle='a directory reader that permits publication'; Entry='static'; Share='ReadWrite'; Recovery='RestoredPrevious'; Blocked=$false }
        )) {
            $case.SiteState='Stopped'
            $case.WorkerReader=$false
            $case.Clone()
            if ($case['Running']) { $case.SiteState='Started'; $case }
        }
        @{ Handle='an image released by IIS shutdown'; Entry='Probe.dll'; Share='Image'; Recovery='RestoredPrevious';
            Blocked=$false; SiteState='Started'; WorkerReader=$true }
        @{ Handle='a reader released by IIS shutdown'; Entry='Probe.dll'; Share='Read'; Recovery='RestoredPrevious';
            Blocked=$false; SiteState='Started'; WorkerReader=$true }
    ) {
        $layout=$fixture.layout
        $restorePrevious=$Recovery -ceq 'RestoredPrevious'
        $candidatePaths=@('static\candidate.bin')
        if ($restorePrevious) {
            $priorPaths=@()
            if ($Entry -ceq 'static') {
                $priorPaths=@('static\prior.bin','static\retained.bin')
                $candidatePaths+='static\retained.bin'
            }
            $prior=New-LifecycleRelease $fixture 1 -ExtraPath $priorPaths
            $null=Invoke-ClcIisDeployment @prior
        }
        $previousTree=Get-TestTreeHashes $layout.application
        $release=New-LifecycleRelease $fixture 2 -ExtraPath $candidatePaths -NativeImage:($Share -eq 'Image')
        $fixture.health=$false
        { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $fixture.site.State | Should -BeExactly 'Stopped'
        $fixture.pool.State | Should -BeExactly 'Stopped'
        $fixture.manager.WorkerProcesses.Count | Should -Be 0
        $fixture.operations.Clear()
        $attempt=Get-UnresolvedAttempt $fixture
        $marker=Join-Path $attempt.root 'before-recovery.json'
        $journal=Join-Path $attempt.root 'attempt.json'
        $original=[IO.File]::ReadAllText($journal)
        (Invoke-TestPrivate Read-ClcLocalRecord @($journal,'attempt')).backupVerified | Should -BeTrue
        $manifest=Get-Content -LiteralPath (Join-Path $attempt.root 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
        $failedTree=Get-TestTreeHashes $layout.application
        $stateHash=(Get-FileHash -LiteralPath $layout.state).Hash
        if ($SiteState -ceq 'Started') { Start-LifecycleIisFixture $fixture }
        $path=Join-Path $layout.application $Entry
        $reader=if ($Share -eq 'Image') { [Clc.Test.MappedFixture]::Open($path,'Image') }
            elseif (-not $Share) { [Clc.Foundation.NativePaths]::Open($path) }
            elseif ([IO.Directory]::Exists($path)) { [Clc.Test.LifecycleDirectory]::OpenForListing($path,$Share) }
            else { [IO.File]::Open($path,'Open','Read',$Share) }
        if ($WorkerReader) {
            $fixture.workerReader=$reader
            Mock Invoke-ClcIisChange -ModuleName Clc.Deployment -ParameterFilter { $Operation -ceq 'StopPool' } {
                $f=$global:ClcTestLifecycle
                $f.operations.Add($Operation)
                $f.workerReader.Dispose()
                $f.pool.State='Stopped'
                $f.manager.WorkerProcesses=@()
            }
        }
        try {
            $inventory=Invoke-TestPrivate Get-ClcTreeInventory @($layout.application,$manifest.files)
            $inventory.files.Count | Should -Be $manifest.files.Count
            if ($Blocked) {
                { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'sharing' } |
                    Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*'$path'*Close conflicting handles*"
                [IO.File]::Exists($marker) | Should -BeFalse
                $prep=Invoke-TestPrivate Read-ClcLocalRecord @($journal,'attempt')
                $prep.phase | Should -BeExactly 'PreparingRecovery'
                ($prep.deployment | ConvertTo-Json -Compress -Depth 16) | Should -BeExactly $original
                (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $stateHash
                (Get-TestTreeHashes $layout.application) | Should -BeExactly $failedTree
                if ($SiteState -ceq 'Started') {
                    ($fixture.operations -join ',') | Should -BeExactly 'DisableStartup,StopSite,StopPool'
                    $fixture.site.State | Should -BeExactly 'Stopped'
                    $fixture.pool.State | Should -BeExactly 'Stopped'
                    $fixture.manager.WorkerProcesses.Count | Should -Be 0
                    $fixture.site.ServerAutoStart | Should -BeFalse
                    $fixture.pool.AutoStart | Should -BeFalse
                } else { $fixture.operations.Count | Should -Be 0 }
            } else {
                $result=Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'sharing'
                (Get-TestTreeHashes $layout.application) | Should -BeExactly $previousTree
            }
        } finally { $reader.Dispose() }
        if ($Blocked) { $result=Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'sharing' }
        $result.attemptId | Should -BeExactly $attempt.id
        $result.status | Should -BeExactly $Recovery
        if ($SiteState -ceq 'Started') { @($fixture.operations | Where-Object { $_ -ceq 'StopPool' }).Count | Should -Be 1 }
        [IO.File]::ReadAllText($marker) | Should -BeExactly $original
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        (Get-TestTreeHashes $layout.application) | Should -BeExactly $previousTree
        if ($restorePrevious) {
            $result.releaseId | Should -BeExactly 'v1-0-0-dev-1'
            $result.workerCount | Should -Be 1
            [IO.File]::Exists((Join-Path $attempt.root 'recovery-readiness-commissioned.json')) | Should -BeTrue
        } else {
            @([IO.Directory]::GetFileSystemEntries($layout.application)).Count | Should -Be 0
        }
    }

    It 'handles <Kind> when deploying to a <SiteState> site' -Tag ApplicationSharing -ForEach @(
        @{SiteState='Started'; Kind='reader'},@{SiteState='Stopped'; Kind='reader'},
        @{SiteState='Started'; Kind='image'},@{SiteState='Stopped'; Kind='image'}
    ) {
        $prior=New-LifecycleRelease $fixture 1 -NativeImage:($Kind -eq 'image')
        $null=Invoke-ClcIisDeployment @prior
        $next=New-LifecycleRelease $fixture 2
        $layout=$fixture.layout
        $path=Join-Path $layout.application 'Probe.dll'
        $before=Get-TestTreeHashes $layout.application
        $stateHash=(Get-FileHash -LiteralPath $layout.state).Hash
        $attempts=@([IO.Directory]::GetDirectories($layout.deployment,'attempt-*'))
        $fixture.operations.Clear()
        if ($SiteState -ceq 'Stopped') {
            $fixture.site.State=$fixture.pool.State='Stopped'
            $fixture.manager.WorkerProcesses=@()
        } else {
            Mock Invoke-ClcIisChange -ModuleName Clc.Deployment -ParameterFilter { $Operation -ceq 'StopPool' } {
                $f=$global:ClcTestLifecycle
                $f.operations.Add($Operation)
                $f.workerReader.Dispose()
                $f.pool.State='Stopped'
                $f.manager.WorkerProcesses=@()
            }
        }
        $reader=if ($Kind -eq 'image') { [Clc.Test.MappedFixture]::Open($path,'Image') } else { [IO.File]::Open($path,'Open','Read','Read') }
        $fixture.workerReader=$reader
        try {
            if ($SiteState -ceq 'Started' -and $Kind -ceq 'reader') {
                (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForDeployment'
            }
            if ($SiteState -ceq 'Stopped') {
                { Invoke-ClcIisDeployment @next } |
                    Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*'$path'*Close conflicting handles*"
                (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $stateHash
                @([IO.Directory]::GetDirectories($layout.deployment,'attempt-*')) | Should -Be $attempts
                (Get-TestTreeHashes $layout.application) | Should -BeExactly $before
                $fixture.operations.Count | Should -Be 0
            } else {
                $result=Invoke-ClcIisDeployment @next
                if ($Kind -eq 'image') { $reader.IsClosed | Should -BeTrue } else { $reader.CanRead | Should -BeFalse }
            }
        } finally { $reader.Dispose() }
        if ($SiteState -ceq 'Stopped') { $result=Invoke-ClcIisDeployment @next }
        $result.status | Should -BeExactly 'Deployed'
        $result.workerCount | Should -Be 1
        [IO.File]::ReadAllText($path) | Should -BeExactly 'synthetic release 2'
    }

    It 'removes candidate-only files and directories unreadable to IIS during <Recovery>' -Tag ClosureLifecycle -ForEach @(
        @{Recovery='RestoredEmpty'},@{Recovery='RestoredPrevious'}
    ) {
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $runtime=$fixture.runtimeSid
        $root=$fixture.layout.application
        $candidatePaths=@('discard\candidate.bin')
        if ($Recovery -eq 'RestoredPrevious') {
            $prior=New-LifecycleRelease $fixture 1 -ExtraPath 'keep\prior.bin'
            $null=Invoke-ClcIisDeployment @prior
            $candidatePaths+='keep\prior.bin'
        }
        $before=Get-TestTreeHashes $root
        $deploy=New-LifecycleRelease $fixture 2 -ExtraPath $candidatePaths
        $fixture.health=$false
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $attempt=Get-UnresolvedAttempt $fixture
        $folder=Join-Path $root 'discard'
        Set-LifecycleDacl $folder "(D;OICI;0x1;;;$runtime)(A;OICI;FA;;;$sid)"
        [IO.File]::ReadAllBytes((Join-Path $folder 'candidate.bin')).Length | Should -Be 4096
        $fixture.health=$true
        if ($Recovery -eq 'RestoredPrevious') {
            $kept=Join-Path $root 'keep'
            Set-LifecycleDacl $kept "(D;;0x1;;;$runtime)(A;OICI;FA;;;$sid)"
            $keptAcl=(Get-Acl -LiteralPath $kept).Sddl
        }
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'discard-candidate').status | Should -Be $Recovery
        [IO.Directory]::Exists($folder) | Should -BeFalse
        (Get-TestTreeHashes $root) | Should -BeExactly $before
        if ($Recovery -eq 'RestoredPrevious') { (Get-Acl -LiteralPath $kept).Sddl | Should -BeExactly $keptAcl }
    }

    It 'inherits runtime-only ACLs on new files and directories while preserving existing file grants' -Tag PublicationPermissions,ClosureLifecycle {
        $root=$fixture.layout.application
        $caller=$fixture.callerSid
        $runtime=$fixture.runtimeSid
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/keep.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $config=Join-Path $root 'web.config'
        Protect-LifecycleAcl $config
        $before=@(Get-LifecycleFileRules $config | Sort-Object)
        # The deployment account can verify and remove every entry. The runtime-only deny inherits.
        Set-LifecycleDacl $root "(D;OICIIO;0x20;;;$runtime)(A;OICI;0x120089;;;$runtime)(A;OICI;FA;;;$caller)"
        (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForDeployment'
        $upgrade=New-LifecycleRelease $fixture 2 -ExtraPath @('static/keep.txt','new.txt','new/file.txt')
        (Invoke-ClcIisDeployment @upgrade).status | Should -BeExactly 'Deployed'
        foreach ($relative in @('new.txt','new','new/file.txt')) {
            $path=Join-Path $root $relative
            $inherited=(Get-Acl -LiteralPath $path).GetAccessRules($false,$true,[Security.Principal.SecurityIdentifier])
            $inherited | Where-Object { $_.IdentityReference.Value -ceq $runtime -and $_.AccessControlType -eq 'Deny' -and
                ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ExecuteFile) } | Should -Not -BeNullOrEmpty
            $inherited | Where-Object { $_.IdentityReference.Value -ceq $runtime -and $_.AccessControlType -eq 'Allow' -and
                ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData) } | Should -Not -BeNullOrEmpty
        }
        (Get-Acl -LiteralPath $config).AreAccessRulesProtected | Should -BeTrue
        @(Get-LifecycleFileRules $config | Sort-Object) | Should -Be $before
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        Should -Invoke Get-ClcEffectiveAccess -ModuleName Clc.Deployment -Times 0 -Exactly -ParameterFilter {
            $Sid -cne $global:ClcTestLifecycle.callerSid
        }
    }

    It 'reports a read-only lock without changing it and admits deployment and recovery after correction' -Tag ClosureLifecycle {
        $path=$fixture.layout.lock
        [IO.File]::WriteAllBytes($path,[byte[]]::new(0))
        [IO.File]::SetAttributes($path,'ReadOnly')
        try {
            $check=Test-ClcDeploymentHost @identity
            $check.status | Should -Be 'InvalidConfiguration'
            $check.findings.code | Should -Contain 'Clc.InsufficientAccess'
            $check.findings.message | Should -Match 'Clear the Read-only attribute.*deployment\.lock'
            ([IO.File]::GetAttributes($path) -band 1) | Should -Be 1
        } finally { [IO.File]::SetAttributes($path,'Normal') }
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForFirstDeployment'
        $deploy=New-LifecycleRelease $fixture 1
        $fixture.health=$false
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $attempt=Get-UnresolvedAttempt $fixture
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'lock-corrected').status | Should -Be 'RestoredEmpty'
        $fixture.health=$true
        (Invoke-ClcIisDeployment @deploy).status | Should -Be 'Deployed'
    }

    It 'checks that a new lock can be reopened without creating it during Validate' -Tag ClosureLifecycle {
        $layout=$fixture.layout
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $full="(A;OICI;FA;;;$sid)"
        Set-LifecycleDacl $layout.deployment "(D;OIIO;0x2;;;$sid)$full"
        $deploy=New-LifecycleRelease $fixture 1
        try {
            (Test-ClcDeploymentHost @identity).findings.message | Should -Match 'reopen a new deployment lock'
            [IO.File]::Exists($layout.lock) | Should -BeFalse
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*reopen the newly created deployment lock*'
            [IO.FileInfo]::new($layout.lock).Length | Should -Be 0
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            $fixture.operations.Count | Should -Be 0
        } finally { Set-LifecycleDacl $layout.deployment $full }
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForFirstDeployment'
        (Invoke-ClcIisDeployment @deploy).status | Should -Be 'Deployed'
    }

    It 'checks deployment account readback of external configuration during read-only Validate' -Tag ClosureLifecycle {
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $config=$fixture.layout.config
        Set-LifecycleDacl $config "(A;;0x120088;;;$sid)"
        try {
            $check=Test-ClcDeploymentHost @identity
            $check.findings.code | Should -Contain 'Clc.InsufficientAccess'
            $check.findings.message | Should -Match 'read access to .*application\.json'
            [IO.File]::Exists($fixture.layout.lock) | Should -BeFalse
        } finally { Set-LifecycleDacl $config "(A;;FA;;;$sid)" }
        (Test-ClcDeploymentHost @identity).status | Should -Be 'ReadyForFirstDeployment'
    }

    It 'reports an unexpected nonempty lock without changing its bytes' -Tag ClosureLifecycle {
        $path=$fixture.layout.lock
        [IO.File]::WriteAllBytes($path,[byte[]]@(42))
        (Test-ClcDeploymentHost @identity).findings.code | Should -Contain 'Clc.UnsafePath'
        [IO.File]::ReadAllBytes($path) | Should -Be 42
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.UnsafePath*'
        $fixture.operations.Count | Should -Be 0
    }

    It 'keeps IIS running when the candidate changes the recorded key compatibility identity' -Tag ClosureLifecycle {
        $prior=New-LifecycleRelease $fixture 1
        $null=Invoke-ClcIisDeployment @prior
        $before=Get-TestTreeHashes $fixture.layout.application
        $candidate=New-LifecycleRelease $fixture 2
        Mock Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -ParameterFilter { $Root -like '*\stage' } {
            return @{revision='revision-one';keyStoreCompatibilityId='key-store-two';runtimeEnvironment=$Context.environment}
        }
        $fixture.operations.Clear()
        { Invoke-ClcIisDeployment @candidate } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*' -ExpectedMessage '*recorded*current deployment*'
        $fixture.operations.Count | Should -Be 0
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $before
        $attempt=Get-UnresolvedAttempt $fixture
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'key-compatibility').status | Should -Be 'RestoredPrevious'
    }

    It 'validates and deploys an existing host with broader grants, then recovers a previous release' -Tag PublicationPermissions,ClosurePermissions,BackupAdmission {
        $fixture.runtimeSid=Invoke-TestPrivate Get-ClcCallerSid
        $layout=$fixture.layout
        $directoryGrant=[Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new('S-1-5-11'),'FullControl','ContainerInherit, ObjectInherit','None','Allow')
        foreach ($path in @($layout.application,(Split-Path -Parent $layout.config),$layout.inbox,$layout.deployment)) {
            $acl=Get-Acl -LiteralPath $path
            $acl.AddAccessRule($directoryGrant)
            Set-Acl -LiteralPath $path -AclObject $acl
        }
        $extraWriter=[Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-3001'),'Write','Allow')
        $acl=Get-Acl -LiteralPath $layout.hostRecord
        $acl.AddAccessRule($extraWriter)
        Set-Acl -LiteralPath $layout.hostRecord -AclObject $acl

        $preserved=@($layout.root,$layout.application,$layout.config,$layout.keys,$layout.logs,$layout.inbox,$layout.deployment,$layout.hostRecord)
        $beforeAcls=(Get-Acl -LiteralPath $preserved).Sddl
        $beforeRecords=(Get-FileHash -LiteralPath @($layout.hostRecord,$layout.state)).Hash
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
        $init=$fixture.init
        (Initialize-ClcDeploymentHost -Operation Initialize @init).status | Should -BeExactly 'AlreadyInitialized'
        (Get-FileHash -LiteralPath @($layout.hostRecord,$layout.state)).Hash | Should -Be $beforeRecords

        $first=New-LifecycleRelease $fixture 1 -ExtraPath @('static/keep.txt','static/retired.txt','obsolete/nested/old.txt')
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $static=Join-Path $layout.application 'static'
        $retired=Join-Path $static 'retired.txt'
        $obsolete=Join-Path $layout.application 'obsolete'
        Protect-LifecycleAcl @($retired,(Join-Path $obsolete 'nested/old.txt'))
        $staticAcl=(Get-Acl -LiteralPath $static).Sddl
        $binary=Join-Path $layout.application 'Probe.dll'
        $acl=Get-Acl -LiteralPath $binary
        $acl.AddAccessRule($extraWriter)
        Set-Acl -LiteralPath $binary -AclObject $acl
        $firstRules=@(Get-LifecycleFileRules $binary | Sort-Object)
        $firstTree=Get-TestTreeHashes $layout.application
        $upgrade=New-LifecycleRelease $fixture 2 -ExtraPath @('static/keep.txt','static/new.txt')
        $fixture.health=$false
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        [IO.File]::Exists($retired) | Should -BeFalse
        [IO.Directory]::Exists($obsolete) | Should -BeFalse
        $newFile=Join-Path $static 'new.txt'
        $newRules=(Get-Acl -LiteralPath $newFile).GetAccessRules($false,$true,[Security.Principal.SecurityIdentifier])
        $newRules.IdentityReference.Value | Should -Contain 'S-1-5-11'
        (Get-Acl -LiteralPath $static).Sddl | Should -BeExactly $staticAcl
        $attempt=Get-UnresolvedAttempt $fixture
        $journalPath=Join-Path $attempt.root 'attempt.json'
        $journal=Invoke-TestPrivate Read-ClcLocalRecord @($journalPath,'attempt')
        $journal.backupVerified | Should -BeTrue
        (Get-TestTreeHashes (Join-Path $attempt.root 'backup')) | Should -BeExactly $firstTree
        foreach ($code in 'Clc.DeploymentTrustBoundary','Clc.InsufficientRuntimeAccess','Clc.RuntimeAccess','Clc.KeyStoreAccess') {
            $journal.errorCode=$code
            & (Get-Module Clc.Deployment) { param($path,$record) Write-ClcLocalRecord $path $record -Replace } $journalPath $journal
            (Invoke-TestPrivate Read-ClcLocalRecord @($journalPath,'attempt')).errorCode | Should -BeExactly $code
        }
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
        (Invoke-TestPrivate Read-ClcLocalRecord @((Join-Path $attempt.root 'before-recovery.json'),'attempt')).errorCode |
            Should -BeExactly 'Clc.KeyStoreAccess'
        (Get-TestTreeHashes $layout.application) | Should -BeExactly $firstTree
        (Get-Acl -LiteralPath $static).Sddl | Should -BeExactly $staticAcl
        (Get-Acl -LiteralPath $retired).AreAccessRulesProtected | Should -BeFalse
        [IO.Directory]::Exists((Join-Path $obsolete 'nested')) | Should -BeTrue
        @(Get-LifecycleFileRules $binary | Sort-Object) | Should -Be $firstRules
        (Get-Acl -LiteralPath $preserved).Sddl | Should -Be $beforeAcls
        (Get-FileHash -LiteralPath $layout.hostRecord).Hash | Should -BeExactly $beforeRecords[0]
        (Get-LifecycleState $fixture).schemaVersion | Should -Be 1
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForDeployment'
    }

    It 'requires prior-release readiness after restoring a file with a runtime-only inherited deny (<Ready>)' -Tag PublicationPermissions -ForEach @(
        @{Ready=$true},@{Ready=$false}
    ) {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath @('static/keep.txt','static/retired.txt')
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $root=$fixture.layout.application
        $prior=Get-TestTreeHashes $root
        $recordedRelease=(Get-LifecycleState $fixture).current.release.attemptId
        $upgrade=New-LifecycleRelease $fixture 2 -ExtraPath 'static/keep.txt'
        $fixture.health=$false
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $static=Join-Path $root 'static'
        $retired=Join-Path $static 'retired.txt'
        [IO.File]::Exists($retired) | Should -BeFalse
        Protect-LifecycleAcl (Join-Path $static 'keep.txt')
        $runtime=$fixture.runtimeSid
        Set-LifecycleDacl $static "(D;OIIO;0x20;;;$runtime)(A;OICI;FA;;;$($fixture.callerSid))"
        $attempt=Get-UnresolvedAttempt $fixture
        $marker=Join-Path $attempt.root 'before-recovery.json'
        $fixture.health=$Ready
        if ($Ready) {
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
            [IO.File]::Exists((Join-Path $attempt.root 'recovery-readiness-commissioned.json')) | Should -BeTrue
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        } else {
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture' } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            (Get-LifecycleState $fixture).pending.attemptId | Should -BeExactly $attempt.id
            (Invoke-TestPrivate Read-ClcLocalRecord @((Join-Path $attempt.root 'attempt.json'),'attempt')).phase | Should -BeExactly 'Recovering'
            $fixture.site.State | Should -BeExactly 'Stopped'
            $fixture.pool.AutoStart | Should -BeFalse
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture' } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
        }
        [IO.File]::Exists($marker) | Should -BeTrue
        (Get-TestTreeHashes $root) | Should -BeExactly $prior
        (Get-LifecycleState $fixture).current.release.attemptId | Should -BeExactly $recordedRelease
        (Get-Acl -LiteralPath $retired).GetAccessRules($false,$true,[Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.IdentityReference.Value -ceq $runtime -and $_.AccessControlType -eq 'Deny' } |
            Should -Not -BeNullOrEmpty
        Should -Invoke Get-ClcEffectiveAccess -ModuleName Clc.Deployment -Times 0 -Exactly -ParameterFilter {
            $Sid -cne $global:ClcTestLifecycle.callerSid
        }
    }

    It 'checks an installed nested file before <State> deployment and accepts <Correction>' -Tag MandatoryPublication -ForEach @(
        @{State='Started';Correction='clearing Read-only'},
        @{State='Stopped';Correction='file Delete'},
        @{State='Started';Correction='parent Delete Child'}
    ) {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath @('static/keep.txt','static/nested/old.bin','static/nested/stay.bin')
        $null=Invoke-ClcIisDeployment @first
        $next=New-LifecycleRelease $fixture 2 -ExtraPath @('static/keep.txt','static/nested/stay.bin')
        $parent=Join-Path $fixture.layout.application 'static/nested'
        $file=Join-Path $parent 'old.bin'
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        if ($State -ceq 'Stopped') {
            $fixture.site.State=$fixture.pool.State='Stopped'
            $fixture.manager.WorkerProcesses=@()
        }
        $original=[IO.File]::GetAttributes($parent)
        try {
            # The next release keeps this directory even though it removes old.bin.
            [IO.File]::SetAttributes($parent,$original -bor [IO.FileAttributes]::ReadOnly)
            if ($Correction -ceq 'clearing Read-only') {
                [IO.File]::SetAttributes($file,[IO.FileAttributes]::ReadOnly)
            } else {
                Set-LifecycleDacl $parent "(D;;0x40;;;$sid)(A;OICI;FA;;;$sid)"
                Set-LifecycleDacl $file "(D;;0x10002;;;$sid)(A;;FA;;;$sid)"
            }
            $stateHash=(Get-FileHash $fixture.layout.state).Hash
            $attempts=@([IO.Directory]::GetDirectories($fixture.layout.deployment,'attempt-*'))
            $check=Test-LifecycleReadOnlyValidation $fixture
            $check.ready | Should -BeFalse
            $check.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $check.findings[0].message | Should -BeLike "*'$file'*"
            { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*'$file'*"
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            @([IO.Directory]::GetDirectories($fixture.layout.deployment,'attempt-*')) | Should -Be $attempts
            switch ($Correction) {
                'clearing Read-only' { [IO.File]::SetAttributes($file,[IO.FileAttributes]::Normal) }
                'file Delete' { Set-LifecycleDacl $file "(D;;0x2;;;$sid)(A;;FA;;;$sid)" }
                'parent Delete Child' { Set-LifecycleDacl $parent "(A;;0x40;;;AU)(A;OICI;0x1f01bf;;;$sid)" }
            }
            (Test-LifecycleReadOnlyValidation $fixture).status | Should -BeExactly 'ReadyForDeployment'
            (Invoke-ClcIisDeployment @next).status | Should -BeExactly 'Deployed'
            [IO.File]::Exists($file) | Should -BeFalse
        } finally {
            [IO.File]::SetAttributes($parent,$original)
            Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)"
        }
    }

    It 'observes <Entry> with <Share> sharing before deployment' -Tag MandatoryPublication -ForEach @(
        @{Entry='Application';Share='Read';Blocked=$true},
        @{Entry='Application';Share='ReadWrite';Blocked=$false},
        @{Entry='web.config';Share='ReadWrite,Delete';Blocked=$true},
        @{Entry='state.json';Share='ReadWrite,Delete';Blocked=$true},
        @{Entry='Deployment';Share='Read';Blocked=$true},
        @{Entry='Deployment';Share='ReadWrite';Blocked=$false},
        @{Entry='old.bin';Share='Read';Blocked=$true},
        @{Entry='old.bin';Share='Read,Delete';Blocked=$false}
    ) {
        $layout=$fixture.layout
        if ($Entry -cne 'Application') {
            $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/old.bin'
            $null=Invoke-ClcIisDeployment @first
            if ($Entry -cnotin @('state.json','Deployment')) {
                $fixture.site.State=$fixture.pool.State='Stopped'
                $fixture.manager.WorkerProcesses=@()
            }
        }
        $next=New-LifecycleRelease $fixture 2
        $path=switch ($Entry) {
            Application { $layout.application }
            Deployment { $layout.deployment }
            'state.json' { $layout.state }
            'web.config' { Join-Path $layout.application $Entry }
            'old.bin' { Join-Path $layout.application 'static/old.bin' }
        }
        $reader=if ([IO.Directory]::Exists($path)) { [Clc.Test.LifecycleDirectory]::OpenForListing($path,$Share) }
            else { [IO.File]::Open($path,'Open','Read',$Share) }
        try {
            $check=Test-LifecycleReadOnlyValidation $fixture
            $check.ready | Should -Be (-not $Blocked)
            if ($Blocked) {
                $check.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
                $check.findings[0].message | Should -BeLike "*'$path'*"
                { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.InsufficientAccess*'
            } else {
                if ($Entry -ceq 'old.bin') {
                    $retain=New-LifecycleRelease $fixture 2 -ExtraPath 'static/old.bin'
                    { Invoke-ClcIisDeployment @retain } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*replace '$path'*"
                }
                (Invoke-ClcIisDeployment @next).status | Should -BeExactly 'Deployed'
            }
        } finally { $reader.Dispose() }
        if ($Blocked) {
            (Test-LifecycleReadOnlyValidation $fixture).ready | Should -BeTrue
            (Invoke-ClcIisDeployment @next).status | Should -BeExactly 'Deployed'
        }
    }

    It 'requires Add File on Application for <Ready> without changing the validated host' -Tag RootPublication -ForEach @(
        @{Installed=$false;Ready='ReadyForFirstDeployment'},@{Installed=$true;Ready='ReadyForDeployment'}
    ) {
        $layout=$fixture.layout
        $root=$layout.application
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $fixture.runtimeSid=$sid
        if ($Installed) {
            $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/keep.txt'
            (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        }
        $release=New-LifecycleRelease $fixture 2
        $fixture.operations.Clear()
        $attempts=@([IO.Directory]::GetDirectories($layout.deployment,'attempt-*'))
        $state=(Get-FileHash -LiteralPath $layout.state).Hash
        $before=Get-TestTreeHashes $root
        $source=Join-Path $fixture.parent 'publication.tmp'
        [IO.File]::WriteAllText($source,'fixture')
        $config=Join-Path $root 'web.config'
        $snapshot={
            [IO.Directory]::GetFileSystemEntries($layout.root,'*','AllDirectories') | Sort-Object
            Get-TestTreeHashes $layout.root
            (Get-Acl -LiteralPath $root).Sddl
            $fixture.site.State; $fixture.site.ServerAutoStart; $fixture.pool.State; $fixture.pool.AutoStart
            $fixture.manager.WorkerProcesses.Count; $fixture.operations.Count
        }
        try {
            Set-LifecycleDacl $root "(D;;0x2;;;$sid)(A;OICI;FA;;;$sid)"
            $descriptor=Invoke-TestPrivate Get-ClcSecurityDescriptor @($source)
            $denial=try { [Clc.Foundation.NativePaths]::PublishFile($source,$config,$descriptor,$Installed) }
                catch { $_.Exception.GetBaseException() }
            $denial.NativeErrorCode | Should -Be 5
            (Get-TestTreeHashes $root) | Should -BeExactly $before

            $observed=@(& $snapshot)
            $check=Test-ClcDeploymentHost @identity
            $check.ready | Should -BeFalse
            $check.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $check.findings[0].message | Should -BeLike "*Add File*'$root'*"
            @(& $snapshot) | Should -Be $observed

            { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*Add File*'$root'*"
            [IO.Directory]::GetDirectories($layout.deployment,'attempt-*') | Should -Be $attempts
            (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $state
            $fixture.operations.Count | Should -Be 0

            # Authenticated Users supplies Add File. The explicit account grant still omits it on the root.
            Set-LifecycleDacl $root "(A;;0x1f01fd;;;$sid)(A;OICIIO;FA;;;$sid)(A;;0x2;;;AU)"
            $observed=@(& $snapshot)
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly $Ready
            @(& $snapshot) | Should -Be $observed
            (Invoke-ClcIisDeployment @release).status | Should -BeExactly 'Deployed'
        } finally { Set-LifecycleDacl $root "(A;OICI;FA;;;$sid)" }
    }

    It 'checks deployment read access on new web.config and the installed attribute on replacement' -Tag RootPublication {
        $sid=$fixture.callerSid
        $root=$fixture.layout.application
        $release=New-LifecycleRelease $fixture 1
        Set-LifecycleDacl $root "(D;OIIO;0x1;;;$sid)(A;OICI;FA;;;$sid)"
        try {
            $check=Test-ClcDeploymentHost @identity
            $check.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $check.findings[0].message | Should -BeLike '*read and hash*web.config*'
            { Invoke-ClcIisDeployment @release } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*read and hash the application file*'
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            $fixture.operations.Count | Should -Be 0
        } finally {
            Set-LifecycleDacl $root "(A;OICI;FA;;;$sid)"
        }
        (Invoke-ClcIisDeployment @release).status | Should -BeExactly 'Deployed'
        $config=Join-Path $root 'web.config'
        $attributes=[IO.File]::GetAttributes($config)
        try {
            [IO.File]::SetAttributes($config,$attributes -bor [IO.FileAttributes]::ReadOnly)
            $check=Test-ClcDeploymentHost @identity
            $check.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $check.findings[0].message | Should -BeLike "*Read-only*'$config'*"
        } finally { [IO.File]::SetAttributes($config,$attributes) }
    }

    It 'projects <Right> inside a new attempt without creating anything' -Tag AttemptAdmission -ForEach @(
        @{Right='Add File'; Message='*create*attempt-*replace.tmp*'},
        @{Right='record readback'; Message='*reopen*attempt-*attempt.json*'}
    ) {
        $parent=$fixture.layout.deployment
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $release=New-LifecycleRelease $fixture 1
        $entries=[IO.Directory]::GetFileSystemEntries($parent)
        try {
            $aces=if ($Right -eq 'Add File') { "(D;CIIO;0x2;;;$sid)(A;OICI;FA;;;$sid)" }
                else { "(A;;FA;;;$sid)(A;CIIO;FA;;;$sid)(A;OINPIO;FA;;;$sid)(A;OIIO;0x1f01fe;;;$sid)" }
            Set-LifecycleDacl $parent $aces
            $validation=Test-ClcDeploymentHost @identity
            $validation.ready | Should -BeFalse
            $validation.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $validation.findings[0].message | Should -BeLike $Message
            [IO.Directory]::GetFileSystemEntries($parent) | Should -Be $entries
            [IO.File]::Exists($fixture.layout.lock) | Should -BeFalse
            { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $Message
            [IO.Directory]::GetDirectories($parent,'attempt-*') | Should -BeNullOrEmpty
        } finally { Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)" }
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
        (Invoke-ClcIisDeployment @release).status | Should -BeExactly 'Deployed'
    }

    It 'checks <Right> inside stage before selecting the release' -Tag StagingAccess -ForEach @(
        @{Right='Add File';Mask='0x1f01fd';Message='*create staged files*stage*'},
        @{Right='List Directory';Mask='0x1f01fe';Message='*enumerate and inspect*stage*'}
    ) {
        $deployment=$fixture.layout.deployment
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $release=New-LifecycleRelease $fixture 1
        $entries=[IO.Directory]::GetFileSystemEntries($deployment)
        $state=(Get-FileHash $fixture.layout.state).Hash
        $fixture.operations.Clear()
        try {
            # The CI/NP grant reaches attempt directories. Stage receives only the propagating grant.
            Set-LifecycleDacl $deployment "(A;;FA;;;$sid)(A;CINPIO;FA;;;$sid)(A;CIIO;$Mask;;;$sid)(A;OIIO;FA;;;$sid)"
            $probe=Join-Path $deployment 'disposable'
            $stage=Join-Path $probe 'stage'
            $null=[IO.Directory]::CreateDirectory($stage)
            [IO.File]::WriteAllText((Join-Path $probe 'record'),'fixture')
            $denied=try {
                if ($Right -eq 'Add File') { [IO.File]::WriteAllText((Join-Path $stage 'payload'),'fixture') }
                else { $null=[IO.Directory]::GetFileSystemEntries($stage) }
            } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            [IO.Directory]::Delete($stage)
            [IO.File]::Delete((Join-Path $probe 'record'))
            [IO.Directory]::Delete($probe)
            $result=Test-ClcDeploymentHost @identity
            $result.ready | Should -BeFalse
            $result.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $result.findings[0].message | Should -BeLike $Message
            [IO.Directory]::GetFileSystemEntries($deployment) | Should -Be $entries
            { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $Message
            [IO.Directory]::GetDirectories($deployment,'attempt-*') | Should -BeNullOrEmpty
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $state
            $fixture.operations.Count | Should -Be 0
        } finally { Set-LifecycleDacl $deployment "(A;OICI;FA;;;$sid)" }
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
        (Invoke-ClcIisDeployment @release).status | Should -BeExactly 'Deployed'
    }

    It 'projects <Kind> file creation and readback through each required directory' -Tag StagingAccess,BackupAdmission -ForEach @(
        @{Directory='stage';Kind='staged'},@{Directory='backup';Kind='backup'}
    ) {
        $attempt=Join-Path $fixture.parent 'projection'
        $root=Join-Path $attempt $Directory
        $null=[IO.Directory]::CreateDirectory($attempt)
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $files=@(@{path='application/web.config'},@{path='application/nested/file.txt'})
        $project={
            $descriptor=Invoke-TestPrivate Get-ClcSecurityDescriptor @($attempt)
            & (Get-Module Clc.Deployment) {
                param($Path,$Descriptor,$Files,$Backup)
                Assert-ClcInheritedPayloadAccess $Path $Descriptor $Files -Backup:$Backup
            } $root $descriptor $files ($Directory -ceq 'backup')
        }
        try {
            Set-LifecycleDacl $attempt "(A;CI;FA;;;$sid)(A;OIIO;0x1f01fe;;;$sid)"
            $null=[IO.Directory]::CreateDirectory($root)
            $payload=Join-Path $root 'web.config'
            [IO.File]::WriteAllText($payload,'fixture')
            $denied=try { $null=[IO.File]::ReadAllBytes($payload) } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            $project | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*reopen and verify $Kind files*$Directory\web.config*"

            Set-LifecycleDacl $attempt "(A;;FA;;;$sid)(A;CINPIO;FA;;;$sid)(A;CIIO;0x1f01fd;;;$sid)(A;OIIO;FA;;;$sid)"
            $nested=Join-Path $root 'nested'
            $null=[IO.Directory]::CreateDirectory($nested)
            $denied=try { [IO.File]::WriteAllText((Join-Path $nested 'file.txt'),'fixture') } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            $project | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*create $Kind files*$Directory\nested*"
        } finally { Set-LifecycleDacl $attempt "(A;OICI;FA;;;$sid)" }
    }

    It 'projects backup enumeration and only directory access for an empty backup' -Tag BackupAdmission {
        $attempt=Join-Path $fixture.parent 'projection'
        $backup=Join-Path $attempt 'backup'
        $null=[IO.Directory]::CreateDirectory($attempt)
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $project={
            param([object[]] $Files)
            $descriptor=Invoke-TestPrivate Get-ClcSecurityDescriptor @($attempt)
            & (Get-Module Clc.Deployment) {
                param($Path,$Descriptor,$Files)
                Assert-ClcInheritedPayloadAccess $Path $Descriptor $Files -Backup
            } $backup $descriptor $Files
        }
        try {
            Set-LifecycleDacl $attempt "(A;;FA;;;$sid)(A;CIIO;0x1f01f9;;;$sid)"
            & $project @()
            [IO.Directory]::Exists($backup) | Should -BeFalse
            $null=[IO.Directory]::CreateDirectory($backup)
            [IO.Directory]::GetFileSystemEntries($backup) | Should -BeNullOrEmpty
            $denied=try { [IO.File]::WriteAllText((Join-Path $backup 'file.txt'),'fixture') } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            $denied=try { $null=[IO.Directory]::CreateDirectory((Join-Path $backup 'nested')) } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])

            Set-LifecycleDacl $attempt "(A;;FA;;;$sid)(A;CIIO;0x1f01fe;;;$sid)"
            $denied=try { $null=[IO.Directory]::GetFileSystemEntries($backup) } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            { & $project @() } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*enumerate and inspect the backup directory*'$backup'*"

            # The immediate child can list its contents. The grant stops before the nested directory.
            Set-LifecycleDacl $attempt "(A;;FA;;;$sid)(A;CINPIO;0x1;;;$sid)(A;CIIO;0x1f01fe;;;$sid)"
            $nested=[IO.Directory]::CreateDirectory((Join-Path $backup 'nested')).FullName
            [IO.Directory]::GetFileSystemEntries($backup) | Should -BeExactly $nested
            $denied=try { $null=[IO.Directory]::GetFileSystemEntries($nested) } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            { & $project @(@{path='application/nested/file.txt'}) } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*enumerate and inspect the backup directory*backup\nested*'
        } finally { Set-LifecycleDacl $attempt "(A;OICI;FA;;;$sid)" }
    }

    It 'requires Add Subdirectory inside stage and backup only for nested payloads' -Tag StagingAccess,BackupAdmission {
        $deployment=$fixture.layout.deployment
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        try {
            Set-LifecycleDacl $deployment "(A;CI;0x1f01fb;;;$sid)(A;OIIO;FA;;;$sid)(A;CINP;0x4;;;$sid)"
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
            $nested=New-LifecycleRelease $fixture 1 -ExtraPath 'nested/child/test.txt'
            $state=(Get-FileHash $fixture.layout.state).Hash
            { Invoke-ClcIisDeployment @nested } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*create the staging directory*stage\nested*'
            [IO.Directory]::GetDirectories($deployment,'attempt-*') | Should -BeNullOrEmpty
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $state
            $fixture.operations.Count | Should -Be 0
            $flat=New-LifecycleRelease $fixture 2
            $first=Invoke-ClcIisDeployment @flat
            $first.status | Should -BeExactly 'Deployed'
            $attempt=Invoke-TestPrivate Get-ClcAttemptPaths @($fixture.layout,$first.attemptId)
            [IO.Directory]::GetFileSystemEntries($attempt.backup) | Should -BeNullOrEmpty
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForDeployment'
            $upgrade=New-LifecycleRelease $fixture 3
            (Invoke-ClcIisDeployment @upgrade).status | Should -BeExactly 'Deployed'
        } finally { Set-LifecycleDacl $deployment "(A;OICI;FA;;;$sid)" }
    }

    It 'accepts parent-provided Read Attributes in the attempt, nested stage and backup' -Tag AttemptAdmission,StagingAccess,BackupAdmission {
        $parent=$fixture.layout.deployment
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $release=New-LifecycleRelease $fixture 1 -ExtraPath 'static/nested/asset.txt'
        try {
            Set-LifecycleDacl $parent "(A;;FA;;;$sid)(A;CIIO;0x1f017f;;;$sid)(A;OINPIO;FA;;;$sid)(A;OIIO;0x1f017f;;;$sid)"
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
            [IO.File]::Exists($fixture.layout.lock) | Should -BeFalse
            (Invoke-ClcIisDeployment @release).status | Should -BeExactly 'Deployed'
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForDeployment'
            $upgrade=New-LifecycleRelease $fixture 2
            (Invoke-ClcIisDeployment @upgrade).status | Should -BeExactly 'Deployed'
        } finally { Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)" }
    }

    It 'recovers an existing attempt when <Restricted> would inherit insufficient permissions' -Tag AttemptAdmission,StagingAccess -ForEach @(
        @{Restricted='new attempts'},@{Restricted='new staging directories'}
    ) {
        $release=New-LifecycleRelease $fixture 1
        $fixture.health=$false
        { Invoke-ClcIisDeployment @release } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $attempt=Get-UnresolvedAttempt $fixture
        Protect-LifecycleAcl $attempt.root
        $parent=$fixture.layout.deployment
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        try {
            $aces=if ($Restricted -eq 'new attempts') { "(D;CIIO;0x2;;;$sid)(A;OICI;FA;;;$sid)" }
                else { "(A;;FA;;;$sid)(A;CINPIO;FA;;;$sid)(A;CIIO;0x1f01fd;;;$sid)(A;OIIO;FA;;;$sid)" }
            Set-LifecycleDacl $parent $aces
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'retry').status | Should -BeExactly 'RestoredEmpty'
        } finally { Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)" }
    }

    It 'accepts a deployment group grant and blocks a deny on creating attempts' {
        $path=$fixture.layout.deployment
        $directory=[IO.DirectoryInfo]::new($path)
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($directory,'Access')
        $original=$acl.GetSecurityDescriptorBinaryForm()
        try {
            $acl.SetSecurityDescriptorSddlForm('D:P(A;OICI;0x1301bf;;;AU)','Access')
            [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
            $acl.SetSecurityDescriptorSddlForm('D:P(D;;0x4;;;WD)(A;OICI;0x1301bf;;;AU)','Access')
            [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
            $finding=(Test-ClcDeploymentHost @identity).findings[0]
            $finding.code | Should -BeExactly 'Clc.InsufficientAccess'
            $finding.message | Should -BeLike '*deployment account*create deployment records and attempt directories*Deployment*'
            $deploy=New-LifecycleRelease $fixture 1
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.InsufficientAccess*'
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            $fixture.operations.Count | Should -Be 0
        } finally {
            $acl.SetSecurityDescriptorBinaryForm($original,'Access')
            [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
        }
    }

    It 'checks effective Delete and Delete Child before <Operation>' -Tag PublicationAdmission -ForEach @(
        @{Operation='removing a file';Old='retired.txt';IsDirectory=$false;Replace=$false;Delete=$false;DeleteChild=$false},
        @{Operation='removing a directory';Old='retired';IsDirectory=$true;Replace=$false;Delete=$false;DeleteChild=$false},
        @{Operation='replacing a file';Old='retired.txt';IsDirectory=$false;Replace=$true;Delete=$false;DeleteChild=$false},
        @{Operation='removing a file with only object Delete';Old='retired.txt';IsDirectory=$false;Replace=$false;Delete=$true;DeleteChild=$false},
        @{Operation='removing a file with only parent Delete Child';Old='retired.txt';IsDirectory=$false;Replace=$false;Delete=$false;DeleteChild=$true},
        @{Operation='replacing a file with only parent Delete Child';Old='retired.txt';IsDirectory=$false;Replace=$true;Delete=$false;DeleteChild=$true}
    ) {
        $retiringPath=if ($IsDirectory) { "static/$Old/old.txt" } else { "static/$Old" }
        $first=New-LifecycleRelease $fixture 1 -ExtraPath @('static/keep.txt',$retiringPath)
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $root=$fixture.layout.application
        $parent=Join-Path $root 'static'
        $entry=Join-Path $parent $Old
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $parentDeny=if (-not $DeleteChild) { "(D;;0x40;;;$sid)" }
        $entryDeny=if (-not $Delete) { "(D;;0x10000;;;$sid)" }
        try {
            Set-LifecycleDacl $parent "$parentDeny(A;OICI;FA;;;$sid)"
            $inheritance=if ($IsDirectory) { 'OICI' }
            if (-not $IsDirectory) { $entryDeny+="(D;;0x2;;;$sid)" }
            Set-LifecycleDacl $entry "$entryDeny(A;$inheritance;FA;;;$sid)"
            $selected=@('static/keep.txt')
            if ($Replace) { $selected+=$retiringPath }
            $next=New-LifecycleRelease $fixture 2 -ExtraPath $selected
            $live=Get-TestTreeHashes $root
            $fixture.operations.Clear()
            if ($Delete -or $DeleteChild) {
                (Invoke-ClcIisDeployment @next).status | Should -BeExactly 'Deployed'
                (Test-Path -LiteralPath $entry) | Should -Be $Replace
            } else {
                { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*Delete Child*$Old*"
                $fixture.site.State | Should -BeExactly 'Started'
                $fixture.operations.Count | Should -Be 0
                (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
                (Get-TestTreeHashes $root) | Should -BeExactly $live
            }
        } finally {
            if (Test-Path -LiteralPath $entry) { Set-LifecycleDacl $entry "(A;$inheritance;FA;;;$sid)" }
            Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)"
        }
    }

    It 'blocks a first release that would leave an entry recovery could not remove' -Tag PublicationAdmission {
        $root=$fixture.layout.application
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        try {
            Set-LifecycleDacl $root "(D;OICI;0x10040;;;$sid)(A;OICI;FA;;;$sid)"
            $deploy=New-LifecycleRelease $fixture 1 -ExtraPath 'static/new.txt'
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*Delete Child*'
            $fixture.operations.Count | Should -Be 0
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            @([IO.Directory]::GetFileSystemEntries($root)).Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $fixture.layout.deployment -Directory -Filter 'attempt-*').Count | Should -Be 0
        } finally { Set-LifecycleDacl $root "(A;OICI;FA;;;$sid)" }
    }

    It 'keeps recovery to empty retryable when a candidate file cannot be removed' -Tag PublicationAdmission {
        $deploy=New-LifecycleRelease $fixture 1 -ExtraPath 'static/new.txt'
        $fixture.health=$false
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $root=$fixture.layout.application
        $parent=Join-Path $root 'static'
        $entry=Join-Path $parent 'new.txt'
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $attempt=Get-UnresolvedAttempt $fixture
        $marker=Join-Path $attempt.root 'before-recovery.json'
        $live=Get-TestTreeHashes $root
        try {
            Set-LifecycleDacl $parent "(D;;0x40;;;$sid)(A;OICI;FA;;;$sid)"
            Set-LifecycleDacl $entry "(D;;0x10000;;;$sid)(A;;FA;;;$sid)"
            $fixture.operations.Clear()
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture' } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*Delete Child*static\new.txt*'
            $fixture.operations.Count | Should -Be 0
            [IO.File]::Exists($marker) | Should -BeFalse
            (Get-TestTreeHashes $root) | Should -BeExactly $live
            (Invoke-TestPrivate Read-ClcLocalRecord @((Join-Path $attempt.root 'attempt.json'),'attempt')).phase |
                Should -BeExactly 'PreparingRecovery'
        } finally {
            if ([IO.File]::Exists($entry)) { Set-LifecycleDacl $entry "(A;;FA;;;$sid)" }
            Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)"
        }
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredEmpty'
        @([IO.Directory]::GetFileSystemEntries($root)).Count | Should -Be 0
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
    }

    It 'rejects a projected <Kind> with insufficient deployment inventory access' -Tag PublicationAdmission -ForEach @(
        @{Kind='file';Flags='OIIO';Extra='static/new.txt';NewName='new.txt'},
        @{Kind='directory';Flags='CIIO';Extra='static/new/leaf.txt';NewName='new'}
    ) {
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/keep.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $root=$fixture.layout.application
        $parent=Join-Path $root 'static'
        $probe=Join-Path $parent $NewName
        Protect-LifecycleAcl (Join-Path $parent 'keep.txt')
        Set-LifecycleDacl $parent "(A;;FA;;;$sid)(A;$Flags;0x1f01fe;;;$sid)"
        try {
            $ioFailure=if ($Kind -ceq 'file') {
                [IO.File]::WriteAllText($probe,'disposable file')
                try { $null=[IO.File]::ReadAllBytes($probe) } catch { $_.Exception.GetBaseException() }
                finally { [IO.File]::Delete($probe) }
            } else {
                $null=[IO.Directory]::CreateDirectory($probe)
                try { $null=[IO.Directory]::GetFileSystemEntries($probe) } catch { $_.Exception.GetBaseException() }
                finally { [IO.Directory]::Delete($probe) }
            }
            $ioFailure | Should -BeOfType ([UnauthorizedAccessException])
            $live=Get-TestTreeHashes $root
            $fixture.operations.Clear()
            $next=New-LifecycleRelease $fixture 2 -ExtraPath @('static/keep.txt',$Extra)
            { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*static\$NewName*"
            $fixture.site.State | Should -BeExactly 'Started'
            $fixture.operations.Count | Should -Be 0
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            (Get-TestTreeHashes $root) | Should -BeExactly $live
        } finally { Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)" }
    }

    It 'recovers an intact prior release with a reader, read-only content and without Delete access' -Tag PublicationAdmission,ClosurePermissions,ApplicationSharing,RootPublication {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/keep.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        Mock Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -ParameterFilter { $Root -like '*\stage' } {
            throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new('Fixture candidate was rejected.'),'Clc.ConfigurationInvalid','InvalidData',$null)
        }
        $next=New-LifecycleRelease $fixture 2 -ExtraPath 'static/keep.txt'
        { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*'
        $attempt=Get-UnresolvedAttempt $fixture
        $root=$fixture.layout.application
        $parent=Join-Path $root 'static'
        $entry=Join-Path $parent 'keep.txt'
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $live=Get-TestTreeHashes $root
        $attributes=[IO.File]::GetAttributes($entry)
        $fixture.site.State=$fixture.pool.State='Stopped'
        $fixture.manager.WorkerProcesses=@()
        $reader=$null
        try {
            Set-LifecycleDacl $root "(D;;0x2;;;$sid)(A;OICI;FA;;;$sid)"
            Set-LifecycleDacl $parent "(D;;0x40;;;$sid)(A;OICI;FA;;;$sid)"
            Set-LifecycleDacl $entry "(D;;0x10000;;;$sid)(A;;FA;;;$sid)"
            [IO.File]::SetAttributes($entry,$attributes -bor [IO.FileAttributes]::ReadOnly)
            $reader=[IO.File]::Open($entry,'Open','Read','Read')
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
            (Get-TestTreeHashes $root) | Should -BeExactly $live
            ([IO.File]::GetAttributes($entry) -band [IO.FileAttributes]::ReadOnly) | Should -Be ([IO.FileAttributes]::ReadOnly)
        } finally {
            if ($reader) { $reader.Dispose() }
            Set-LifecycleDacl $root "(A;OICI;FA;;;$sid)"
            [IO.File]::SetAttributes($entry,$attributes)
            Set-LifecycleDacl $entry "(A;;FA;;;$sid)"
            Set-LifecycleDacl $parent "(A;OICI;FA;;;$sid)"
        }
    }

    It 'blocks missing backup Add Subdirectory before selecting a flat upgrade over a nested release' -Tag BackupAdmission {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/nested/old.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $next=New-LifecycleRelease $fixture 2
        $layout=$fixture.layout
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $live=Get-TestTreeHashes $layout.application
        $state=(Get-FileHash -LiteralPath $layout.state).Hash
        $attempts=[IO.Directory]::GetDirectories($layout.deployment,'attempt-*')
        $fixture.operations.Clear()
        try {
            Set-LifecycleDacl $layout.deployment "(A;CI;0x1f01fb;;;$sid)(A;OIIO;FA;;;$sid)(A;CINP;0x4;;;$sid)"
            $probe=Join-Path $layout.deployment 'disposable'
            $backup=Join-Path $probe 'backup'
            $null=[IO.Directory]::CreateDirectory($backup)
            $denied=try { $null=[IO.Directory]::CreateDirectory((Join-Path $backup 'static')) } catch { $_.Exception.GetBaseException() }
            $denied | Should -BeOfType ([UnauthorizedAccessException])
            [IO.Directory]::Delete($backup)
            [IO.Directory]::Delete($probe)

            $message='*create the backup directory*backup\static*'
            $result=Test-LifecycleReadOnlyValidation $fixture
            $result.ready | Should -BeFalse
            $result.findings[0].code | Should -BeExactly 'Clc.InsufficientAccess'
            $result.findings[0].message | Should -BeLike $message
            { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage $message
            [IO.Directory]::GetDirectories($layout.deployment,'attempt-*') | Should -Be $attempts
            (Get-FileHash -LiteralPath $layout.state).Hash | Should -BeExactly $state
            $observed=Get-LifecycleState $fixture
            $observed.pending | Should -BeNullOrEmpty
            $observed.highWater.tag | Should -BeExactly $first.ReleaseTag
            (Get-TestTreeHashes $layout.application) | Should -BeExactly $live
            $fixture.operations.Count | Should -Be 0
            $fixture.site.State | Should -BeExactly 'Started'
            $fixture.pool.State | Should -BeExactly 'Started'
        } finally { Set-LifecycleDacl $layout.deployment "(A;OICI;FA;;;$sid)" }
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForDeployment'
        (Invoke-ClcIisDeployment @next).status | Should -BeExactly 'Deployed'
    }

    It 'recovers a nested prior release when a new attempt could not create its backup' -Tag BackupAdmission {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/nested/old.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $live=Get-TestTreeHashes $fixture.layout.application
        $next=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $attempt=Get-UnresolvedAttempt $fixture
        Protect-LifecycleAcl $attempt.root
        $deployment=$fixture.layout.deployment
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        try {
            Set-LifecycleDacl $deployment "(A;CI;0x1f01fb;;;$sid)(A;OIIO;FA;;;$sid)(A;CINP;0x4;;;$sid)"
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
        } finally { Set-LifecycleDacl $deployment "(A;OICI;FA;;;$sid)" }
    }

    It 'detects insufficient backup <Access> after staging and before stopping IIS' -Tag ClosurePermissions,BackupAdmission -ForEach @(
        @{Access='root creation';Deny='(D;;0x4;;;CALLER)'},
        @{Access='file creation and writing';Deny='(D;CIIO;0x2;;;CALLER)'},
        @{Access='directory enumeration';Deny='(D;CIIO;0x1;;;CALLER)'},
        @{Access='file readback';Deny='(D;OIIO;0x1;;;CALLER)'}
    ) {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/nested/old.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $next=New-LifecycleRelease $fixture 2
        $layout=$fixture.layout
        $live=Get-TestTreeHashes $layout.application
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        $fixture.attemptAces=$Deny.Replace('CALLER',$sid)+"(A;OICI;FA;;;$sid)"
        # The stage already exists when the actual Windows grant changes on the attempt.
        Mock Assert-ClcReplacementCapacity -ModuleName Clc.Deployment -ParameterFilter { -not $Recovery } {
            $target=$global:ClcTestLifecycle
            Set-LifecycleDacl (Get-UnresolvedAttempt $target).root $target.attemptAces
        }
        $fixture.operations.Clear()
        try {
            $failure=try { $null=Invoke-ClcIisDeployment @next } catch { $_ }
            $failure.Exception.Message | Should -BeLike '*backup*'
            $code=if ($Access -ceq 'directory enumeration') { '(InsufficientAccess|UnsafePath)' } else { 'InsufficientAccess' }
            $failure.FullyQualifiedErrorId | Should -Match "^Clc\.$code,Stop-ClcError$"
            $fixture.operations.Count | Should -Be 0
            $fixture.site.State | Should -BeExactly 'Started'
            (Get-TestTreeHashes $layout.application) | Should -BeExactly $live
            $attempt=Get-UnresolvedAttempt $fixture
            $backup=Join-Path $attempt.root 'backup'
            $probe=Join-Path $backup 'probe.txt'
            $failure=try {
                switch ($Access) {
                    'root creation' { $null=[IO.Directory]::CreateDirectory($backup) }
                    'file creation and writing' { [IO.File]::WriteAllText($probe,'fixture') }
                    'directory enumeration' { $null=[IO.Directory]::GetFileSystemEntries($backup) }
                    'file readback' {
                        [IO.File]::WriteAllText($probe,'fixture')
                        $null=[IO.File]::ReadAllBytes($probe)
                    }
                }
            } catch { $_.Exception.GetBaseException() }
            $failure | Should -BeOfType ([UnauthorizedAccessException])
        } finally {
            if ((Get-LifecycleState $fixture).pending) {
                Set-LifecycleDacl (Get-UnresolvedAttempt $fixture).root "(A;OICI;FA;;;$sid)"
            }
        }
        $journal=Invoke-TestPrivate Read-ClcLocalRecord @((Join-Path $attempt.root 'attempt.json'),'attempt')
        $journal.phase | Should -BeExactly 'Preparing'
        $journal.backupVerified | Should -BeFalse
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
    }

    It 'allows a retained Read-only directory and blocks an upgrade removing it before shutdown' -Tag DirectoryAttributes {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/nested/old.txt'
        $null=Invoke-ClcIisDeployment @first
        $root=$fixture.layout.application
        $directory=Join-Path $root 'static/nested'
        $attributes=[IO.File]::GetAttributes($directory)
        try {
            [IO.File]::SetAttributes($directory,$attributes -bor [IO.FileAttributes]::ReadOnly)
            $keeps=New-LifecycleRelease $fixture 2 -ExtraPath 'static/nested/new.txt'
            (Invoke-ClcIisDeployment @keeps).status | Should -BeExactly 'Deployed'
            ([IO.File]::GetAttributes($directory) -band [IO.FileAttributes]::ReadOnly) | Should -Be ([IO.FileAttributes]::ReadOnly)
            $removes=New-LifecycleRelease $fixture 3
            $state=(Get-FileHash $fixture.layout.state).Hash
            $tree=Get-TestTreeHashes $root
            $fixture.operations.Clear()
            { Invoke-ClcIisDeployment @removes } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*Clear the Read-only attribute*'$directory'*"
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $state
            (Get-TestTreeHashes $root) | Should -BeExactly $tree
            @([IO.Directory]::GetDirectories($fixture.layout.deployment,'attempt-*')).Count | Should -Be 2
            $fixture.operations.Count | Should -Be 0
        } finally { [IO.File]::SetAttributes($directory,$attributes) }
        (Invoke-ClcIisDeployment @removes).status | Should -BeExactly 'Deployed'
    }

    It 'rejects a read-only file before <Effect> records an attempt' -Tag ClosurePermissions -ForEach @(
        @{Effect='replacement';Keep=$true},
        @{Effect='removal';Keep=$false}
    ) {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'static/locked.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $root=$fixture.layout.application
        $file=Join-Path $root 'static/locked.txt'
        $attributes=[IO.File]::GetAttributes($file)
        $live=Get-TestTreeHashes $root
        $next=if ($Keep) { New-LifecycleRelease $fixture 2 -ExtraPath 'static/locked.txt' } else { New-LifecycleRelease $fixture 2 }
        $fixture.operations.Clear()
        try {
            [IO.File]::SetAttributes($file,$attributes -bor [IO.FileAttributes]::ReadOnly)
            { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*Clear the Read-only attribute*static\locked.txt*'
            $fixture.operations.Count | Should -Be 0
            $fixture.site.State | Should -BeExactly 'Started'
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $fixture.layout.deployment -Directory -Filter 'attempt-*').Count | Should -Be 1
            (Get-TestTreeHashes $root) | Should -BeExactly $live
        } finally { [IO.File]::SetAttributes($file,$attributes) }
    }

    It 'leaves recovery retryable with a read-only entry during <Effect>' -Tag ClosurePermissions,DirectoryAttributes -ForEach @(
        @{Effect='removal';Prior=@('static/prior.txt');Result='RestoredPrevious';Entry='static/locked.txt';Running=$false},
        @{Effect='replacement';Prior=@('static/locked.txt');Result='RestoredPrevious';Entry='static/locked.txt';Running=$false},
        @{Effect='removal to empty';Prior=@();Result='RestoredEmpty';Entry='static/locked.txt';Running=$false},
        @{Effect='directory removal to empty';Prior=@();Result='RestoredEmpty';Entry='static/obsolete';Running=$false},
        @{Effect='running directory removal to empty';Prior=@();Result='RestoredEmpty';Entry='static/obsolete';Running=$true},
        @{Effect='directory removal to previous';Prior=@('static/prior.txt');Result='RestoredPrevious';Entry='static/obsolete';Running=$false},
        @{Effect='running directory removal to previous';Prior=@('static/prior.txt');Result='RestoredPrevious';Entry='static/obsolete';Running=$true}
    ) {
        $root=$fixture.layout.application
        if ($Prior.Count) {
            $first=New-LifecycleRelease $fixture 1 -ExtraPath $Prior
            (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        }
        $previous=Get-TestTreeHashes $root
        $next=New-LifecycleRelease $fixture 2 -ExtraPath @('static/locked.txt','static/obsolete/child.txt')
        $fixture.health=$false
        { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $attempt=Get-UnresolvedAttempt $fixture
        $marker=Join-Path $attempt.root 'before-recovery.json'
        $entryPath=Join-Path $root $Entry
        $journal=Join-Path $attempt.root 'attempt.json'
        $original=[IO.File]::ReadAllText($journal)
        $stateHash=(Get-FileHash $fixture.layout.state).Hash
        if ($Running) { Start-LifecycleIisFixture $fixture }
        $attributes=[IO.File]::GetAttributes($entryPath)
        $live=Get-TestTreeHashes $root
        $fixture.operations.Clear()
        try {
            [IO.File]::SetAttributes($entryPath,$attributes -bor [IO.FileAttributes]::ReadOnly)
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture' } |
                Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*Clear the Read-only attribute*'$entryPath'*"
            $fixture.operations.Count | Should -Be 0
            [IO.File]::Exists($marker) | Should -BeFalse
            $prep=Invoke-TestPrivate Read-ClcLocalRecord @($journal,'attempt')
            $prep.phase | Should -BeExactly 'PreparingRecovery'
            ($prep.deployment | ConvertTo-Json -Compress -Depth 16) | Should -BeExactly $original
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $root) | Should -BeExactly $live
        } finally { [IO.File]::SetAttributes($entryPath,$attributes) }
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly $Result
        (Get-TestTreeHashes $root) | Should -BeExactly $previous
        [IO.File]::ReadAllText($marker) | Should -BeExactly $original
        if ($Prior.Count) { [IO.File]::Exists((Join-Path $attempt.root 'recovery-readiness-commissioned.json')) | Should -BeTrue }
        [IO.Directory]::Exists((Join-Path $root 'static/obsolete')) | Should -BeFalse
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
    }

    It 'publishes and verifies content with parent-provided Read Attributes for the deployment account' -Tag PublicationAdmission,ClosureLifecycle {
        $root=$fixture.layout.application
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        # The runner can list and create entries in directories, read files, and delete both.
        Set-LifecycleDacl $root "(A;;FA;;;$sid)(A;CIIO;0x130007;;;$sid)(A;OIIO;0x130009;;;$sid)"
        try {
            $deploy=New-LifecycleRelease $fixture 1 -ExtraPath 'static/nested/asset.txt'
            (Invoke-ClcIisDeployment @deploy).status | Should -BeExactly 'Deployed'
            (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForDeployment'
        } finally { Set-LifecycleDacl $root "(A;OICI;FA;;;$sid)" }
    }

    It 'publishes on the held handle when the destination DACL prevents reopening for WRITE_DAC' -Tag PublicationAdmission {
        $source=Join-Path $fixture.parent 'source.tmp'
        $destination=Join-Path $fixture.parent 'destination.bin'
        [IO.File]::WriteAllText($source,'new bytes')
        [IO.File]::WriteAllText($destination,'old bytes')
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        Set-LifecycleDacl $destination "(D;;0x40000;;;OW)(A;;FA;;;$sid)"
        $rules=Get-LifecycleFileRules $destination
        $descriptor=Invoke-TestPrivate Get-ClcSecurityDescriptor @($destination)
        [Clc.Foundation.NativePaths]::PublishFile($source,$destination,$descriptor,$true)
        [IO.File]::ReadAllText($destination) | Should -BeExactly 'new bytes'
        (Get-LifecycleFileRules $destination) | Should -Be $rules
        $failure=try { [Clc.Foundation.NativePaths]::PublishFile($destination,$source,$descriptor,$false) }
            catch { $_.Exception.GetBaseException() }
        $failure.NativeErrorCode | Should -Be 5
        [IO.File]::Exists($source) | Should -BeFalse
    }

    It 'checks Change permissions on <Temporary> under the attempt' -Tag PublicationAdmission -ForEach @(
        @{Temporary='replace.tmp';Recovery=$false},
        @{Temporary='restore.tmp';Recovery=$true}
    ) {
        $root=$fixture.layout.application
        $parent=$fixture.layout.deployment
        $deploy=New-LifecycleRelease $fixture 1
        if ($Recovery) {
            (Invoke-ClcIisDeployment @deploy).status | Should -BeExactly 'Deployed'
            $fixture.health=$false
            $next=New-LifecycleRelease $fixture 2
            { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            $fixture.health=$true
            $attempt=Get-UnresolvedAttempt $fixture
            $parent=$attempt.root
        }
        $live=Get-TestTreeHashes $root
        $fixture.operations.Clear()
        Set-LifecycleDacl $parent '(D;OIIO;0x40000;;;OW)(A;OICI;0x1301bf;;;AU)'
        try {
            $probeDirectory=if ($Recovery) { $parent } else { [IO.Directory]::CreateDirectory((Join-Path $parent 'publication-probe')).FullName }
            $probe=Join-Path $probeDirectory 'probe.tmp'
            [IO.File]::WriteAllText($probe,'disposable file')
            $descriptor=Invoke-TestPrivate Get-ClcSecurityDescriptor @($probe)
            $probeFailure=try { [Clc.Foundation.NativePaths]::PublishFile($probe,(Join-Path $probeDirectory 'probe-renamed.tmp'),$descriptor,$false) }
                catch { $_.Exception.GetBaseException() }
            $probeFailure | Should -BeOfType ([ComponentModel.Win32Exception])
            $probeFailure.NativeErrorCode | Should -Be 5
            [IO.File]::Delete($probe)
            if (-not $Recovery) { [IO.Directory]::Delete($probeDirectory) }
            if ($Recovery) {
                { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture' } |
                    Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*change permissions*$Temporary*"
                [IO.File]::Exists((Join-Path $attempt.root 'before-recovery.json')) | Should -BeFalse
            } else {
                { Invoke-ClcIisDeployment @deploy } |
                    Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage "*change permissions*$Temporary*"
                (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
                @(Get-ChildItem -LiteralPath $parent -Directory -Filter 'attempt-*').Count | Should -Be 0
            }
            $fixture.operations.Count | Should -Be 0
            (Get-TestTreeHashes $root) | Should -BeExactly $live
        } finally { Set-LifecycleDacl $parent '(A;OICI;FA;;;AU)' }
        if ($Recovery) {
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
        } else {
            (Invoke-ClcIisDeployment @deploy).status | Should -BeExactly 'Deployed'
        }
    }

    It 'checks staged ANCM configuration before stopping IIS with <Policy>' -Tag CommissioningPreflight -ForEach @(
        @{Policy='a section lock and a normal publish';Lock='section';Except='';Declaration='';Conflict='section'},
        @{Policy='a section lock and an empty declaration';Lock='section';Except='';Declaration='empty';Conflict='section'},
        @{Policy='a section lock and an inherited section';Lock='section';Except='';Declaration='omit';Conflict=''},
        @{Policy='an unlocked section and a normal publish';Lock='';Except='';Declaration='';Conflict=''},
        @{Policy='a locked different timeout';Lock='shutdownTimeLimit';Except='';Declaration='shutdownTimeLimit="90"';Conflict='shutdownTimeLimit'},
        @{Policy='a locked identical timeout';Lock='startupTimeLimit, shutdownTimeLimit';Except='';Declaration='shutdownTimeLimit="60"';Conflict='shutdownTimeLimit'},
        @{Policy='a wildcard lock and a normal publish';Lock='*';Except='';Declaration='';Conflict='processPath'},
        @{Policy='a named lock on the identical hosting model';Lock='hostingModel';Except='';Declaration='';Conflict='hostingModel'},
        @{Policy='a timeout locked by an exception list';Lock='';Except='processPath, arguments, hostingModel, stdoutLogEnabled';Declaration='shutdownTimeLimit="60"';Conflict='shutdownTimeLimit'},
        @{Policy='a process path locked by an exception list';Lock='';Except='arguments, hostingModel, stdoutLogEnabled, shutdownTimeLimit';Declaration='';Conflict='processPath'},
        @{Policy='an exception list allowing all explicit attributes';Lock='';Except='processPath, arguments, hostingModel, stdoutLogEnabled, shutdownTimeLimit';Declaration='shutdownTimeLimit="60"';Conflict=''},
        @{Policy='a locked ANCM include';Lock='shutdownTimeLimit';Except='';Declaration='configSource="ancm.config"';Conflict='configSource'},
        @{Policy='a locked inherited timeout';Lock='shutdownTimeLimit';Except='';Declaration='';Conflict=''},
        @{Policy='an unlocked explicit timeout';Lock='startupTimeLimit';Except='';Declaration='shutdownTimeLimit="90"';Conflict=''}
    ) {
        $published=Get-TestWebConfig
        $inherited=$published -creplace '<aspNetCore [^>]+ />',''
        $first=New-LifecycleRelease $fixture 1 -WebConfig $(if ($Lock -ceq 'section') { $inherited })
        $null=Invoke-ClcIisDeployment @first
        $fixture.operations.Clear()
        $before=Get-TestTreeHashes $fixture.layout.application
        $fixture.ancm.shutdownTimeLimit=60
        if ($Lock -ceq 'section') { $fixture.ancm.OverrideModeEffective='Deny' }
        else { $fixture.ancm.lockAttributes=$Lock }
        $fixture.ancm.lockAllAttributesExcept=$Except
        $webConfig=$published
        if ($Declaration -ceq 'omit') { $webConfig=$inherited }
        elseif ($Declaration -ceq 'empty') { $webConfig=$webConfig -creplace '<aspNetCore [^>]+ />','<aspNetCore />' }
        elseif ($Declaration -clike 'configSource=*') { $webConfig=$webConfig -creplace '<aspNetCore [^>]+ />',"<aspNetCore $Declaration />" }
        elseif ($Declaration) { $webConfig=$webConfig.Replace('<aspNetCore ',"<aspNetCore $Declaration ") }
        $upgrade=New-LifecycleRelease $fixture 2 -WebConfig $webConfig

        if ($Conflict) {
            Mock Set-ClcApplicationFiles -ModuleName Clc.Deployment {}
            $message=if ($Conflict -ceq 'section') { '*locks the entire ANCM section*Remove the aspNetCore declaration*' }
                elseif ($Conflict -ceq 'configSource') { '*declare its ANCM configuration inline*Remove configSource*' }
                else { "*site-locked ANCM attribute '$Conflict'*" }
            { Invoke-ClcIisDeployment @upgrade } |
                Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage $message
            Should -Invoke Set-ClcApplicationFiles -ModuleName Clc.Deployment -Times 0 -Exactly
            $fixture.operations.Count | Should -Be 0
            $fixture.site.State | Should -BeExactly 'Started'
            $fixture.pool.State | Should -BeExactly 'Started'
            $fixture.manager.WorkerProcesses.Count | Should -Be 1
            $fixture.site.ServerAutoStart | Should -BeTrue
            $fixture.pool.AutoStart | Should -BeTrue
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $before
            $state=Get-LifecycleState $fixture
            $state.current.release.tag | Should -BeExactly $first.ReleaseTag
            $state.pending.tag | Should -BeExactly $upgrade.ReleaseTag
            $attempt=Get-UnresolvedAttempt $fixture
            $journal=Get-Content -Raw -LiteralPath (Join-Path $attempt.root 'attempt.json') | ConvertFrom-Json
            $journal.phase | Should -BeExactly 'Preparing'
            $journal.errorCode | Should -BeExactly 'Clc.IisSettings'
            [IO.File]::ReadAllText((Join-Path $attempt.root 'stage\web.config')) | Should -BeExactly $webConfig
        } else {
            (Invoke-ClcIisDeployment @upgrade).status | Should -BeExactly 'Deployed'
            [IO.File]::ReadAllText((Join-Path $fixture.layout.application 'web.config')) | Should -BeExactly $webConfig
        }
        (Get-FileHash $upgrade.ArchivePath).Hash.ToLowerInvariant() | Should -BeExactly $upgrade.ExpectedSha256
    }

    It 'rejects a prior release with ANCM configSource before committing recovery' -Tag CommissioningPreflight {
        $webConfig=(Get-TestWebConfig) -creplace '<aspNetCore [^>]+ />','<aspNetCore configSource="ancm.config" />'
        $first=New-LifecycleRelease $fixture 1 -WebConfig $webConfig -ExtraPath 'ancm.config'
        $null=Invoke-ClcIisDeployment @first
        $upgrade=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $fixture.operations.Clear()
        $fixture.ancm.lockAllAttributesExcept='stdoutLogEnabled'
        $attempt=Get-UnresolvedAttempt $fixture
        $commitment=Join-Path $attempt.root 'before-recovery.json'
        [IO.File]::ReadAllText((Join-Path $attempt.root 'backup/web.config')) | Should -BeExactly $webConfig
        $live=Get-TestTreeHashes $fixture.layout.application
        $stateHash=(Get-FileHash $fixture.layout.state).Hash

        Mock Set-ClcApplicationFiles -ModuleName Clc.Deployment {}
        { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'incident-123' } |
            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*declare its ANCM configuration inline*Remove configSource*'
        Should -Invoke Set-ClcApplicationFiles -ModuleName Clc.Deployment -Times 0 -Exactly
        $fixture.operations.Count | Should -Be 0
        [IO.File]::Exists($commitment) | Should -BeFalse
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
        (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
        $journal=Get-Content -Raw -LiteralPath (Join-Path $attempt.root 'attempt.json') | ConvertFrom-Json
        $journal.phase | Should -BeExactly 'PreparingRecovery'
        $journal.errorCode | Should -BeExactly 'Clc.IisSettings'
    }

    It 'blocks an unsafe key file before the validator or IIS runs' {
        [IO.File]::WriteAllText((Join-Path $fixture.layout.keys 'key.xml:extra'),'fixture')
        $finding=(Test-ClcDeploymentHost @identity).findings
        $finding.code | Should -Contain 'Clc.UnsafePath'
        $finding.message | Should -BeLike '*alternate data streams*'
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

    It 'keeps recovery evidence consistent across the <Fault> boundary' -Tag Transaction -ForEach @(
        @{Fault='directory'},@{Fault='journal'},@{Fault='manifest'},@{Fault='before publish'},
        @{Fault='during publish'},@{Fault='published then threw'},@{Fault='after publish'}
    ) {
        $deploy=New-LifecycleRelease $fixture 1
        $fixture.fault=$Fault
        $original=(Get-FileHash $fixture.layout.state).Hash
        Mock New-ClcDeploymentDirectory -ModuleName Clc.Deployment -ParameterFilter {
            $global:ClcTestLifecycle.fault -eq 'directory' -and $Path -like '*\attempt-*'
        } { throw 'injected directory failure' }
        Mock Write-ClcLocalBytes -ModuleName Clc.Deployment -ParameterFilter {
            ($global:ClcTestLifecycle.fault -eq 'journal' -and $Path -like '*\attempt.json') -or
            ($global:ClcTestLifecycle.fault -eq 'manifest' -and $Path -like '*\manifest.json') -or
            ($global:ClcTestLifecycle.fault -eq 'before publish' -and $Path -eq $global:ClcTestLifecycle.layout.state)
        } { throw 'injected write failure' }
        Mock Write-ClcLocalBytes -ModuleName Clc.Deployment -ParameterFilter {
            $global:ClcTestLifecycle.fault -eq 'published then threw' -and $Path -eq $global:ClcTestLifecycle.layout.state
        } {
            $temp=$Path+'.published'
            [IO.File]::WriteAllBytes($temp,$Bytes)
            [IO.File]::Move($temp,$Path,$true)
            throw 'injected post-rename failure'
        }
        Mock Expand-ClcApplication -ModuleName Clc.Deployment -ParameterFilter {
            $global:ClcTestLifecycle.fault -eq 'after publish'
        } { throw 'injected interruption before extraction' }

        $reader=if ($Fault -ceq 'during publish') { [IO.File]::Open($fixture.layout.state,'Open','Read','Read') }
        try {
            $code=if ($reader) { 'Clc.InsufficientAccess*' } else { 'Clc.OperationFailed*' }
            { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId $code
        }
        finally { if ($null -ne $reader) { $reader.Dispose() } }
        $fixture.operations.Count | Should -Be 0
        Should -Invoke Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -Times 0 -Exactly
        $fixture.fault=''
        $state=Get-LifecycleState $fixture
        if ($Fault -in @('published then threw','after publish')) {
            $attempt=Get-UnresolvedAttempt $fixture
            $state.highWater.attemptId | Should -BeExactly $attempt.id
            $journal=Get-Content (Join-Path $attempt.root 'attempt.json') -Raw | ConvertFrom-Json
            $journal.phase | Should -BeExactly 'Preparing'
            $journal.errorCode | Should -BeExactly 'Clc.OperationFailed'
            $journal.release.attemptId | Should -BeExactly $attempt.id
            (Get-FileHash (Join-Path $attempt.root 'manifest.json')).Hash.ToLowerInvariant() | Should -BeExactly $state.pending.manifestSha256
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'preparing').status | Should -Be 'RestoredEmpty'
            (Get-LifecycleState $fixture).highWater.attemptId | Should -BeExactly $attempt.id
        } else {
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $original
            (Invoke-ClcIisDeployment @deploy).status | Should -Be 'Deployed'
        }
    }

    It 'preserves the commissioned site when the final <Operation> state rename reports an error' -Tag Transaction -ForEach @(
        @{Operation='deploy'},@{Operation='restore'}
    ) {
        $deploy=New-LifecycleRelease $fixture 1
        $null=Invoke-ClcIisDeployment @deploy
        $upgrade=New-LifecycleRelease $fixture 2
        if ($Operation -eq 'restore') {
            $fixture.health=$false
            { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            $attempt=Get-UnresolvedAttempt $fixture
            $fixture.health=$true
        }
        Mock Write-ClcLocalBytes -ModuleName Clc.Deployment -ParameterFilter {
            $Path -eq $global:ClcTestLifecycle.layout.state -and
                $null -eq ([Text.Encoding]::UTF8.GetString($Bytes) | ConvertFrom-Json).pending
        } {
            $temp=$Path+'.published'
            [IO.File]::WriteAllBytes($temp,$Bytes)
            [IO.File]::Move($temp,$Path,$true)
            throw 'injected post-rename failure'
        }
        if ($Operation -eq 'deploy') {
            { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.OperationFailed*'
            $expected=$upgrade.ReleaseTag
        } else {
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'final-state' } | Should -Throw -ErrorId 'Clc.OperationFailed*'
            $expected=$deploy.ReleaseTag
        }
        $state=Get-LifecycleState $fixture
        $state.pending | Should -BeNullOrEmpty
        $state.current.release.tag | Should -BeExactly $expected
        $fixture.site.State | Should -Be 'Started'
        $fixture.pool.AutoStart | Should -BeTrue
        $fixture.site.ServerAutoStart | Should -BeTrue
    }

    It 'stops IIS and preserves the journal when final <Operation> state is unreadable after a <Boundary> failure' -Tag Transaction -ForEach @(
        @{Operation='deploy';Boundary='pre-rename'},@{Operation='restore';Boundary='pre-rename'},
        @{Operation='deploy';Boundary='post-rename'},@{Operation='restore';Boundary='post-rename'}
    ) {
        $deploy=New-LifecycleRelease $fixture 1
        $null=Invoke-ClcIisDeployment @deploy
        $upgrade=New-LifecycleRelease $fixture 2
        if ($Operation -eq 'restore') {
            $fixture.health=$false
            { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
            $attempt=Get-UnresolvedAttempt $fixture
            $fixture.health=$true
        }
        $fixture.publish=$Boundary -eq 'post-rename'
        $fixture.heldState=$null
        Mock Write-ClcLocalBytes -ModuleName Clc.Deployment -ParameterFilter {
            $Path -eq $global:ClcTestLifecycle.layout.state -and
                $null -eq ([Text.Encoding]::UTF8.GetString($Bytes) | ConvertFrom-Json).pending
        } {
            $target=$global:ClcTestLifecycle
            $pending=(Get-Content $Path -Raw | ConvertFrom-Json).pending
            $target.journal=Join-Path $target.layout.deployment "attempt-$($pending.attemptId)\attempt.json"
            $target.journalHash=(Get-FileHash $target.journal).Hash
            if ($target.publish) {
                [IO.File]::WriteAllBytes($Path+'.published',$Bytes)
                [IO.File]::Move($Path+'.published',$Path,$true)
            }
            $target.heldState=[IO.File]::Open($Path,'Open','Read','None')
            throw 'injected publication error with unreadable state'
        }
        try {
            if ($Operation -eq 'restore') {
                { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'final-state' } | Should -Throw -ErrorId 'Clc.InvalidState*'
            } else {
                { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.InvalidState*'
            }
        } finally { if ($fixture.heldState) { $fixture.heldState.Dispose() } }
        (Get-FileHash $fixture.journal).Hash | Should -BeExactly $fixture.journalHash
        $state=Get-LifecycleState $fixture
        if ($fixture.publish) { $state.pending | Should -BeNullOrEmpty }
        else { $state.pending.tag | Should -BeExactly $upgrade.ReleaseTag }
        $fixture.site.State | Should -Be 'Stopped'
        $fixture.pool.State | Should -Be 'Stopped'
        $fixture.manager.WorkerProcesses.Count | Should -Be 0
        $fixture.site.ServerAutoStart | Should -BeFalse
        $fixture.pool.AutoStart | Should -BeFalse
    }

    It 'admits first-install payloads through exactly the future backup boundary' -Tag Transaction {
        $paths=Invoke-TestPrivate Get-ClcAttemptPaths @($fixture.layout,[guid]::NewGuid().ToString('D'))
        $leaf='x'*(239-$paths.backup.Length)
        (Join-Path $paths.backup $leaf).Length | Should -Be 240
        (Join-Path $paths.stage ($leaf+'x')).Length | Should -Be 240
        $original=(Get-FileHash $fixture.layout.state).Hash
        $tooLong=New-LifecycleRelease $fixture 1 -ExtraPath ($leaf+'x')
        { Invoke-ClcIisDeployment @tooLong } | Should -Throw -ErrorId 'Clc.UnsafePath*'
        (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $original
        $fixture.operations.Count | Should -Be 0
        $fits=New-LifecycleRelease $fixture 1 -ExtraPath $leaf
        $null=Invoke-ClcIisDeployment @fits
        $upgrade=New-LifecycleRelease $fixture 2
        $result=Invoke-ClcIisDeployment @upgrade
        (Get-Item -LiteralPath (Join-Path $result.retainedPath "backup\$leaf")).Length | Should -Be 4096
    }

    It 'rejects insufficient <Phase> space with <Unit> byte allocation units before an IIS change' -Tag Transaction -ForEach @(
        @{Phase='staging';Unit=4096L},@{Phase='replacement';Unit=4096L},
        @{Phase='staging';Unit=65536L},@{Phase='replacement';Unit=65536L}
    ) {
        $first=New-LifecycleRelease $fixture 1
        $null=Invoke-ClcIisDeployment @first
        $second=New-LifecycleRelease $fixture 2
        $original=(Get-FileHash $fixture.layout.state).Hash
        $fixture.operations.Clear()
        $fixture.unit=$Unit
        $fixture.lowSpace=if ($Unit -eq 65536) { 16MB+128KB } else { 16MB }
        $fixture.lowStage=$Phase -eq 'staging'
        Mock Get-ClcVolumeCapacity -ModuleName Clc.Deployment {
            $low=$global:ClcTestLifecycle.lowStage -or $Path -eq $global:ClcTestLifecycle.layout.application
            @{id='disk';root='C:\';allocationUnit=$global:ClcTestLifecycle.unit;available=$(if ($low) { $global:ClcTestLifecycle.lowSpace } else { 1GB })}
        }
        { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
        $fixture.operations.Count | Should -Be 0
        $fixture.site.State | Should -Be 'Started'
        $fixture.site.ServerAutoStart | Should -BeTrue
        if ($Phase -eq 'staging') {
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $original
        } else {
            $attempt=Get-UnresolvedAttempt $fixture
            (Get-Content (Join-Path $attempt.root 'attempt.json') -Raw | ConvertFrom-Json).phase | Should -Be 'Preparing'
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'capacity').status | Should -Be 'RestoredPrevious'
        }
    }

    It 'rounds each of 1024 small payloads separately on a 64 KiB volume' -Tag Transaction {
        $previous=@(@{path='application/previous';length=8192L})
        $candidate=@(foreach ($i in 1..1024) { @{path="application/file-$i";length=8192L} })
        $fixture.unit=4KB
        Mock Get-ClcVolumeCapacity -ModuleName Clc.Deployment {
            @{id='disk';root='C:\';allocationUnit=$global:ClcTestLifecycle.unit;available=32MB}
        }
        $check={ Invoke-TestPrivate Assert-ClcReplacementCapacity @($fixture.layout,$previous,$candidate) }
        & $check
        # 8 MiB of logical data needs 64 MiB of clusters before metadata.
        $fixture.unit=64KB
        { & $check } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
    }

    It 'charges backup, both work files and live installation and restore space to their destination volumes' -Tag Transaction {
        $previous=@(@{path='application/old';length=65537L})
        $candidate=@(@{path='application/new';length=8192L})
        # Work: 76 KiB backup + 72 and 12 KiB temps. Live: 196 and 132 KiB trees.
        $fixture.workSpace=@{id='work';root='W:\';allocationUnit=4KB;available=16MB+160KB}
        $fixture.liveSpace=@{id='live';root='L:\';allocationUnit=64KB;available=16MB+328KB}
        Mock Get-ClcVolumeCapacity -ModuleName Clc.Deployment {
            if ($Path -eq $global:ClcTestLifecycle.layout.deployment) { return $global:ClcTestLifecycle.workSpace.Clone() }
            return $global:ClcTestLifecycle.liveSpace.Clone()
        }
        $check={ Invoke-TestPrivate Assert-ClcReplacementCapacity @($fixture.layout,$previous,$candidate) }
        & $check
        $fixture.workSpace.available--
        { & $check } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
        $fixture.workSpace.available=1GB
        $fixture.liveSpace.available--
        { & $check } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
        $fixture.liveSpace.id='work'
        $fixture.liveSpace.allocationUnit=4KB
        $fixture.liveSpace.available=16MB+252KB-1
        { & $check } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
        $fixture.liveSpace.available++
        & $check
    }

    It 'rejects a recovery allocation requirement beyond signed 64-bit space' -Tag Transaction {
        Mock Get-ClcVolumeCapacity -ModuleName Clc.Deployment {
            @{id='disk';root='C:\';allocationUnit=[long]::MaxValue;available=[long]::MaxValue}
        }
        { & (Get-Module Clc.Deployment) { param($layout)
            Assert-ClcReplacementCapacity $layout @(@{path='application/old';length=1L}) -Recovery
        } $fixture.layout } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
    }

    It 'recovers a mixed live tree above the single-release <Limit> limit' -Tag Transaction -ForEach @(
        @{Limit='Entries'},@{Limit='Expanded'}
    ) {
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'prior\old.bin'
        $null=Invoke-ClcIisDeployment @first
        $previous=Get-TestTreeHashes $fixture.layout.application
        $second=New-LifecycleRelease $fixture 2 -ExtraPath 'next\new.bin'
        $fixture.interrupt=$true
        Mock Assert-ClcPayloadUnchanged -ModuleName Clc.Deployment -ParameterFilter {
            $global:ClcTestLifecycle.interrupt -and $Path -like '*\prior\old.bin'
        } { throw 'injected interruption before old-file removal' }
        { Invoke-ClcIisDeployment @second } | Should -Throw -ErrorId 'Clc.OperationFailed*'
        $fixture.interrupt=$false
        $attempt=Get-UnresolvedAttempt $fixture
        $module=Get-Module Clc.Deployment
        $limits=& $module { $script:ClcLimits }
        $original=$limits[$Limit]
        try {
            # Each verified tree has six entries and fewer than 5 KiB of payload.
            $limits[$Limit]=if ($Limit -eq 'Entries') { 6L } else { 5120L }
            $prior=(Get-ChildItem $fixture.layout.deployment -Directory | Where-Object FullName -ne $attempt.root)
            $priorFiles=(Get-Content (Join-Path $prior.FullName 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable).files
            $candidate=(Get-Content (Join-Path $attempt.root 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable).files
            $mixed=@($candidate)+@($priorFiles | Where-Object path -eq 'application/prior/old.bin')
            { Invoke-TestPrivate Get-ClcTreeInventory @($fixture.layout.application,$mixed) } | Should -Throw -ErrorId 'Clc.ContentDrift*'

            $fixture.operations.Clear()
            $liveFile=Join-Path $fixture.layout.application 'next\new.bin'
            $bytes=[IO.File]::ReadAllBytes($liveFile)
            [IO.File]::WriteAllBytes($liveFile,[byte[]]::new($bytes.Length))
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'mixed' } | Should -Throw -ErrorId 'Clc.ContentDrift*'
            [IO.File]::WriteAllBytes($liveFile,$bytes)
            $unknown=Join-Path $fixture.layout.application 'unknown'
            [IO.File]::WriteAllText($unknown,'')
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'mixed' } | Should -Throw -ErrorId 'Clc.ContentDrift*'
            [IO.File]::Delete($unknown)
            $null=[IO.Directory]::CreateDirectory($unknown)
            { Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'mixed' } | Should -Throw -ErrorId 'Clc.ContentDrift*'
            [IO.Directory]::Delete($unknown)
            $fixture.operations.Count | Should -Be 0
            (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'mixed').status | Should -Be 'RestoredPrevious'
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
        } finally { $limits[$Limit]=$original }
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

    It 'retains wrong-environment readiness outcomes and restores an empty first installation' -Tag EnvironmentTiming {
        Set-LifecycleEnvironmentMocks $fixture
        Mock Start-Sleep -ModuleName Clc.Deployment -ParameterFilter { $Milliseconds -eq 2000 } {}
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            # Let startup save the retry diagnostics, then fail commissioned readiness to exercise empty recovery.
            if ($global:ClcTestLifecycle.site.ServerAutoStart -or $Round -gt 1) {
                throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new('Synthetic readiness failure.'),'Clc.ReadinessFailed','InvalidData',$null)
            }
            $body=$global:ClcTestLifecycle.responses['v1-0-0-dev-1'].Clone()
            if ($Round -eq 0) { @{Accepted=$false;Status='Timeout'} }
            else { @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))} }
            $body.runtimeEnvironment='Production'
            @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))}
        }
        $deploy=New-LifecycleRelease $fixture 1 -WebConfig (Get-LifecycleStagingArgumentWebConfig)
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter { $Round -eq 1 }
        $failed=Get-UnresolvedAttempt $fixture
        $report=Get-Content (Join-Path $failed.root 'deployment-readiness-startup.json') -Raw | ConvertFrom-Json
        $report.counts.verified | Should -Be 1
        $report.counts.failures.IdentityMismatch | Should -Be 1
        $report.endpoints.'https://alias.invalid/health/ready' | Should -Be 'Verified'
        $report.endpoints.'https://probe.invalid/health/ready' | Should -Be 'IdentityMismatch'
        $fixture.operations.Clear()
        $restored=Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'wrong-environment'
        $restored.status | Should -BeExactly 'RestoredEmpty'
        $restored.workerCount | Should -Be 0
        $restored.siteState | Should -BeExactly 'Stopped'
        $restored.poolState | Should -BeExactly 'Stopped'
        $restored.readiness | Should -BeNullOrEmpty
        $fixture.operations | Should -Not -Contain 'StartPool'
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $fixture.layout.application -Force).Count | Should -Be 0
    }

    It 'blocks a clear mismatch on the verified intact prior release before recovery commits' -Tag EnvironmentTiming {
        Set-LifecycleEnvironmentMocks $fixture
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Staging'
        $first=New-LifecycleRelease $fixture 1
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Production'
        $validation=Test-LifecycleReadOnlyValidation $fixture
        $validation.ready | Should -BeFalse
        $validation.findings[0].code | Should -BeExactly 'Clc.IisEnvironment'
        $validation.findings[0].message | Should -BeLike "*DOTNET_ENVIRONMENT*machine environment*specifies 'Production'*"

        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Staging'
        Mock Invoke-ClcApplicationValidation -ModuleName Clc.Deployment -ParameterFilter { $Attempt.phase -ceq 'Preparing' } {
            throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new('Fixture rejected the candidate configuration.'),'Clc.ConfigurationInvalid','InvalidData',$null)
        }
        $upgrade=New-LifecycleRelease $fixture 2
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*'
        $failed=Get-UnresolvedAttempt $fixture
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Production'
        $fixture.operations.Clear()
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'environment-drift' } |
            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage "*DOTNET_ENVIRONMENT*machine environment*specifies 'Production'*"
        [IO.File]::Exists((Join-Path $failed.root 'before-recovery.json')) | Should -BeFalse
        $fixture.operations.Count | Should -Be 0
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Staging'
        (Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'environment-corrected').status | Should -BeExactly 'RestoredPrevious'
    }

    It 'keeps file-changing recovery retryable with a mismatch and <Configuration>' -Tag EnvironmentTiming,RecoveryPreflight -ForEach @(
        @{Configuration='an inline ANCM section';Locked=$false;AddUnrelatedVariable=$false},
        @{Configuration='an inherited locked ANCM section';Locked=$true;AddUnrelatedVariable=$false},
        @{Configuration='an unrelated inline variable';Locked=$false;AddUnrelatedVariable=$true},
        @{Configuration='a backup that overrides site startup arguments';Locked=$false;AddUnrelatedVariable=$false},
        @{Configuration='an omitted unlocked ANCM section';Locked=$false;AddUnrelatedVariable=$false},
        @{Configuration='a location without a path';Locked=$false;AddUnrelatedVariable=$false},
        @{Configuration='a location with an empty path';Locked=$false;AddUnrelatedVariable=$false},
        @{Configuration='an unrelated child URL location';Locked=$false;AddUnrelatedVariable=$false}
    ) {
        Set-LifecycleEnvironmentMocks $fixture
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Staging'
        $webConfig=Get-TestWebConfig
        if ($Locked -or $Configuration -ceq 'an omitted unlocked ANCM section') {
            if ($Locked) { $fixture.ancm.OverrideModeEffective='Deny' }
            $fixture.ancm['processPath']='dotnet'
            $fixture.ancm['arguments']='.\Probe.dll'
            $webConfig=$webConfig -creplace '<aspNetCore [^>]+ />',''
        } elseif ($AddUnrelatedVariable) {
            $variables='<environmentVariables><environmentVariable name="DOTNET_NOLOGO" value="1" /></environmentVariables>'
            $webConfig=$webConfig.Replace('hostingModel="inprocess" />',('hostingModel="inprocess">'+$variables+'</aspNetCore>'))
        } elseif ($Configuration -ceq 'a backup that overrides site startup arguments') {
            $fixture.ancm['processPath']='dotnet'
            $fixture.ancm['arguments']='.\Probe.dll --environment Staging'
        } elseif ($Configuration -ceq 'a location without a path') {
            $webConfig=$webConfig.Replace(' path="."','')
        } elseif ($Configuration -ceq 'a location with an empty path') {
            $webConfig=$webConfig.Replace(' path="."',' path=""')
        } elseif ($Configuration -ceq 'an unrelated child URL location') {
            $webConfig=$webConfig.Replace('</configuration>',"$childLocation</configuration>")
        }
        $first=New-LifecycleRelease $fixture 1 -WebConfig $webConfig
        $installed=Invoke-ClcIisDeployment @first
        $installed.status | Should -BeExactly 'Deployed'
        $prior=Get-TestTreeHashes $fixture.layout.application

        $upgrade=New-LifecycleRelease $fixture 2 -WebConfig $webConfig
        $fixture.health=$false
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $failed=Get-UnresolvedAttempt $fixture
        $backup=Join-Path $failed.root 'backup'
        $journal=Join-Path $failed.root 'attempt.json'
        $marker=Join-Path $failed.root 'before-recovery.json'
        $before=Invoke-TestPrivate Read-ClcLocalRecord @($journal,'attempt')
        $before.phase | Should -BeExactly 'Checking'
        $before.backupVerified | Should -BeTrue
        (Get-TestTreeHashes $backup) | Should -BeExactly $prior
        $live=Get-TestTreeHashes $fixture.layout.application

        $fixture.health=$true
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Production'
        $fixture.operations.Clear()
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'environment-drift' } |
            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage "*DOTNET_ENVIRONMENT*machine environment*specifies 'Production'*"
        [IO.File]::Exists($marker) | Should -BeFalse
        (Get-LifecycleState $fixture).pending.attemptId | Should -BeExactly $failed.id
        $prepared=Invoke-TestPrivate Read-ClcLocalRecord @($journal,'attempt')
        $prepared.phase | Should -BeExactly 'PreparingRecovery'
        $prepared.errorCode | Should -BeExactly 'Clc.IisSettings'
        (Get-TestTreeHashes $backup) | Should -BeExactly $prior
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
        $fixture.operations | Should -BeNullOrEmpty

        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Staging'
        $restored=Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'environment-corrected'
        $restored.status | Should -BeExactly 'RestoredPrevious'
        $restored.attemptId | Should -BeExactly $failed.id
        $restored.releaseId | Should -BeExactly $installed.releaseId
        $restored.readiness.verified | Should -Be 1
        $state=Get-LifecycleState $fixture
        $state.current.environment | Should -BeExactly 'Staging'
        $state.pending | Should -BeNullOrEmpty
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $prior
    }

    It 'uses exact readiness when the verified backup has startup arguments' -Tag EnvironmentTiming,RecoveryPreflight {
        Set-LifecycleEnvironmentMocks $fixture
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Staging'
        $first=New-LifecycleRelease $fixture 1 -WebConfig (Get-LifecycleStagingArgumentWebConfig)
        $installed=Invoke-ClcIisDeployment @first
        $prior=Get-TestTreeHashes $fixture.layout.application

        $upgrade=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $failed=Get-UnresolvedAttempt $fixture
        $fixture.health=$true
        $fixture.machineEnvironment['DOTNET_ENVIRONMENT']='Production'

        $restored=Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'restore-application-arguments'
        $restored.status | Should -BeExactly 'RestoredPrevious'
        $restored.releaseId | Should -BeExactly $installed.releaseId
        $restored.readiness.verified | Should -Be 1
        $state=Get-LifecycleState $fixture
        $state.current.environment | Should -BeExactly 'Staging'
        $state.pending | Should -BeNullOrEmpty
        (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $prior
    }

    It 'blocks an invalid secondary before recording deployment intent' {
        $fixture.site.Bindings[1].CertificateHash=$null
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.HostNotReady*'
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        $fixture.operations.Count | Should -Be 0
    }
    It 'checks deployment access when recovery might recreate the deepest retiring directory' -Tag PublicationPermissions {
        $sid=$fixture.callerSid
        $first=New-LifecycleRelease $fixture 1 -ExtraPath 'retiring/nested/old.txt'
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $parent=Join-Path $fixture.layout.application 'retiring'
        Protect-LifecycleAcl (Join-Path $parent 'nested')
        Set-LifecycleDacl $parent "(D;OIIO;0x1;;;$sid)(A;OICI;FA;;;$sid)"
        $fixture.operations.Clear()

        $next=New-LifecycleRelease $fixture 2
        { Invoke-ClcIisDeployment @next } |
            Should -Throw -ErrorId 'Clc.InsufficientAccess*' -ExpectedMessage '*previous release*retiring\nested\old.txt*'
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        $fixture.operations.Count | Should -Be 0
        [IO.File]::Exists((Join-Path $parent 'nested/old.txt')) | Should -BeTrue
    }

    It 'uses refreshed wildcard addresses at startup and commissioning' {
        $fixture.probedStartup=$false
        Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            if ($fixture.probedStartup) { [ipaddress]'127.0.0.3' }
            elseif ($fixture.operations -contains 'StopPool') { [ipaddress]'127.0.0.2' }
            else { [ipaddress]::Loopback }
        }
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            $fixture=$global:ClcTestLifecycle
            $expected=if ($fixture.probedStartup) { [ipaddress]'127.0.0.3' } else { [ipaddress]'127.0.0.2' }
            $body=$fixture.responses['v1-0-0-dev-1']
            foreach ($addresses in $Endpoints.Values) {
                if ($addresses.Count -ne 1 -or -not $addresses[0].Equals($expected)) { throw 'Expected the refreshed wildcard address.' }
                @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))}
            }
            $fixture.probedStartup=$true
        }
        $deploy=New-LifecycleRelease $fixture 1
        (Invoke-ClcIisDeployment @deploy).readiness.verified | Should -Be 2
        Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 2 -Exactly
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
        $fixture.site.ServerAutoStart | Should -BeFalse
    }

    It 'honors <Source> Read Attributes on the existing deployment lock' -Tag ClosurePermissions -ForEach @(
        @{Source='explicit';Mask='0x1f01ff'},
        @{Source='parent-provided';Mask='0x1f017f'}
    ) {
        $path=$fixture.layout.lock
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
        [IO.File]::Exists($path) | Should -BeFalse
        [IO.File]::WriteAllBytes($path,[byte[]]::new(0))
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        Set-LifecycleDacl $path "(A;;$Mask;;;$sid)"
        $held=Invoke-TestPrivate Enter-ClcDeploymentLock @($fixture.layout)
        try { ($held.CanRead -and $held.CanWrite) | Should -BeTrue } finally { $held.Dispose() }
        (Test-ClcDeploymentHost @identity).status | Should -BeExactly 'ReadyForFirstDeployment'
        $first=New-LifecycleRelease $fixture 1
        (Invoke-ClcIisDeployment @first).status | Should -BeExactly 'Deployed'
        $next=New-LifecycleRelease $fixture 2
        $fixture.health=$false
        { Invoke-ClcIisDeployment @next } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        $fixture.health=$true
        $attempt=Get-UnresolvedAttempt $fixture
        (Restore-ClcIisDeployment @identity -AttemptId $attempt.id -Reason 'fixture').status | Should -BeExactly 'RestoredPrevious'
    }

    It 'rejects a lock missing required write access' -Tag ClosurePermissions {
        $path=$fixture.layout.lock
        [IO.File]::WriteAllBytes($path,[byte[]]::new(0))
        $sid=Invoke-TestPrivate Get-ClcCallerSid
        Set-LifecycleDacl $path "(D;;0x2;;;$sid)(A;;FA;;;$sid)"
        $finding=(Test-ClcDeploymentHost @identity).findings[0]
        $finding.code | Should -BeExactly 'Clc.InsufficientAccess'
        $finding.message | Should -BeLike '*deployment.lock*'
        $deploy=New-LifecycleRelease $fixture 1
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.DeploymentLocked*'
        $fixture.operations.Count | Should -Be 0
        (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
    }

    It 'holds the real exclusive lock and refuses a competing deployment' -Tag ClosurePermissions {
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

    It 'preserves a failed first install after <Failure> and explicitly restores an empty stopped site' -ForEach @(
        @{Failure='IIS start';Code='Clc.OperationFailed'},@{Failure='readiness';Code='Clc.ReadinessFailed'}
    ) {
        $deploy=New-LifecycleRelease $fixture 1
        $fixture.health=$false
        if ($Failure -eq 'IIS start') {
            Mock Invoke-ClcIisChange -ModuleName Clc.Deployment -ParameterFilter { $Operation -ceq 'StartPool' } { throw 'Fixture pool start failed.' }
        }
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId "$Code*"
        if ($Failure -eq 'IIS start') { Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 0 -Exactly }
        $failed=Get-UnresolvedAttempt $fixture
        $journal=Join-Path $failed.root 'attempt.json'
        (Invoke-TestPrivate Read-ClcLocalRecord @($journal,'attempt')).errorCode | Should -BeExactly $Code
        (Get-LifecycleState $fixture).current | Should -BeNullOrEmpty
        (Test-ClcDeploymentHost @identity).status | Should -Be 'RecoveryRequired'
        { Invoke-ClcIisDeployment @deploy } | Should -Throw -ErrorId 'Clc.RecoveryRequired*'
        Test-Path -LiteralPath (Join-Path $failed.root 'stage\Probe.dll') | Should -BeTrue
        $fixture.unusableWebConfig=$true
        $fixture.site.State | Should -Be 'Stopped'
        $fixture.pool.State | Should -Be 'Stopped'
        $key=Join-Path $fixture.layout.keys 'key.xml'
        [IO.File]::WriteAllText(($key+':extra'),'fixture')
        $fixture.operations.Clear()
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-123' } | Should -Throw -ErrorId 'Clc.HostNotReady*'
        $fixture.operations.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $failed.root 'before-recovery.json') | Should -BeFalse
        Remove-Item -LiteralPath $key -Stream 'extra'
        $fixture.health=$true
        $original=(Get-FileHash $journal).Hash
        $fixture.free=0L
        Mock Get-ClcVolumeCapacity -ModuleName Clc.Deployment {
            if ($Path -ne $global:ClcTestLifecycle.layout.deployment) { throw 'Unexpected allocation on the emptied volume' }
            @{id='work';root='W:\';allocationUnit=4096L;available=$global:ClcTestLifecycle.free}
        }
        { Restore-ClcIisDeployment @identity -AttemptId $failed.id -Reason 'incident-123' } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
        $fixture.operations.Count | Should -Be 0
        (Get-FileHash $journal).Hash | Should -BeExactly $original
        $fixture.free=16MB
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

    Context 'Recovery preparation and execution commitment' -Tag RecoveryPreflight {
        BeforeAll {
            $seed=New-LifecycleFixture
            Set-LifecycleMocks
            Initialize-TestTarget $seed
            $webConfig=(Get-LifecycleStagingWebConfig).Replace('<aspNetCore ','<aspNetCore shutdownTimeLimit="60" ')
            $first=New-LifecycleRelease $seed 1 -WebConfig $webConfig
            $former=Invoke-ClcIisDeployment @first
            $previous=Get-TestTreeHashes $seed.layout.application
            $upgrade=New-LifecycleRelease $seed 2 -WebConfig ((Get-TestWebConfig).Replace('processPath="dotnet"','processPath="unusable"'))
            $seed.health=$false
            { Invoke-ClcIisDeployment @upgrade } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        }
        AfterAll { Remove-TestWorkspace $seed.parent }
        BeforeEach {
            # Each case starts with an independent copy of the same failed, journaled upgrade.
            Copy-Item (Join-Path $seed.layout.application '*') -Destination $fixture.layout.application -Recurse
            Copy-Item (Join-Path $seed.layout.deployment 'attempt-*') -Destination $fixture.layout.deployment -Recurse
            Copy-Item -LiteralPath $seed.layout.state -Destination $fixture.layout.state -Force
            $fixture.responses=$seed.responses.Clone()
            $failed=Get-UnresolvedAttempt $fixture
            $restore=$identity.Clone()
            $restore.AttemptId=$failed.id
            $restore.Reason='incident-123'
            $fixture.journal=Join-Path $failed.root 'attempt.json'
            $commitment=Join-Path $failed.root 'before-recovery.json'
            $original=Get-Content -Raw -LiteralPath $fixture.journal
            $stateHash=(Get-FileHash $fixture.layout.state).Hash
            $live=Get-TestTreeHashes $fixture.layout.application
            $fixture.operations.Clear()
            $fixture.health=$true
            $fixture.trackRecoveryValidator=$true
            $fixture.fault=''
            $fixture.observation='Unknown'
            $fixture.launches=0
            $fixture.validation=@{validationContractVersion=1;valid=$true;errorCodes=@();applicationId='probe';
                releaseId=$former.releaseId;sourceCommit=$first.ExpectedSourceCommit;runtimeEnvironment=$identity.RuntimeEnvironment;
                configurationRevision='revision-one';keyStoreCompatibilityId='key-store-one'}
            Mock Start-ClcApplicationValidator -ModuleName Clc.Deployment {
                $f=$global:ClcTestLifecycle
                $intent=Get-Content -Raw -LiteralPath $f.journal | ConvertFrom-Json
                if ($intent.phase -cne 'PreparingRecovery' -or $intent.helper.status -cne 'Intent') { throw 'Missing durable validator intent' }
                $f.launches++
                if ($f.fault -ceq 'launch') { throw 'Injected launch failure' }
                @{Process=[Diagnostics.Process]::new()}
            }
            Mock Get-ClcProcessIdentity -ModuleName Clc.Deployment {
                if ($global:ClcTestLifecycle.fault -ceq 'identity') { Stop-ClcError Clc.HelperQuiescenceUnknown }
                @{processId=1234L;creationUtc='2026-01-01T00:00:00.1234567Z'}
            }
            Mock Complete-ClcApplicationValidator -ModuleName Clc.Deployment {
                $f=$global:ClcTestLifecycle
                $result=$f.validation.Clone()
                if ($f.fault -in @('configuration','key store')) {
                    $config=Get-Content -Raw -LiteralPath $f.layout.config | ConvertFrom-Json
                    $result.valid=$config.enabled
                    $result.keyStoreCompatibilityId=$config.keyStore
                    if (-not $result.valid) { $result.errorCodes=@('ConfigurationRejected') }
                }
                $json=if ($f.fault -ceq 'malformed') { '{' } else { $result | ConvertTo-Json -Compress }
                @{Failed=$f.fault -ceq 'unsuccessful';Bytes=[Text.Encoding]::UTF8.GetBytes($json)}
            }
            Mock Wait-ClcTrackedProcess -ModuleName Clc.Deployment {
                if ($global:ClcTestLifecycle.fault -ceq 'wait') { Stop-ClcError Clc.HelperQuiescenceUnknown }
                0
            }
            Mock Get-ClcNativeProcessObservation -ModuleName Clc.Deployment -ParameterFilter {
                $ProcessId -eq 1234 -and $CreationUtc -ceq '2026-01-01T00:00:00.1234567Z'
            } { $global:ClcTestLifecycle.observation }
        }

        It 'recovers around a <FailedWebConfig> web.config with <Runtime> readiness' -Tag EnvironmentTiming -ForEach @(
            @{FailedWebConfig='missing';Runtime='Staging'},
            @{FailedWebConfig='IIS-incompatible';Runtime='Staging'},
            @{FailedWebConfig='IIS-incompatible';Runtime='Production'}
        ) {
            Set-LifecycleEnvironmentMocks $fixture
            if ($FailedWebConfig -ceq 'missing') { [IO.File]::Delete((Join-Path $fixture.layout.application 'web.config')) }
            else { $fixture.machineEnvironment['ASPNETCORE_ENVIRONMENT']='Production' }

            if ($Runtime -ceq 'Staging') {
                $restored=Restore-ClcIisDeployment @restore
                $restored.status | Should -BeExactly 'RestoredPrevious'
                $restored.readiness.verified | Should -Be 1
                (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
            } else {
                Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
                    # End the probe after the incorrect response has forced a retry.
                    if ($Round -gt 0) {
                        throw [Management.Automation.ErrorRecord]::new([IO.InvalidDataException]::new('Fixture readiness reported the wrong environment.'),'Clc.ReadinessFailed','InvalidData',$null)
                    }
                    $body=$global:ClcTestLifecycle.responses['v1-0-0-dev-1'].Clone()
                    $body.runtimeEnvironment='Production'
                    foreach ($endpoint in $Endpoints.Keys) {
                        @{Accepted=$true;Status='';Bytes=[Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json))}
                    }
                }
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.ReadinessFailed*'
                Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter { $Round -eq 1 }
                (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
                (Invoke-TestPrivate Read-ClcLocalRecord @($fixture.journal,'attempt')).errorCode | Should -BeExactly 'Clc.ReadinessFailed'
                $fixture.site.State | Should -BeExactly 'Stopped'
                $fixture.pool.AutoStart | Should -BeFalse
            }
            $fixture.launches | Should -Be 1
            [IO.File]::Exists($commitment) | Should -BeTrue
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
        }

        It 'allows a retry when the prior release conflicts with a locked ANCM <Policy>' -Tag CommissioningPreflight -ForEach @(
            @{Policy='section';Attribute=''},
            @{Policy='shutdownTimeLimit attribute';Attribute='shutdownTimeLimit'},
            @{Policy='hostingModel attribute';Attribute='hostingModel'}
        ) {
            $fixture.ancm.lockAttributes=$Attribute
            $fixture.ancm.shutdownTimeLimit=60
            $message=if ($Attribute) { "*site-locked ANCM attribute '$Attribute'*" } else {
                $fixture.ancm.OverrideModeEffective='Deny'
                '*locks the entire ANCM section*Remove the aspNetCore declaration*'
            }
            { Restore-ClcIisDeployment @restore } |
                Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage $message
            $fixture.operations.Count | Should -Be 0
            [IO.File]::Exists($commitment) | Should -BeFalse
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json).phase | Should -BeExactly 'PreparingRecovery'

            $fixture.ancm.lockAttributes=''
            $fixture.ancm.OverrideModeEffective='Allow'
            (Restore-ClcIisDeployment @restore).status | Should -BeExactly 'RestoredPrevious'
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
        }

        It 'holds recovery before IIS and file changes when the <Kind> state is indeterminate' -ForEach @(
            @{Kind='site';Observation='Unknown'},@{Kind='pool';Observation=$null}
        ) {
            $fixture[$Kind].State=$Observation
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.IisStateUnknown*'
            (Get-Content -LiteralPath $fixture.journal -Raw | ConvertFrom-Json).phase | Should -BeExactly 'PreparingRecovery'
            [IO.File]::Exists($commitment) | Should -BeFalse
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            $fixture.operations.Count | Should -Be 0
            $fixture.launches | Should -Be 0
        }

        It 'retains <Failure> with a confirmed exit and restores the previous release on correction' -ForEach @(
            @{Failure='configuration'},@{Failure='key store'},@{Failure='malformed'},@{Failure='unsuccessful'}
        ) {
            $fixture.fault=$Failure
            Write-TestJson $fixture.layout.config @{enabled=$Failure -ne 'configuration';keyStore='other-store'}
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*'
            $prep=Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json -AsHashtable -DateKind String
            $prep.phase | Should -BeExactly 'PreparingRecovery'
            $prep.helper.status | Should -BeExactly 'Exited'
            ($prep.deployment | ConvertTo-Json -Compress -Depth 8) | Should -BeExactly $original
            $prep.errorCode | Should -BeExactly 'Clc.ConfigurationInvalid'
            $evidence=(Get-FileHash $fixture.journal).Hash
            (Test-Path -LiteralPath $commitment) | Should -BeFalse
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            $fixture.operations.Count | Should -Be 0
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live

            Write-TestJson $fixture.layout.config @{enabled=$true;keyStore='key-store-one'}
            if ($Failure -notin @('configuration','key store')) { $fixture.fault='' }
            (Restore-ClcIisDeployment @restore).status | Should -Be 'RestoredPrevious'
            (Get-FileHash (Get-ChildItem $failed.root -Filter 'prep-*.json').FullName).Hash | Should -BeExactly $evidence
            (Get-Content -Raw -LiteralPath $commitment) | Should -BeExactly $original
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
            $state=Get-LifecycleState $fixture
            $state.pending | Should -BeNullOrEmpty
            $state.current.release.attemptId | Should -BeExactly $former.attemptId
            $state.highWater.attemptId | Should -BeExactly $failed.id
            foreach ($completed in @($failed.id,$former.attemptId)) {
                $restore.AttemptId=$completed
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
            }
        }

        It 'refuses another validator after <Fault> until its exact exit is established' -ForEach @(
            @{Fault='launch';Status='Intent'},@{Fault='identity';Status='Intent'},@{Fault='wait';Status='Started'}
        ) {
            $fixture.fault=$Fault
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.*'
            (Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json).helper.status | Should -BeExactly $Status
            $fixture.fault=''
            foreach ($observation in @('Running','Unknown')) {
                $fixture.observation=$observation
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.HelperQuiescenceUnknown*'
            }
            $fixture.launches | Should -Be 1
            $fixture.operations.Count | Should -Be 0
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            (Test-Path -LiteralPath $commitment) | Should -BeFalse
            $fixture.observation='Exited'
            if ($Status -eq 'Started') {
                (Restore-ClcIisDeployment @restore).status | Should -Be 'RestoredPrevious'
            } else {
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.HelperQuiescenceUnknown*'
                Should -Invoke Get-ClcNativeProcessObservation -ModuleName Clc.Deployment -Times 0 -Exactly
            }
        }

        It 'rechecks <Volume> capacity before any IIS or file change, then retries with sufficient space' -ForEach @(
            @{Volume='application'},@{Volume='deployment'},@{Volume='shared'}
        ) {
            $fixture.workSpace=@{id='work';root='W:\';allocationUnit=4096L;available=1GB}
            $fixture.liveSpace=@{id='live';root='L:\';allocationUnit=65536L;available=1GB}
            if ($Volume -eq 'deployment') { $fixture.workSpace.available=16MB }
            else { $fixture.liveSpace.available=16MB }
            if ($Volume -eq 'shared') {
                $fixture.liveSpace.id='work'
                $fixture.liveSpace.allocationUnit=4096L
                # Four prior files (28 KiB), one directory (4 KiB), one temporary file (8 KiB).
                $fixture.liveSpace.available=16MB+40KB-1
            }
            Mock Get-ClcVolumeCapacity -ModuleName Clc.Deployment {
                if ($Path -eq $global:ClcTestLifecycle.layout.deployment) { return $global:ClcTestLifecycle.workSpace.Clone() }
                $global:ClcTestLifecycle.liveSpace.Clone()
            }
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.InsufficientStorage*'
            $fixture.operations.Count | Should -Be 0
            (Test-Path -LiteralPath (Join-Path $failed.root 'restore.tmp')) | Should -BeFalse
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            (Test-Path -LiteralPath $commitment) | Should -BeFalse
            (Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json).errorCode | Should -BeExactly 'Clc.InsufficientStorage'
            # Exact budgets include one margin per volume and exclude the verified backup.
            $fixture.workSpace.available=16MB+8KB
            $fixture.liveSpace.available=16MB+272KB
            if ($Volume -eq 'shared') { $fixture.workSpace.available=$fixture.liveSpace.available=16MB+40KB }
            (Restore-ClcIisDeployment @restore).status | Should -Be 'RestoredPrevious'
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
        }

        It 'keeps shutdown preparation retryable after <Fault>' -ForEach @(
            @{Fault='flush';Code='Clc.RecoveryIntentUnconfirmed';Operations=''},
            @{Fault='StopSite';Code='Clc.OperationFailed';Operations='DisableStartup,StopSite'},
            @{Fault='StopPool';Code='Clc.OperationFailed';Operations='DisableStartup,StopSite,StopPool'},
            @{Fault='timeout';Code='Clc.IisStateUnknown';Operations='DisableStartup,StopSite,StopPool'},
            @{Fault='readiness record drift';Code='Clc.ContentDrift';Operations='DisableStartup,StopSite,StopPool'}
        ) {
            Start-LifecycleIisFixture $fixture
            $fixture.shutdownFault=$Fault
            $fixture.obstruction=Join-Path $failed.root 'recovery-readiness-commissioned.json'
            Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -ParameterFilter {
                $Path -ceq $global:ClcTestLifecycle.journal -and
                    (Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json).helper.status -ceq 'Exited'
            } {
                $f=$global:ClcTestLifecycle
                $f.flushedBeforeShutdown=$f.operations.Count -eq 0
                if ($f.shutdownFault -ceq 'flush') { throw 'Injected preparation flush failure' }
            }
            Mock Invoke-ClcIisChange -ModuleName Clc.Deployment -ParameterFilter {
                $Operation -ceq $global:ClcTestLifecycle.shutdownFault -or
                    ($Operation -ceq 'StopPool' -and $global:ClcTestLifecycle.shutdownFault -ceq 'readiness record drift')
            } {
                $f=$global:ClcTestLifecycle
                $f.operations.Add($Operation)
                if ($f.shutdownFault -cne 'readiness record drift') { throw 'Injected shutdown interruption' }
                $f.pool.State='Stopped'
                $f.manager.WorkerProcesses=@()
                [IO.File]::WriteAllText($f.obstruction,'retained evidence')
            }
            Mock Wait-ClcIisState -ModuleName Clc.Deployment -ParameterFilter {
                $State -ceq 'Stopped' -and $global:ClcTestLifecycle.shutdownFault -ceq 'timeout'
            } {
                $f=$global:ClcTestLifecycle
                $f.pool.State='Stopping'
                $f.manager.WorkerProcesses=@(@{AppPoolName=$f.pool.Name})
                & (Get-Module Clc.Deployment) { Stop-ClcError Clc.IisStateUnknown 'Injected worker drain timeout.' }
            }
            Mock Write-ClcLocalBytes -ModuleName Clc.Deployment -ParameterFilter {
                $f=$global:ClcTestLifecycle
                $f.shutdownFault -ceq 'StopSite' -and $Path -ceq $f.journal -and
                    (ConvertFrom-Json ([Text.Encoding]::UTF8.GetString($Bytes))).errorCode
            } { throw 'Interrupted diagnostic write' }

            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId "$Code*"
            $fixture.flushedBeforeShutdown | Should -BeTrue
            ($fixture.operations -join ',') | Should -BeExactly $Operations
            [IO.File]::Exists($commitment) | Should -BeFalse
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            $prep=Invoke-TestPrivate Read-ClcLocalRecord @($fixture.journal,'attempt')
            $prep.phase | Should -BeExactly 'PreparingRecovery'
            $prep.helper.status | Should -BeExactly 'Exited'
            ($prep.deployment | ConvertTo-Json -Compress -Depth 16) | Should -BeExactly $original
            $fixture.site.ServerAutoStart | Should -Be ($Fault -ceq 'flush')
            $fixture.pool.AutoStart | Should -Be ($Fault -ceq 'flush')
            if ($Fault -ceq 'StopSite') {
                $fixture.site.State | Should -BeExactly 'Started'
                $fixture.pool.State | Should -BeExactly 'Started'
                $prep.errorCode | Should -BeNullOrEmpty
            }
            if ($Fault -ceq 'StopPool') {
                $fixture.site.State | Should -BeExactly 'Stopped'
                $fixture.pool.State | Should -BeExactly 'Started'
            }
            if ($Fault -ceq 'readiness record drift') {
                $fixture.site.State | Should -BeExactly 'Stopped'
                $fixture.pool.State | Should -BeExactly 'Stopped'
                [IO.File]::ReadAllText($fixture.obstruction) | Should -BeExactly 'retained evidence'
                [IO.File]::Delete($fixture.obstruction)
            }

            $fixture.shutdownFault=''
            $fixture.operations.Clear()
            if ($Fault -ceq 'timeout') {
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.IisStateUnknown*'
                $fixture.operations.Count | Should -Be 0
                [IO.File]::Exists($commitment) | Should -BeFalse
                $fixture.pool.State='Started'
            }
            (Restore-ClcIisDeployment @restore).status | Should -BeExactly 'RestoredPrevious'
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
            (Get-LifecycleState $fixture).pending | Should -BeNullOrEmpty
        }

        It 'keeps a committed recovery pending after application replacement fails' {
            Mock Assert-ClcPayloadUnchanged -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\Probe.runtimeconfig.json' } { throw 'Injected replacement failure' }
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.OperationFailed*'
            (Get-Content -Raw -LiteralPath $commitment) | Should -BeExactly $original
            (Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json).phase | Should -BeExactly 'Recovering'
            $fixture.operations | Should -Contain 'DisableStartup'
            [IO.File]::ReadAllText((Join-Path $fixture.layout.application 'Probe.dll')) | Should -BeExactly 'synthetic release 1'
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            $fixture.operations.Clear()
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
            $fixture.operations.Count | Should -Be 0
        }

        It 'blocks recovery validator launch when flushing its published intent fails' {
            $fixture.intentAtFlush=$null
            Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -ParameterFilter { $Path -ceq $global:ClcTestLifecycle.journal } {
                $global:ClcTestLifecycle.intentAtFlush=(Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json).helper.status
                throw [IO.IOException]::new('Injected recovery intent flush failure')
            }
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryIntentUnconfirmed*'
            $fixture.intentAtFlush | Should -BeExactly 'Intent'
            $journal=Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json
            $journal.helper.status | Should -BeExactly 'Intent'
            $journal.errorCode | Should -BeExactly 'Clc.RecoveryIntentUnconfirmed'
            (Test-Path -LiteralPath $commitment) | Should -BeFalse
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.HelperQuiescenceUnknown*'
            Should -Invoke Start-ClcApplicationValidator -ModuleName Clc.Deployment -Times 0 -Exactly
            $fixture.operations.Count | Should -Be 0
        }

        It 'preserves the published marker and blocks restoration and retry when its flush fails after shutdown' {
            Start-LifecycleIisFixture $fixture
            $fixture.markerAtFlush=$false
            Mock Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -ParameterFilter { $Path -like '*\before-recovery.json' } {
                $global:ClcTestLifecycle.markerAtFlush=[IO.File]::Exists($Path)
                throw [IO.IOException]::new('Injected volume flush failure')
            }
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryCommitUnconfirmed*'
            $fixture.markerAtFlush | Should -BeTrue
            (Get-Content -Raw -LiteralPath $commitment) | Should -BeExactly $original
            $journal=Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json
            $journal.phase | Should -BeExactly 'PreparingRecovery'
            $journal.errorCode | Should -BeExactly 'Clc.RecoveryCommitUnconfirmed'
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
            # Simulate a lost rename after the unconfirmed flush while the journal remains readable.
            [IO.File]::Delete($commitment)
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
            Should -Invoke Sync-ClcLocalRecordVolume -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter { $Path -like '*\before-recovery.json' }
            $fixture.launches | Should -Be 1
            ($fixture.operations -join ',') | Should -BeExactly 'DisableStartup,StopSite,StopPool'
        }

        It 'admits the next request from durable evidence after interruption <Side> <Point>' -ForEach @(
            foreach ($row in @(
                @('Prepare','Deployment','Prepared'),@('Intent','Prepared','Intent'),@('Started','Intent','Started'),
                @('Exited','Started','Exited'),@('Error','Exited','Exited'),@('Archive','Exited','Exited'),
                @('Commit','Exited','Committed'),@('Recovering','Committed','Committed')
            )) {
                @{Point=$row[0];Side='before';Expected=$row[1]}
                @{Point=$row[0];Side='after';Expected=$row[2]}
            }
        ) {
            if ($Point -in @('Archive','Error')) { $fixture.fault='malformed' }
            if ($Point -eq 'Archive') {
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.ConfigurationInvalid*'
                $fixture.fault=''
            }
            $shutdownAtCommit=$Point -in @('Commit','Recovering')
            if ($shutdownAtCommit) { Start-LifecycleIisFixture $fixture }
            $fixture.point=$Point
            $fixture.publish=$Side -eq 'after'
            $fixture.frozen=$false
            Mock Write-ClcLocalBytes -ModuleName Clc.Deployment -ParameterFilter {
                $f=$global:ClcTestLifecycle
                if (-not $f.point) { return $false }
                if ($f.frozen) { return $true }
                if ($Path -like '*\before-recovery.json') { return $f.point -eq 'Commit' }
                if ($Path -like '*\prep-*.json') { return $f.point -eq 'Archive' }
                if ($Path -ne $f.journal) { return $false }
                $record=[Text.Encoding]::UTF8.GetString($Bytes) | ConvertFrom-Json
                if ($record.phase -ne 'PreparingRecovery') { return $f.point -eq $record.phase }
                if ($record.errorCode) { return $f.point -eq 'Error' }
                if ($null -eq $record.helper) { return $f.point -eq 'Prepare' }
                return $f.point -eq $record.helper.status
            } {
                $f=$global:ClcTestLifecycle
                if (-not $f.frozen -and $f.publish) {
                    [IO.File]::WriteAllBytes($Path+'.publishing',$Bytes)
                    [IO.File]::Move($Path+'.publishing',$Path,[bool]$Replace)
                }
                # Freeze the disk prefix through the validator's finally and diagnostic writes.
                $f.frozen=$true
                throw 'Injected journal interruption'
            }
            { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.*'
            $fixture.frozen | Should -BeTrue
            $expectedOperations=if ($shutdownAtCommit) { 'DisableStartup,StopSite,StopPool' } else { '' }
            ($fixture.operations -join ',') | Should -BeExactly $expectedOperations
            (Get-FileHash $fixture.layout.state).Hash | Should -BeExactly $stateHash
            (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $live
            $journal=Get-Content -Raw -LiteralPath $fixture.journal | ConvertFrom-Json
            $durable=if (Test-Path -LiteralPath $commitment) { 'Committed' }
                elseif ($journal.phase -eq 'Checking') { 'Deployment' }
                elseif ($null -eq $journal.helper) { 'Prepared' } else { $journal.helper.status }
            $durable | Should -BeExactly $Expected
            if ($Point -eq 'Error') {
                if ($fixture.publish) { $journal.errorCode | Should -Be 'Clc.ConfigurationInvalid' }
                else { $journal.errorCode | Should -BeNullOrEmpty }
            }
            if ($Point -eq 'Archive') { @(Get-ChildItem $failed.root -Filter 'prep-*.json').Count | Should -Be ([int]$fixture.publish) }
            $fixture.point=''
            $fixture.fault=''
            $fixture.operations.Clear()
            $launches=$fixture.launches
            if ($durable -eq 'Committed') {
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.RecoveryUnavailable*'
            } elseif ($durable -eq 'Intent') {
                { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.HelperQuiescenceUnknown*'
            } else {
                if ($durable -eq 'Started') {
                    { Restore-ClcIisDeployment @restore } | Should -Throw -ErrorId 'Clc.HelperQuiescenceUnknown*'
                    $fixture.launches | Should -Be $launches
                    $fixture.observation='Exited'
                }
                (Restore-ClcIisDeployment @restore).status | Should -Be 'RestoredPrevious'
                (Get-TestTreeHashes $fixture.layout.application) | Should -BeExactly $previous
                return
            }
            $fixture.launches | Should -Be $launches
            $fixture.operations.Count | Should -Be 0
        }
    }

    It 'refuses ambiguous recovery for <Case> while preserving application bytes and state' -ForEach @(
        @{Case='corrupt backup'},@{Case='missing backup'},@{Case='live drift'},@{Case='unrecognized file'},@{Case='helper intent'},
        @{Case='interrupted recovery'},@{Case='legacy commitment'}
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
            'legacy commitment' { [IO.File]::Copy($journal,(Join-Path $failed.root 'before-recovery.json')) }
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
