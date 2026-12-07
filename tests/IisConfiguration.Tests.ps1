
BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    if ($null -eq ('Clc.Test.IisConfiguration' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
namespace Clc.Test {
    public sealed class IisConfiguration {
        public readonly NamedSites Sites = new();
        public readonly NamedPools ApplicationPools = new();
        private readonly Dictionary<string,Element> locations = new();
        public Element ApplicationPoolDefaults {get;} = new("applicationPoolDefaults");
        public IisConfiguration GetApplicationHostConfiguration() => this;
        public string[] GetLocationPaths() => Array.Empty<string>();
        public Element GetSection(string name,string site) {
            var key = site + "/" + name;
            if (!locations.TryGetValue(key, out var section)) locations[key] = section = new Element(name);
            return section;
        }
        public void Dispose() { }
    }
    public sealed class NamedSites : List<Site> {
        public Site this[string name] => Find(site => site.Name.Equals(name,StringComparison.OrdinalIgnoreCase));
        public Site CreateElement(string name) => name == "site" ? new Site() : throw new ArgumentException();
    }
    public sealed class Site {
        public string Name {get;set;}
        public long Id {get;set;}
        public bool ServerAutoStart {get;set;} = true;
        public object Applications {get;set;} = new Applications();
        private readonly Element element = new("site");
        public Elements GetCollection(string name) => element.GetCollection(name);
    }
    public sealed class Applications : List<Hashtable> {
        public Hashtable Add(string path,string physicalPath) {
            var app=new Hashtable { ["Path"]=path, ["ApplicationPoolName"]="",
                ["VirtualDirectories"]=new Hashtable { ["/"]=new Hashtable { ["Path"]="/", ["PhysicalPath"]=physicalPath } } };
            base.Add(app);
            return app;
        }
        public Hashtable this[string path] => Find(app => (string)app["Path"] == path);
    }
    public sealed class NamedPools : List<Pool> {
        public Pool this[string name] => Find(pool => pool.Name.Equals(name,StringComparison.OrdinalIgnoreCase));
        public Pool Add(string name) { var pool = new Pool {Name=name}; base.Add(pool); return pool; }
    }
    public sealed class Pool {
        public string Name {get;set;}
        public bool AutoStart {get;set;} = true;
        public string ManagedRuntimeVersion {get;set;} = "v4.0";
        public string ManagedPipelineMode {get;set;} = "Classic";
        public bool Enable32BitAppOnWin64 {get;set;} = true;
        public string StartMode {get;set;} = "OnDemand";
        public ProcessModel ProcessModel {get;} = new();
        public Recycling Recycling {get;} = new();
        private readonly Elements variables = new();
        public Elements GetCollection(string name) => variables;
    }
    public enum RuntimeState { Starting, Started, Stopping, Stopped, Unknown }
    public sealed class RuntimeObject {
        public string Name {get;set;} = "Probe.Dev";
        public bool ServerAutoStart {get;set;}
        public bool AutoStart {get;set;}
        public RuntimeState? ReportedState {get;set;}
        public int StateError {get;set;}
        public RuntimeState? State => StateError == 0 ? ReportedState :
            throw new System.Runtime.InteropServices.COMException("private IIS state sentinel", StateError);
        public int StopCalls {get;private set;}
        public void Stop() { StopCalls++; }
    }
    public sealed class ProcessModel {
        private readonly Dictionary<string,object> fields = new();
        public object this[string key] {get => fields[key];set => fields[key]=value;}
        public int MaxProcesses {get;set;} = 3;
        public bool LoadUserProfile {get;set;}
        public string IdentityType {get;set;} = "LocalSystem";
        public TimeSpan IdleTimeout {get;set;}
        public TimeSpan ShutdownTimeLimit {get;set;}
    }
    public sealed class Recycling { public bool DisallowOverlappingRotation {get;set;} }
    public sealed class Elements : List<Element> {
        public Element CreateElement(string name) => new(name);
        public new Element Add(Element element) { base.Add(element); return element; }
    }
    public sealed class Element {
        private readonly Dictionary<string,object> fields = new();
        private readonly Elements children = new();
        private readonly Elements bindings = new();
        public Element(string name) {
            if (name == "site") {
                var inherited = new Element("binding");
                inherited["protocol"]="http";
                bindings.Add(inherited);
            }
        }
        public object this[string name] {get => fields.TryGetValue(name,out var value) ? value : null;set => fields[name]=value;}
        public string OverrideMode {get;set;} = "Inherit";
        public bool IsLocallyStored => true;
        public object GetMetadata(string name) => this[name];
        public void SetMetadata(string name,object value) { this[name]=value; }
        public Elements GetCollection() => children;
        public Elements GetCollection(string name) {
            return name switch { "bindings" => bindings, "environmentVariables" => children, _ => throw new ArgumentException() };
        }
    }
}
'@
    }
}

