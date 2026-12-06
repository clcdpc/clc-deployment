
BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    if ($null -eq ('Clc.Test.IisConfiguration' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
namespace Clc.Test {
    public sealed class IisConfiguration {
        public readonly NamedSites Sites = new();
        public readonly NamedPools ApplicationPools = new();
        public readonly Elements SiteElements = new();
        public IisConfiguration GetApplicationHostConfiguration() => this;
        public IisConfiguration GetSection(string name) {
            if (name != "system.applicationHost/sites") throw new ArgumentException();
            return this;
        }
        public Elements GetCollection() => SiteElements;
        public void Dispose() { }
    }
    public sealed class NamedSites : List<Site> {
        public Site this[string name] => Find(site => site.Name.Equals(name,StringComparison.OrdinalIgnoreCase));
    }
    public sealed class Site {
        public string Name {get;set;}
        public long Id {get;set;}
        public object[] Applications {get;set;} = Array.Empty<object>();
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
        public ProcessModel ProcessModel {get;} = new();
        public Recycling Recycling {get;} = new();
    }
    public sealed class ProcessModel {
        public int MaxProcesses {get;set;} = 3;
        public bool LoadUserProfile {get;set;}
        public string IdentityType {get;set;} = "LocalSystem";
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
        public object this[string name] {get => fields[name];set => fields[name]=value;}
        public Elements GetCollection() => children;
        public Elements GetCollection(string name) {
            if (name != "bindings") throw new ArgumentException();
            return bindings;
        }
    }
}
'@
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
        @(Invoke-TestPrivate Add-ClcIisResources @($manager,$target)).Count | Should -Be 0
        $site=$manager.SiteElements[0]
        $site['id'] | Should -Be 2
        $site['name'] | Should -Be 'Probe Dev'
        $site['serverAutoStart'] | Should -BeFalse
        $site.GetCollection('bindings').Count | Should -Be 0
        $app=$site.GetCollection()[0]
        $app['path'] | Should -Be '/'
        $app['applicationPool'] | Should -Be 'Probe.Dev'
        $root=$app.GetCollection()[0]
        $root['path'] | Should -Be '/'
        $root['physicalPath'] | Should -BeExactly $target.applicationRoot
        $pool=$manager.ApplicationPools['Probe.Dev']
        $pool.AutoStart | Should -BeFalse
        $pool.ProcessModel.IdentityType | Should -Be 'ApplicationPoolIdentity'
        (Invoke-TestPrivate Test-ClcIisPoolSettings @($pool)) | Should -BeTrue
        $manager.Sites[0].Name | Should -Be 'Unrelated site'
        $manager.ApplicationPools['Unrelated.Pool'].AutoStart | Should -BeTrue
    }

    It 'does not build a scaffold over an existing site or pool name' {
        $target.siteName='Unrelated site'
        { Invoke-TestPrivate Add-ClcIisResources @($manager,$target) } | Should -Throw -ErrorId 'Clc.IisConflict*'
        $manager.SiteElements.Count | Should -Be 0
        $manager.ApplicationPools.Count | Should -Be 1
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
        $manager.SiteElements.Count | Should -Be 1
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
        $manager.SiteElements.Count | Should -Be 0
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
