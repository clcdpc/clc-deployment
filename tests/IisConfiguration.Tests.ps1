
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
        public IisConfiguration GetWebConfiguration(string site) => this;
        public Element GetSection(string name) => GetSection(name,"Effective web.config");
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
        public bool IsLocallyStored => Count > 0;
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

    function Add-TestIisEnvironment($Collection,[hashtable] $Settings) {
        foreach ($setting in $Settings.GetEnumerator()) {
            $entry=$Collection.CreateElement('add')
            $entry['name']=$setting.Key
            $entry['value']=$setting.Value
            $null=$Collection.Add($entry)
        }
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
    }

    It 'configures and verifies <Environment> without replacing unrelated site policy or pool values' -ForEach @(
        @{ Environment='Production' },@{ Environment='Staging' }
    ) {
        $plan.runtimeEnvironment=$Environment
        $modules=$manager.GetSection('system.webServer/modules',$siteName).GetCollection()
        $module=$modules.CreateElement('add')
        $module['name']='ApplicationInitializationModule'
        $null=$modules.Add($module)
        $variables=$pool.GetCollection('environmentVariables')
        Add-TestIisEnvironment $variables @{DOTNET_gcServer='1'}
        $defaults=$manager.ApplicationPoolDefaults.GetCollection('environmentVariables')
        Add-TestIisEnvironment $defaults @{ASPNETCORE_ENVIRONMENT='Development';DOTNET_ENVIRONMENT='Development'}
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment { 'Development' }
        Invoke-TestPrivate Set-ClcIisCommissioning @($manager,$resources,$plan)
        Invoke-TestPrivate Assert-ClcIisCommissioning @($manager,$resources,$plan)
        Should -Invoke Get-ClcMachineEnvironment -ModuleName Clc.Deployment -Times 0 -Exactly
        $ancm['shutdownTimeLimit'] | Should -Be 60
        $ancm['stdoutLogEnabled'] | Should -BeFalse
        ([string]$ancm.GetMetadata('lockAttributes')).Split(',') | Should -Be @('stdoutLogEnabled','shutdownTimeLimit')
        $unrelated['shutdownTimeLimit'] | Should -Be 15
        $otherPool.GetCollection('environmentVariables').Count | Should -Be 0
        $variables.Count | Should -Be 2
        ($variables | Where-Object { $_['name'] -eq 'ASPNETCORE_ENVIRONMENT' })['value'] | Should -BeExactly $Environment
        ($variables | Where-Object { $_['name'] -eq 'DOTNET_gcServer' })['value'] | Should -BeExactly '1'
        ($defaults | Where-Object { $_['name'] -eq 'ASPNETCORE_ENVIRONMENT' })['value'] | Should -BeExactly 'Development'
        ($defaults | Where-Object { $_['name'] -eq 'DOTNET_ENVIRONMENT' })['value'] | Should -BeExactly 'Development'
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

    It 'observes inherited ANCM selectors for <Case> without relying on locks' -ForEach @(
        @{Case='ordinary inline configuration';Section='<aspNetCore processPath="dotnet"></aspNetCore>';Inherits=$true},
        @{Case='an external include';Section='<aspNetCore configSource="external.config" />';Inherits=$false},
        @{Case='an application selector';Section='<aspNetCore processPath="dotnet"><environmentVariables><environmentVariable name="dotnet_environment" value="Staging" /></environmentVariables></aspNetCore>';Inherits=$false},
        @{Case='an application collection change';Section='<aspNetCore processPath="dotnet"><environmentVariables><clear /></environmentVariables></aspNetCore>';Inherits=$false}
    ) {
        $ancm.SetMetadata('lockAttributes','')
        $ancm | Add-Member -NotePropertyName OverrideModeEffective -NotePropertyValue 'Allow'
        $path=Join-Path $TestDrive 'web.config'
        [IO.File]::WriteAllText($path,('<configuration><location path="."><system.webServer>'+$Section+'</system.webServer></location></configuration>'))
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment -ParameterFilter { $Path -eq $path } { $true }
        $observed=& (Get-Module Clc.Deployment) {
            param($Manager,$Site,$Root)
            Assert-ClcAncmAttributeLocks $Manager $Site $Root -ObserveInheritedEnvironment
        } $manager $site $TestDrive
        if ($Inherits) { $observed | Should -Be $ancm }
        else { $observed | Should -BeNullOrEmpty }
    }

    It 'reads the configured <Setting> logon for the Windows credential check' -ForEach @(
        @{Setting='LogonBatch';Logon=4},@{Setting='LogonService';Logon=5},@{Setting=0;Logon=4},@{Setting=1;Logon=5}
    ) {
        $pool.ProcessModel['manualGroupMembership']=$true
        $pool.ProcessModel['logonType']=$Setting
        $settings=Invoke-TestPrivate Get-ClcIisLogonSettings @($pool)
        $settings.logonType | Should -Be $Logon
        $settings.manualGroupMembership | Should -BeTrue
    }

    It 'checks <Case>' -ForEach @(
        @{Case='ASPNETCORE_ENVIRONMENT alone';Expected='Staging';PoolEntries=@{ASPNETCORE_ENVIRONMENT='Staging'}},
        @{Case='DOTNET_ENVIRONMENT alone';Expected='Staging';PoolEntries=@{DOTNET_ENVIRONMENT='Staging'}},
        @{Case='consistent selectors';Expected='Staging';PoolEntries=@{ASPNETCORE_ENVIRONMENT='Staging';DOTNET_ENVIRONMENT='Staging'}},
        @{Case='Production default';Expected='Production'},
        @{Case='absent Staging selectors with a plain DLL operand';Expected='Staging';Arguments='.\Probe.dll';
            Message="*defaults to 'Production'*Configure a selector for 'Staging'*"},
        @{Case='clear pool mismatch';Expected='Staging';PoolEntries=@{ASPNETCORE_ENVIRONMENT='Production'};
            Message="*Expected ASP.NET Core environment 'Staging'*ASPNETCORE_ENVIRONMENT*application pool 'Dedicated.Pool'*specifies 'Production'*"},
        @{Case='clear ANCM mismatch';Expected='Production';AncmEntries=@{DOTNET_ENVIRONMENT='Staging'};Message="*DOTNET_ENVIRONMENT*effective ANCM configuration*specifies 'Staging'*"},
        @{Case='preferred machine selector';Expected='Staging';Machine=@{ASPNETCORE_ENVIRONMENT='Staging'}},
        @{Case='legacy machine selector';Expected='Staging';Machine=@{DOTNET_ENVIRONMENT='Staging'}},
        @{Case='dedicated pool override of the machine';Expected='Production';Machine=@{ASPNETCORE_ENVIRONMENT='Staging'};PoolEntries=@{ASPNETCORE_ENVIRONMENT='Production'}},
        @{Case='local collection with uncertain inheritance';Expected='Staging';DefaultEntries=@{DOTNET_ENVIRONMENT='Production'};PoolEntries=@{DOTNET_gcServer='1'}},
        @{Case='ANCM selector';Expected='Staging';AncmEntries=@{ASPNETCORE_ENVIRONMENT='Staging'}},
        @{Case='conflicting ANCM and worker values';Expected='Staging';AncmEntries=@{ASPNETCORE_ENVIRONMENT='Staging'};PoolEntries=@{ASPNETCORE_ENVIRONMENT='Production'}},
        @{Case='conflicting selector names';Expected='Staging';PoolEntries=@{ASPNETCORE_ENVIRONMENT='Staging';DOTNET_ENVIRONMENT='Production'}},
        @{Case='startup arguments with a conflicting pool selector';Expected='Staging';PoolEntries=@{ASPNETCORE_ENVIRONMENT='Production'};
            Arguments='.\Probe.dll --environment Staging'},
        @{Case='environment reference expanded at startup';Expected='Staging';AncmEntries=@{ASPNETCORE_ENVIRONMENT='%CLC_RUNTIME%'}},
        @{Case='unrelated framework options';Expected='Production';Machine=@{DOTNET_ROOT='C:\dotnet';ASPNETCORE_DETAILEDERRORS='false'};
            PoolEntries=@{COMPlus_gcServer='1';DOTNET_EnableDiagnostics='0'};AncmEntries=@{CORECLR_ENABLE_PROFILING='0';DOTNET_SYSTEM_GLOBALIZATION_INVARIANT='1'}},
        @{Case='unexpected value is redacted';Expected='Staging';PoolEntries=@{DOTNET_ENVIRONMENT="unsafe`nprivate-fixture"};Message='*specifies an unexpected value*'},
        @{Case='selector names ignore case';Expected='Staging';PoolEntries=@{dotnet_environment='Staging'}},
        @{Case='similar variable names are unrelated';Expected='Production';PoolEntries=@{ ("DOTNET_$([char]0x00AD)ENVIRONMENT")='Staging' }},
        @{Case='unexpected variants of known values are redacted';Expected='Staging';PoolEntries=@{DOTNET_ENVIRONMENT="Sta$([char]0x00AD)ging"};Message='*specifies an unexpected value*'}
    ) {
        $caseData=$_
        $machineEntries=if ($caseData['Machine']) { $caseData['Machine'] } else { @{} }
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment { $machineEntries[$Name] }
        if ($caseData['PoolEntries']) { Add-TestIisEnvironment ($pool.GetCollection('environmentVariables')) $caseData['PoolEntries'] }
        if ($caseData['DefaultEntries']) { Add-TestIisEnvironment ($manager.ApplicationPoolDefaults.GetCollection('environmentVariables')) $caseData['DefaultEntries'] }
        if ($caseData['AncmEntries']) { Add-TestIisEnvironment ($ancm.GetCollection('environmentVariables')) $caseData['AncmEntries'] }
        if ($caseData['Arguments']) {
            Mock Test-ClcStorageEntry -ModuleName Clc.Deployment { $true }
            Mock Assert-ClcStoragePath -ModuleName Clc.Deployment {}
            $ancm=$manager.GetSection('system.webServer/aspNetCore')
            $ancm['hostingModel']='inprocess'
            $ancm['processPath']='dotnet'
            $ancm['arguments']=$caseData['Arguments']
            $ancm=Invoke-TestPrivate Get-ClcIisAncmConfiguration @($manager,$site)
        }
        $mismatch=Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,$Expected)
        if ($caseData['Message']) { $mismatch | Should -BeLike $caseData['Message'] }
        else { $mismatch | Should -BeNullOrEmpty }
        $mismatch | Should -Not -Match 'private-fixture'
    }

    It 'reports effective out-of-process hosting as an IIS settings issue and bypasses live web.config in recovery' {
        Mock Test-ClcStorageEntry -ModuleName Clc.Deployment { $true }
        Mock Assert-ClcStoragePath -ModuleName Clc.Deployment {}
        $manager.GetSection('system.webServer/aspNetCore')['hostingModel']='outofprocess'
        { Invoke-TestPrivate Get-ClcIisAncmConfiguration @($manager,$site) } |
            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*in-process ASP.NET Core Module hosting*'
        $recoveryAncm=& (Get-Module Clc.Deployment) { param($Manager,$Site) Get-ClcIisAncmConfiguration $Manager $Site -SkipApplicationConfiguration } $manager $site
        $recoveryAncm | Should -BeNullOrEmpty
        Should -Invoke Test-ClcStorageEntry -ModuleName Clc.Deployment -Times 1 -Exactly
    }

    It 'defers when the machine selector cannot be observed' {
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment { throw [UnauthorizedAccessException]::new() }
        (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) | Should -BeNullOrEmpty
    }

    if ($env:CLC_REQUIRE_NATIVE_INITIALIZE -ceq '1') {
        It 'reads raw machine selectors without expanding or changing their registry values' -Tag MachineEnvironment {
            if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
                throw 'Machine environment qualification requires the disposable GitHub-hosted runner.'
            }
            $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment',$true)
            $names='ASPNETCORE_ENVIRONMENT','DOTNET_ENVIRONMENT'
            $saved=@{}
            $raw=[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames
            try {
                foreach ($name in $names) {
                    try { $kind=$key.GetValueKind($name) }
                    catch [IO.IOException] {
                        if ($_.Exception.GetBaseException().HResult -eq 2) { continue }
                        throw
                    }
                    $value=$key.GetValue($name,$null,$raw)
                    if ($null -eq $value) { throw 'Could not save the original machine selector.' }
                    $saved[$name]=@{value=$value;kind=$kind}
                }
                $variable='CLC_REGISTRY_PROBE_'+[guid]::NewGuid().ToString('N')
                $reference='%'+$variable+'%'
                try {
                    foreach ($name in $names) { $key.DeleteValue($name,$false) }
                    (Invoke-TestPrivate Get-ClcMachineEnvironment @('DOTNET_ENVIRONMENT')) | Should -Be $null
                    (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) |
                        Should -BeLike '*defaults to ''Production''*'

                    foreach ($value in 'Production','Staging') {
                        $key.SetValue('DOTNET_ENVIRONMENT',$value,[Microsoft.Win32.RegistryValueKind]::String)
                        (Invoke-TestPrivate Get-ClcMachineEnvironment @('dotnet_environment')) | Should -BeExactly $value
                        $key.GetValue('DOTNET_ENVIRONMENT',$null,$raw) | Should -BeExactly $value
                    }

                    [Environment]::SetEnvironmentVariable($variable,'Production','Process')
                    $key.SetValue('DOTNET_ENVIRONMENT',$reference,[Microsoft.Win32.RegistryValueKind]::ExpandString)
                    $key.GetValue('DOTNET_ENVIRONMENT') | Should -BeExactly 'Production'
                    (Invoke-TestPrivate Get-ClcMachineEnvironment @('DOTNET_ENVIRONMENT')) | Should -BeExactly $reference
                    (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) | Should -BeNullOrEmpty
                    $key.GetValue('DOTNET_ENVIRONMENT',$null,$raw) | Should -BeExactly $reference
                    $key.GetValueKind('DOTNET_ENVIRONMENT') | Should -Be ([Microsoft.Win32.RegistryValueKind]::ExpandString)
                    { Invoke-TestPrivate Get-ClcMachineEnvironment @('PATH') } | Should -Throw

                    $key.SetValue('DOTNET_ENVIRONMENT',24,[Microsoft.Win32.RegistryValueKind]::DWord)
                    { Invoke-TestPrivate Get-ClcMachineEnvironment @('DOTNET_ENVIRONMENT') } | Should -Throw
                    (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) | Should -BeNullOrEmpty
                } finally {
                    [Environment]::SetEnvironmentVariable($variable,[NullString]::Value,'Process')
                    foreach ($name in $names) {
                        if ($saved.ContainsKey($name)) { $key.SetValue($name,$saved[$name].value,$saved[$name].kind) }
                        else { $key.DeleteValue($name,$false) }
                    }
                }
            } finally { $key.Dispose() }
        }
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