Describe 'Site-specific commissioning policy' {
    BeforeEach {
        $manager=[Clc.Test.IisConfiguration]::new()
        $siteName='Custom Site Name'
        $app=@{serviceAutoStartEnabled=$false;VirtualDirectories=@{'/'=@{PhysicalPath=$TestDrive}}}
        $site=@{Name=$siteName;Applications=@{'/'=$app}}
        $pool=$manager.ApplicationPools.Add('Dedicated.Pool')
        $pool.Enable32BitAppOnWin64=$false
        $pool.ManagedRuntimeVersion=''
        $pool.ManagedPipelineMode='Integrated'
        $pool.ProcessModel.MaxProcesses=1
        $pool.ProcessModel.LoadUserProfile=$true
        $pool.ProcessModel['setProfileEnvironment']=$true
        $pool.ProcessModel.IdentityType='ApplicationPoolIdentity'
        $pool.Recycling.DisallowOverlappingRotation=$true
        $resources=@{site=$site;pool=$pool}
        $plan=@{runtimeEnvironment='Staging';initialIdentity='ApplicationPoolIdentity';anonymousAuthentication=$true;
            poolStartMode='AlwaysRunning';poolShutdownSeconds=90;poolIdleSeconds=0;preloadEnabled=$true;applicationInitializationEnabled=$true;
            ancmShutdownSeconds=60;lockAncmShutdown=$true}
        $unrelated=$manager.GetSection('system.webServer/aspNetCore','Unrelated Site')
        $unrelated['shutdownTimeLimit']=15
        $ancm=$manager.GetSection('system.webServer/aspNetCore',$siteName)
        $ancm['stdoutLogEnabled']=$false
        $ancm.SetMetadata('lockAttributes','stdoutLogEnabled')
        $otherPool=$manager.ApplicationPools.Add('Unrelated.Pool')
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment { $false }
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment {
            @{DOTNET_NOLOGO='1'; DOTNET_MULTILEVEL_LOOKUP='0'; DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1'}
        }
    }

    It 'configures and verifies <Environment> without replacing unrelated site policy or pool values' -ForEach @(
        @{ Environment='Production' },@{ Environment='Staging' }
    ) {
        $plan.runtimeEnvironment=$Environment
        $modules=$manager.GetSection('system.webServer/modules',$siteName).GetCollection()
        $module=$modules.CreateElement('add')
        $module['name']='ApplicationInitializationModule'
        $null=$modules.Add($module)
        Invoke-TestPrivate Set-ClcIisCommissioning @($manager,$resources,$plan)
        Invoke-TestPrivate Assert-ClcIisCommissioning @($manager,$resources,$plan)
        $ancm['shutdownTimeLimit'] | Should -Be 60
        $ancm['stdoutLogEnabled'] | Should -BeFalse
        ([string]$ancm.GetMetadata('lockAttributes')).Split(',') | Should -Be @('stdoutLogEnabled','shutdownTimeLimit')
        $unrelated['shutdownTimeLimit'] | Should -Be 15
        $otherPool.GetCollection('environmentVariables').Count | Should -Be 0
        $pool.GetCollection('environmentVariables').Count | Should -Be 2
        $app['preloadEnabled'] | Should -BeTrue
        $app['serviceAutoStartEnabled'] | Should -BeFalse
    }

    It 'rejects requested preload when the server lacks Application Initialization' {
        { Invoke-TestPrivate Set-ClcIisCommissioning @($manager,$resources,$plan) } | Should -Throw -ErrorId 'Clc.IisPrerequisite*'
    }

    It 'rejects a document type in staged web.config under the shutdown lock' {
        $ancm.SetMetadata('lockAttributes','shutdownTimeLimit')
        $ancm | Add-Member -NotePropertyName OverrideModeEffective -NotePropertyValue 'Allow'
        $ancm | Add-Member -NotePropertyName Schema -NotePropertyValue @{AttributeSchemas=@(@{Name='shutdownTimeLimit'})}
        $path=Join-Path $TestDrive 'web.config'
        [IO.File]::WriteAllText($path,'<!DOCTYPE configuration><configuration />')
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment -ParameterFilter { $Path -eq $path } { $true }
        { Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($manager,$site,$TestDrive) } |
            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*well-formed XML without a document type*'
    }

    It 'observes the configured logon groups before the pool SID becomes available' {
        $pool.ProcessModel['manualGroupMembership']=$false
        $pool.ProcessModel['logonType']='LogonService'
        Mock Resolve-ClcRuntimeSid -ModuleName Clc.Deployment { 'S-1-5-82-1-2-3-4-5' }
        $planned=& (Get-Module Clc.Deployment) { param($Pool) Get-ClcIisWorkerGroups $Pool -Prospective } $pool
        $planned | Should -Be @('S-1-5-32-568','S-1-5-6')
        Should -Invoke Resolve-ClcRuntimeSid -ModuleName Clc.Deployment -Times 0 -Exactly
        $committed=@(Invoke-TestPrivate Get-ClcIisWorkerGroups @($pool))
        $committed | Should -Be @('S-1-5-82-1-2-3-4-5','S-1-5-32-568','S-1-5-6')
    }

    It 'rejects machine overrides that can select another runtime' -ForEach @(
        @{Machine=@{ASPNETCORE_ENVIRONMENT='Development'}}, @{Machine=@{DOTNET_ROOT='C:\unapproved-runtime'}}
    ) {
        $plan.preloadEnabled=$false
        $plan.applicationInitializationEnabled=$null
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment { $Machine }
        { Invoke-TestPrivate Set-ClcIisCommissioning @($manager,$resources,$plan) } | Should -Throw -ErrorId 'Clc.IisEnvironment*'
        $pool.GetCollection('environmentVariables').Count | Should -Be 0
    }

    It 'rejects a conflicting runtime selector in <Source>' -ForEach @(@{Source='pool defaults'},@{Source='site ANCM'}) {
        $plan.preloadEnabled=$false
        $plan.applicationInitializationEnabled=$null
        $collection=if ($Source -ceq 'pool defaults') { $manager.ApplicationPoolDefaults } else { $ancm }
        $variables=$collection.GetCollection('environmentVariables')
        $variable=$variables.CreateElement('add')
        $variable['name']='DOTNET_ENVIRONMENT'
        $variable['value']='Development'
        $null=$variables.Add($variable)
        { Invoke-TestPrivate Set-ClcIisCommissioning @($manager,$resources,$plan) } | Should -Throw -ErrorId 'Clc.IisEnvironment*'
        $variable['value'] | Should -BeExactly 'Development'
        $pool.GetCollection('environmentVariables').Count | Should -Be 0
    }

    It 'checks site-level selectors during <Mode>' -ForEach @(
        @{Mode='ordinary validation';Skip=$false},@{Mode='recovery';Skip=$true}
    ) {
        $variables=$ancm.GetCollection('environmentVariables')
        $variable=$variables.CreateElement('add')
        $variable['name']='ASPNETCORE_ENVIRONMENT'
        $variable['value']='Development'
        $null=$variables.Add($variable)
        $inspect={
            param($Manager,$Resources,$Skip)
            Test-ClcIisEnvironment $Manager $Resources Staging -InspectSiteConfiguration -SkipApplicationConfiguration:$Skip
        }
        (& (Get-Module Clc.Deployment) $inspect $manager $resources $Skip) | Should -BeFalse
        $variable['value']='Staging'
        (& (Get-Module Clc.Deployment) $inspect $manager $resources $Skip) | Should -BeTrue
        if ($Skip) { Should -Invoke Test-ClcStorageEntry -ModuleName Clc.Deployment -Times 0 -Exactly }
    }
}

Describe 'IIS scaffold configuration construction' {
    BeforeEach {
        $manager=[Clc.Test.IisConfiguration]::new()
        $manager.Sites.Add([Clc.Test.Site]@{Name='Unrelated site';Id=1})
        $null=$manager.ApplicationPools.Add('Unrelated.Pool')
        $target=@{siteName='Probe Dev';applicationPoolName='Probe.Dev';applicationRoot='D:\NativeData\clc-probe\Application'}
        Mock Assert-ClcIisPhysicalIsolation -ModuleName Clc.Deployment {}
    }

    It 'creates one stopped-by-configuration site and pool with inherited bindings cleared' {
        $resources=Invoke-TestPrivate Add-ClcIisResources @($manager,$target)
        $site=$resources.site
        $site.Id | Should -Be 2
        $site.Name | Should -Be 'Probe Dev'
        $site.ServerAutoStart | Should -BeFalse
        $site.GetCollection('bindings').Count | Should -Be 0
        $app=$site.Applications['/']
        $app.Path | Should -Be '/'
        $app.ApplicationPoolName | Should -Be 'Probe.Dev'
        $app['serviceAutoStartEnabled'] | Should -BeFalse
        $root=$app.VirtualDirectories['/']
        $root.Path | Should -Be '/'
        $root.PhysicalPath | Should -BeExactly $target.applicationRoot
        $pool=$manager.ApplicationPools['Probe.Dev']
        $pool.AutoStart | Should -BeFalse
        $pool.ProcessModel.IdentityType | Should -Be 'ApplicationPoolIdentity'
        $pool.ProcessModel['setProfileEnvironment'] | Should -BeTrue
        (Invoke-TestPrivate Test-ClcIisPoolSettings @($pool)) | Should -BeTrue
        $manager.Sites[0].Name | Should -Be 'Unrelated site'
        $manager.ApplicationPools['Unrelated.Pool'].AutoStart | Should -BeTrue
    }

    It 'does not build a scaffold over an existing site or pool name' {
        $target.siteName='Unrelated site'
        { Invoke-TestPrivate Add-ClcIisResources @($manager,$target) } | Should -Throw -ErrorId 'Clc.IisConflict*'
        $manager.Sites.Count | Should -Be 1
        $manager.ApplicationPools.Count | Should -Be 1
    }
}

Describe 'Native IIS runtime state inspection' {
    BeforeEach {
        $site=[Clc.Test.RuntimeObject]@{ReportedState='Stopped'}
        $pool=[Clc.Test.RuntimeObject]@{ReportedState='Stopped'}
        $resources=@{site=$site;pool=$pool}
        $manager=[pscustomobject]@{WorkerProcesses=@()}
    }

    It 'observes <ExpectedSite> site and <ExpectedPool> pool states independently' -ForEach @(
        @{SiteState=$null;PoolState='Stopped';ExpectedSite='Unavailable';ExpectedPool='Stopped'},
        @{SiteState='Unknown';PoolState='Stopped';ExpectedSite='Unknown';ExpectedPool='Stopped'},
        @{SiteState='Stopped';PoolState=$null;ExpectedSite='Stopped';ExpectedPool='Unavailable'},
        @{SiteState='Started';PoolState='Unknown';ExpectedSite='Started';ExpectedPool='Unknown'},
        @{SiteState='Stopped';PoolState='Started';ExpectedSite='Stopped';ExpectedPool='Started'},
        @{SiteState='Starting';PoolState='Stopping';ExpectedSite='Starting';ExpectedPool='Stopping'}
    ) {
        $site.ReportedState=$SiteState
        $pool.ReportedState=$PoolState
        $iis=Invoke-TestPrivate Get-ClcIisState @($manager,$resources)
        $iis.siteState | Should -BeExactly $ExpectedSite
        $iis.poolState | Should -BeExactly $ExpectedPool
    }

    It 'sanitizes a failed <Resource> getter and only recognizes the missing runtime object during unbound initialization' -ForEach @(
        @{Resource='site';HResult=0x80070005;Unbound=$true;ExpectedFailure=$true},
        @{Resource='site';HResult=0x800710D8;Unbound=$false;ExpectedFailure=$true},
        @{Resource='pool';HResult=0x800710D8;Unbound=$true;ExpectedFailure=$true},
        @{Resource='site';HResult=0x800710D8;Unbound=$true;ExpectedFailure=$false}
    ) {
        $resources[$Resource].StateError=$HResult
        & (Get-Module Clc.Deployment) {
            param($Manager,$Resources,$Unbound,$ExpectedFailure,$Resource)
            if ($ExpectedFailure) {
                { Get-ClcIisState $Manager $Resources -UnboundInitialization:$Unbound } |
                    Should -Throw -ErrorId 'Clc.IisStateUnknown*' -ExpectedMessage "Could not inspect the IIS $Resource runtime state. Check local IIS diagnostics."
            } else {
                $iis=Get-ClcIisState $Manager $Resources -UnboundInitialization
                $iis.siteState | Should -BeExactly 'Unavailable'
                $iis.poolState | Should -BeExactly 'Stopped'
            }
        } $manager $resources $Unbound $ExpectedFailure $Resource
    }

    It 'counts only dedicated workers and fails if the native inventory is unavailable or exceeds its bound' {
        $other=@{AppPoolName='Unrelated.Pool'}
        $manager.WorkerProcesses=(@($other)*4094)+@(@{AppPoolName='probe.dev'},@{AppPoolName='Probe.Dev'})
        $iis=Invoke-TestPrivate Get-ClcIisState @($manager,$resources)
        $iis.workerCount | Should -Be 2
        $manager.WorkerProcesses+=@($other)
        { Invoke-TestPrivate Get-ClcIisState @($manager,$resources) } |
            Should -Throw -ErrorId 'Clc.IisStateUnknown*' -ExpectedMessage '*exceeded the inspection bound*'
        $manager.WorkerProcesses=$null
        { Invoke-TestPrivate Get-ClcIisState @($manager,$resources) } |
            Should -Throw -ErrorId 'Clc.IisStateUnknown*' -ExpectedMessage '*worker inventory*'
    }

    It 'sanitizes a failed native getter before invoking a lifecycle action' {
        $site.StateError=0x80070005
        $site | Add-Member NoteProperty Id 42
        $manager | Add-Member ScriptMethod Dispose {}
        Mock Open-ClcIis -ModuleName Clc.Deployment { $manager }
        Mock Get-ClcIisResources -ModuleName Clc.Deployment { $resources }
        Mock Assert-ClcIisOwnership -ModuleName Clc.Deployment {}
        { Invoke-TestPrivate Invoke-ClcIisChange @(@{target=@{};siteId=42},'StopSite') } |
            Should -Throw -ErrorId 'Clc.IisStateUnknown*' -ExpectedMessage 'Could not inspect the IIS site runtime state. Check local IIS diagnostics.'
        $site.StopCalls | Should -Be 0
    }
}

Describe 'IIS physical isolation during public Preview' {
    BeforeEach {
        $workspace=New-TestWorkspace
        $root=Join-Path $workspace 'clc-probe'
        $layout=@{root=$root;application=(Join-Path $root 'Application');state=(Join-Path $root 'Deployment\state.json');
            hostRecord=(Join-Path $root 'Deployment\host.json')}
        $external=Join-Path $workspace 'unrelated'
        $null=[IO.Directory]::CreateDirectory($external)
        $directory=@{Path='/';PhysicalPath=$external}
        $app=@{Path='/';ApplicationPoolName='Unrelated.Pool';VirtualDirectories=@($directory)}
        $manager=[Clc.Test.IisConfiguration]::new()
        $manager.Sites.Add([Clc.Test.Site]@{Name='Unrelated site';Id=1;Applications=@($app)})
        Mock Assert-ClcPlatform -ModuleName Clc.Deployment {}
        Mock Get-ClcHostLayout -ModuleName Clc.Deployment { $layout }
        Mock Assert-ClcInitializationAccess -ModuleName Clc.Deployment {}
        Mock Open-ClcIis -ModuleName Clc.Deployment { $manager }
        Mock Get-ClcHostingRuntime -ModuleName Clc.Deployment { 'mock-dotnet' }
        Mock Set-ClcIisCommissioning -ModuleName Clc.Deployment {}
    }
    AfterEach { Remove-TestWorkspace $workspace }

    It 'returns one Preview result with an unrelated IIS directory that has a stream' {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $before=Invoke-TestPrivate Get-ClcIisPhysicalRoot @($external,$clock)
        Set-Content -LiteralPath $external -Stream fixture -Value 'unrelated IIS metadata'
        $after=Invoke-TestPrivate Get-ClcIisPhysicalRoot @($external,$clock)
        $after.physicalPath | Should -BeExactly $before.physicalPath
        $after.volumeId | Should -BeExactly $before.volumeId
        $after.fileId | Should -BeExactly $before.fileId
        $after.fileId | Should -Match '^[a-f0-9]{16}$'

        $directory.PhysicalPath=Join-Path $external 'missing\child'
        $missing=Invoke-TestPrivate Get-ClcIisPhysicalRoot @($directory.PhysicalPath,$clock)
        $missing.physicalPath | Should -BeExactly (Join-Path $after.physicalPath 'missing\child')
        $missing.volumeId | Should -BeExactly $after.volumeId
        $missing.fileId | Should -BeNullOrEmpty

        $results=@(Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev)
        $results.Count | Should -Be 1
        $results[0].status | Should -BeExactly 'Preview'
        $results[0].planned.Count | Should -Be 11
        $results[0].findings | Should -BeNullOrEmpty
        $results[0].created | Should -BeNullOrEmpty
        $manager.Sites.Count | Should -Be 2
        [IO.Directory]::Exists($root) | Should -BeFalse
    }

    It 'blocks Preview for overlapping, unknown or unsupported physical mappings' -ForEach @(
        @{ Location='clc-probe\Application\future'; Relative=$true; Code='Clc.HostPreflightFailed' }
        @{ Location='%TEMP%\unrelated'; Relative=$false; Code='Clc.HostPreflightFailed' }
        @{ Location='\\fixture.invalid\share'; Relative=$false; Code='Clc.UnsafePath' }
    ) {
        $directory.PhysicalPath=if ($Relative) { Join-Path $workspace $Location } else { $Location }
        $results=@(Initialize-ClcDeploymentHost -Operation Preview -ApplicationId probe -TargetId probe-dev)
        $results.Count | Should -Be 1
        $results[0].status | Should -BeExactly 'Blocked'
        $results[0].findings.code | Should -BeExactly $Code
        $manager.Sites.Count | Should -Be 1
    }

    It 'rejects a junction in the existing ancestry of an external reference' {
        $junction=Join-Path $workspace 'junction'
        $null=New-Item -ItemType Junction -Path $junction -Target $external
        try {
            { Invoke-TestPrivate Get-ClcIisPhysicalRoot @((Join-Path $junction 'missing'),[Diagnostics.Stopwatch]::StartNew()) } |
                Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*Reparse points*'
        } finally { Remove-Item -LiteralPath $junction -Force }
    }

    It 'refuses to use an external directory observation for a managed descendant' {
        [IO.File]::WriteAllText((Join-Path $external 'file.txt'),'unrelated bytes')
        & (Get-Module Clc.Deployment) {
            param($Path)
            $handles=[Collections.Generic.List[IDisposable]]::new()
            try {
                $parent=Get-ClcPathObservation $Path $handles -Directory -Policy ExternalReference
                { Get-ClcChildPathObservation (Join-Path $Path 'file.txt') $parent $handles } |
                    Should -Throw -ErrorId 'Clc.UnsafePath*' -ExpectedMessage '*managed parent observation*'
            } finally { foreach ($handle in $handles) { $handle.Dispose() } }
        } $external
    }
}
