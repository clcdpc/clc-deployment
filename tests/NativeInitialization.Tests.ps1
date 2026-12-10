BeforeAll {
    . "$PSScriptRoot/Support.ps1"

    if ($null -eq ('Clc.Test.BatchLogon' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
namespace Clc.Test {
    public static class BatchLogon {
        [StructLayout(LayoutKind.Sequential)] struct Attributes { public uint Length; public IntPtr Root, Name; public uint Flags; public IntPtr Security, Quality; }
        [StructLayout(LayoutKind.Sequential)] struct Unicode { public ushort Length, Max; public IntPtr Data; }
        [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref Attributes attributes, uint access, out IntPtr policy);
        [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr policy, byte[] sid, ref Unicode right, uint count);
        [DllImport("advapi32.dll")] static extern uint LsaRemoveAccountRights(IntPtr policy, byte[] sid, bool all, ref Unicode right, uint count);
        [DllImport("advapi32.dll")] static extern uint LsaNtStatusToWinError(uint status);
        [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr policy);
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool LogonUser(string user, string domain, IntPtr password, int type, int provider, out SafeAccessTokenHandle token);
        public static SafeAccessTokenHandle Open(string user, SecureString password) {
            var secret=Marshal.SecureStringToGlobalAllocUnicode(password);
            try {
                if (!LogonUser(user,Environment.MachineName,secret,4,0,out var token))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                return token;
            } finally { Marshal.ZeroFreeGlobalAllocUnicode(secret); }
        }
        public static void Set(SecurityIdentifier sid, bool enable) {
            var attributes=new Attributes { Length=(uint)Marshal.SizeOf<Attributes>() };
            uint result=LsaOpenPolicy(IntPtr.Zero,ref attributes,0x810,out var policy);
            if (result!=0) throw new Win32Exception((int)LsaNtStatusToWinError(result));
            var name=Marshal.StringToHGlobalUni("SeBatchLogonRight");
            try {
                var right=new Unicode { Data=name, Length=34, Max=36 };
                var bytes=new byte[sid.BinaryLength]; sid.GetBinaryForm(bytes,0);
                result=enable ? LsaAddAccountRights(policy,bytes,ref right,1) : LsaRemoveAccountRights(policy,bytes,false,ref right,1);
                if (result!=0) throw new Win32Exception((int)LsaNtStatusToWinError(result));
            } finally { Marshal.FreeHGlobal(name); LsaClose(policy); }
        }
    }
}
'@
    }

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

    function Assert-NativeProbeAbsent($Layout,$Target,[switch] $RetainedLocation) {
        (Invoke-TestPrivate Test-ClcStorageEntry @($Layout.root)) | Should -BeFalse
        $manager=Invoke-TestPrivate Open-ClcIis
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$Target)
            ($null -eq $resources.site) | Should -BeTrue
            ($null -eq $resources.pool) | Should -BeTrue
            $locations=@($manager.GetApplicationHostConfiguration().GetLocationPaths())
            ($locations -icontains $Target.SiteName) | Should -Be ([bool]$RetainedLocation)
        } finally { $manager.Dispose() }
    }

    function Assert-NativeProbeBindings($Bindings,[object[]] $Expected) {
        if ($null -eq $Bindings -or $Bindings.Count -ne $Expected.Count) { throw 'The native IIS probe has an unexpected binding count.' }
        foreach ($binding in $Bindings) {
            $planned=@($Expected | Where-Object BindingInformation -CEQ $binding.BindingInformation)
            if ($planned.Count -ne 1 -or $binding.SslFlags -ne $planned[0].SslFlags -or
                $binding.CertificateStoreName -ine $planned[0].CertificateStoreName -or
                [Convert]::ToHexString($binding.CertificateHash) -cne [Convert]::ToHexString($planned[0].CertificateHash)) {
                throw 'The native IIS probe has an unexpected binding or certificate.'
            }
        }
    }

    function Assert-NativeTlsRegistrations($Bindings,[bool] $Present) {
        foreach ($binding in $Bindings) {
            $hostname=if ($binding.SslFlags -eq 1) { $binding.Host }
            [Clc.Commissioning.Native]::HasTlsRegistration($binding.EndPoint.Address,$binding.EndPoint.Port,$hostname) |
                Should -Be $Present -Because "the HTTP.sys registration should match probe binding $($binding.BindingInformation)"
            if ($Present) {
                { Invoke-TestPrivate Assert-ClcTlsRegistrationAvailable @($binding) } |
                    Should -Throw -ErrorId 'Clc.HttpsBinding*' -ExpectedMessage '*already has an HTTP.sys TLS registration*'
            }
        }
    }

    function Assert-NativeProbeDirectory([string] $Path,[string] $RuntimeSid,[string] $Rights,[string] $Inheritance='ContainerInherit, ObjectInherit') {
        & (Get-Module Clc.Deployment) { param($Path) Assert-ClcStoragePath $Path -Directory } $Path
        $acl=Get-Acl -LiteralPath $Path
        $sidType=[Security.Principal.SecurityIdentifier]
        $rules=@($acl.GetAccessRules($true,$true,$sidType))
        $expected=2+[int][bool]$Rights
        if ($acl.GetOwner($sidType).Value -cne 'S-1-5-32-544' -or -not $acl.AreAccessRulesProtected -or $rules.Count -ne $expected) {
            throw 'The probe directory lacks the expected protected administrator ownership or access rules.'
        }
        foreach ($sid in 'S-1-5-18','S-1-5-32-544') {
            $matching=@($rules | Where-Object { $_.IdentityReference.Value -ceq $sid -and
                $_.AccessControlType -eq 'Allow' -and $_.FileSystemRights -eq 'FullControl' -and
                $_.InheritanceFlags -eq [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit' -and
                $_.PropagationFlags -eq 'None' -and -not $_.IsInherited })
            if ($matching.Count -ne 1) { throw 'The probe directory lacks inheritable Full Control for Administrators or SYSTEM.' }
        }
        if ($Rights) {
            $matching=@($rules | Where-Object { $_.IdentityReference.Value -ceq $RuntimeSid -and -not $_.IsInherited -and
                $_.AccessControlType -eq 'Allow' -and $_.InheritanceFlags -eq [Security.AccessControl.InheritanceFlags]$Inheritance -and
                $_.PropagationFlags -eq 'None' -and
                ($_.FileSystemRights -band (-bnot [Security.AccessControl.FileSystemRights]::Synchronize)) -eq [Security.AccessControl.FileSystemRights]$Rights })
            if ($matching.Count -ne 1) { throw 'The probe directory lacks the intended SID-based runtime grant.' }
        }
    }

    function Import-NativeProbeRuntimeAssemblies([string[]] $Names) {
        $runtimeRoot=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'dotnet\shared\Microsoft.AspNetCore.App'
        $runtime=Get-ChildItem -LiteralPath $runtimeRoot -Directory | Where-Object Name -CMatch '^10\.0\.[0-9]+$' |
            Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
        foreach ($assembly in $Names) {
            if ($assembly -notin [AppDomain]::CurrentDomain.GetAssemblies().GetName().Name) {
                $null=[Runtime.Loader.AssemblyLoadContext]::Default.LoadFromAssemblyPath((Join-Path $runtime.FullName ($assembly+'.dll')))
            }
        }
    }

    function Assert-NativeKeyRootAccess([string] $Root,$User,[Security.SecureString] $Password) {
        $sid=$User.SID.Value
        $keys=[IO.DirectoryInfo]::new((Join-Path $Root 'Keys'))
        Invoke-TestPrivate New-ClcHostDirectory @($Root,$sid,'Traverse')
        & (Get-Module Clc.Deployment) {
            param($Path,$Sid)
            New-ClcHostDirectory $Path $Sid Modify -InheritRuntimeRights
        } $keys.FullName $sid
        Assert-NativeProbeDirectory $keys.FullName $sid Modify
        Assert-NativeProbeDirectory $Root $sid Traverse None

        Import-NativeProbeRuntimeAssemblies @('Microsoft.Extensions.Logging.Abstractions','Microsoft.Extensions.DependencyInjection.Abstractions',
            'Microsoft.AspNetCore.Cryptography.Internal','Microsoft.AspNetCore.DataProtection.Abstractions','Microsoft.AspNetCore.DataProtection')
        $repository=[Microsoft.AspNetCore.DataProtection.Repositories.FileSystemXmlRepository]::new(
            $keys,[Microsoft.Extensions.Logging.Abstractions.NullLoggerFactory]::Instance)
        $entry=[Xml.Linq.XElement]::Parse('<key>native-key-fixture</key>')
        $token=[Clc.Test.BatchLogon]::Open($User.Name,$Password)
        try {
            [Security.Principal.WindowsIdentity]::RunImpersonated($token,[Action]{
                $repository.StoreElement($entry,'qualification')
                $reopened=$repository.GetAllElements()
                if ($reopened.Count -ne 1 -or $reopened[0].Value -cne 'native-key-fixture') {
                    throw 'The native key fixture was not reopened under the runtime identity.'
                }
            })
        } finally { $token.Dispose() }
        Write-Information 'The disposable account wrote and reopened a key using the default Keys permissions.' -InformationAction Continue
    }

    function Assert-NativeConfigurationAccess([string] $Root,$User,[Security.SecureString] $Password) {
        $sid=$User.SID.Value
        $file=Join-Path $Root 'application.json'
        & (Get-Module Clc.Deployment) {
            param($Path,$Sid)
            New-ClcHostDirectory $Path $Sid ReadAndExecute -InheritRuntimeRights
        } $Root $sid
        Assert-NativeProbeDirectory $Root $sid ReadAndExecute
        Invoke-TestPrivate Write-ClcLocalBytes @($file,[Text.Encoding]::UTF8.GetBytes('{"fixture":"configuration access"}'))
        Import-NativeProbeRuntimeAssemblies @('Microsoft.Extensions.Primitives','Microsoft.Extensions.Configuration.Abstractions',
            'Microsoft.Extensions.Configuration','Microsoft.Extensions.FileProviders.Abstractions','Microsoft.Extensions.FileSystemGlobbing',
            'Microsoft.Extensions.FileProviders.Physical','Microsoft.Extensions.Configuration.FileExtensions','Microsoft.Extensions.Configuration.Json')
        $token=[Clc.Test.BatchLogon]::Open($User.Name,$Password)
        try {
            [Security.Principal.WindowsIdentity]::RunImpersonated($token,[Action]{
                $builder=[Microsoft.Extensions.Configuration.ConfigurationBuilder]::new()
                $null=[Microsoft.Extensions.Configuration.FileConfigurationExtensions]::SetBasePath($builder,$Root)
                $null=[Microsoft.Extensions.Configuration.JsonConfigurationExtensions]::AddJsonFile($builder,'application.json',$false,$false)
                $configuration=$builder.Build()
                try {
                    if ($configuration['fixture'] -cne 'configuration access') { throw 'The disposable worker could not read the JSON configuration fixture.' }
                } finally { $configuration.Dispose() }
            })
        } finally { $token.Dispose() }
        Write-Information 'The disposable account loaded application.json with the default Config permissions.' -InformationAction Continue
    }

    function Remove-NativeProbe($Target,[string] $Nonce,[string] $Root,[string] $RuntimeSid,[object[]] $ExpectedBindings=@(),[string] $ConfigHash,
        [string[]] $ExpectedIdentities=@('ApplicationPoolIdentity')) {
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
                Assert-NativeProbeBindings $bindings $ExpectedBindings
                $identity=[string]$pool.ProcessModel.IdentityType
                if ($site.Name -cne $Target.siteName -or $pool.Name -cne $Target.applicationPoolName -or
                    $site.get_ServerAutoStart() -ne $false -or $pool.get_AutoStart() -ne $false -or
                    $identity -cnotin $ExpectedIdentities -or -not (Invoke-TestPrivate Test-ClcIisPoolSettings @($pool)) -or
                    ($identity -ceq 'SpecificUser' -and (-not $RuntimeSid -or
                        (Invoke-TestPrivate Resolve-ClcRuntimeSid @($pool.ProcessModel.UserName)) -cne $RuntimeSid))) {
                    throw 'IIS qualification cleanup could not confirm ownership of the dedicated site and pool.'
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
                $grants=@{}
                if ($RuntimeSid) { $grants=@{ Application='ReadAndExecute';Config='ReadAndExecute';Keys='Modify';Logs='Modify' } }
                if ($RuntimeSid) { Assert-NativeProbeDirectory $Root $RuntimeSid Traverse None } else { Assert-NativeProbeDirectory $Root }
                foreach ($child in [IO.DirectoryInfo]::new($Root).EnumerateFileSystemInfos()) {
                    if ($child.Name -cnotin @('Application','Config','Deployment','Inbox','Keys','Logs')) {
                        throw 'IIS qualification cleanup found an unexpected namespace entry.'
                    }
                    Assert-NativeProbeDirectory $child.FullName $RuntimeSid $grants[$child.Name]
                    foreach ($file in $child.EnumerateFileSystemInfos()) {
                        # The record writer generates this GUID independently of the probe.
                        if ($child.Name -ceq 'Deployment' -and $file.Name -cmatch '\A\.clc-(?:record-[a-f0-9]{32}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\.tmp\z') {
                            Invoke-TestPrivate Stop-ClcError @('Clc.RecordTemporaryPreserved',
                                'IIS qualification cleanup preserved the scaffold because it could not verify ownership of a record-publication temporary file.')
                        }
                        Invoke-TestPrivate Assert-ClcStoragePath @($file.FullName)
                        $provisioned=$ConfigHash -and $file.FullName -ceq $layout.config -and (Get-FileHash -LiteralPath $file.FullName).Hash -ceq $ConfigHash
                        if ($file.FullName -cnotin @($layout.hostRecord,$layout.state) -and -not $provisioned) {
                            throw 'IIS qualification cleanup found unexpected scaffold data.'
                        }
                        $files.Add($file.FullName)
                    }
                    $directories.Add($child.FullName)
                }
                $directories.Add($Root)
            }
            if ($null -ne $site) {
                foreach ($binding in @($site.Bindings)) { $null=$site.Bindings.Remove($binding) }
                $null=$manager.Sites.Remove($site)
                $null=$manager.ApplicationPools.Remove($pool)
                $manager.GetApplicationHostConfiguration().RemoveLocationPath($Target.SiteName)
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
        $temporary=Join-Path $deployment ('.clc-'+[guid]::NewGuid().ToString('D')+'.tmp')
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

    It 'initializes, validates both records, repeats and cleans up <Scenario>' -ForEach @(
        @{Scenario='the unbound native IIS regression probe';Configured=$false;CredentialHandoff=$false},
        @{Scenario='a bound native IIS commissioning probe';Configured=$true;CredentialHandoff=$false},
        @{Scenario='the native IIS manual credential handoff';Configured=$true;CredentialHandoff=$true}
    ) {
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

        $directCredential=$Configured -and -not $CredentialHandoff
        $expectedIdentity=if ($directCredential) { 'SpecificUser' } else { 'ApplicationPoolIdentity' }
        $expectedIdentities=@($expectedIdentity)
        $settings=@{}
        $user=$null; $password=$null; $hasLogon=$false; $certificate=$null; $trust=$null
        $runtimeSid=''; $thumbprint=''; $configurationHash=''; $expectedBindings=@()
        $names=@("site-$nonce.example.invalid","alias-$nonce.example.invalid")
        try {
            if ($Configured) {
                $userName='ci-'+$nonce.Substring(0,14)
                $password=[Security.SecureString]::new()
                foreach ($character in ('30!Xz'+[guid]::NewGuid().ToString('N')).ToCharArray()) { $password.AppendChar($character) }
                $user=New-LocalUser -Name $userName -Password $password
                $runtimeSid=$user.SID.Value
                [Clc.Test.BatchLogon]::Set($user.SID,$true)
                $hasLogon=$true
                $account="$env:COMPUTERNAME\$userName"
                (Invoke-TestPrivate Resolve-ClcRuntimeSid @($account)) | Should -BeExactly $runtimeSid
                $sniListener=[Net.Sockets.TcpListener]::new([ipaddress]::Loopback,0)
                $ipListener=[Net.Sockets.TcpListener]::new([ipaddress]::Loopback,0)
                try {
                    $sniListener.Start(); $ipListener.Start()
                    $port=$sniListener.LocalEndpoint.Port
                    $ipPort=$ipListener.LocalEndpoint.Port
                } finally { $sniListener.Stop(); $ipListener.Stop() }
                $certificate=New-SelfSignedCertificate -DnsName $names -CertStoreLocation Cert:\LocalMachine\My -NotAfter ([datetime]::Now.AddDays(1))
                $thumbprint=$certificate.Thumbprint
                $trust=[Security.Cryptography.X509Certificates.X509Store]::new('Root','LocalMachine')
                $trust.Open('ReadWrite, OpenExistingOnly')
                $public=[Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate($certificate.RawData)
                try { $trust.Add($public) } finally { $public.Dispose() }
                $configSource=Join-Path $TestDrive "config-$nonce.json"
                [IO.File]::WriteAllText($configSource,'{"fixture":"native-configuration-sentinel"}')
                $configurationHash=(Get-FileHash -LiteralPath $configSource).Hash
                $httpsBindings=@(foreach ($name in $names) { @{hostname=$name;port=$port;certificateThumbprint=$thumbprint} })
                $httpsBindings+=@(@{hostname=$names[0];address='127.0.0.1';port=$ipPort;sni=$false;certificateThumbprint=$thumbprint})
                $expectedBindings=@(Invoke-TestPrivate Get-ClcCommissioningBinding (,$httpsBindings))
                $expectedBindings.Count | Should -Be 3
                Assert-NativeTlsRegistrations $expectedBindings $false
                $settings=@{ ExpectedRuntimeAccount=$account; RuntimeEnvironment=$(if ($CredentialHandoff) { 'Production' } else { 'Staging' });
                    PoolShutdownSeconds=90; PoolIdleSeconds=0; PoolStartMode='AlwaysRunning'; PreloadEnabled=$true; ApplicationInitializationEnabled=$true;
                    AncmShutdownSeconds=60; LockAncmShutdown=$true; HttpsBindings=$httpsBindings }
                $grants=@{Application='ReadAndExecute';Config='ReadAndExecute';Keys='Modify';Logs='Modify'}
                if ($directCredential) {
                    $settings.RuntimeCredential=[pscredential]::new($account,$password)
                    $settings.ApplicationConfigurationPath=$configSource
                    $planned+=@($layout.config)
                }
            }
            $configPath=Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
            $before=(Get-FileHash -LiteralPath $configPath).Hash
            if (-not $Configured) {
                $alias=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-545').Translate([Security.Principal.NTAccount]).Value
                foreach ($invalidAccount in @('BUILTIN\Administrators',$alias,"$env:COMPUTERNAME\missing-$nonce")) {
                    $blocked=Initialize-ClcDeploymentHost -Operation Preview @inputs -ExpectedRuntimeAccount $invalidAccount
                    $blocked.status | Should -BeExactly 'Blocked'
                    $blocked.findings.code | Should -BeExactly 'Clc.RuntimeIdentity'
                    { Initialize-ClcDeploymentHost -Operation Initialize @inputs -ExpectedRuntimeAccount $invalidAccount } |
                        Should -Throw -ErrorId 'Clc.RuntimeIdentity*'
                    Assert-NativeProbeAbsent $layout $target
                }
                (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $before
                Write-Information 'Native account lookup blocked group, alias and unknown identities before filesystem or IIS changes.' -InformationAction Continue
            }
            $preview=@(Initialize-ClcDeploymentHost -Operation Preview @inputs @settings)
            $preview.Count | Should -Be 1
            $preview[0] | Should -BeOfType ([pscustomobject])
            $findings=($preview[0].findings | ForEach-Object { "$($_.code) $($_.message)" }) -join ', '
            $preview[0].status | Should -BeExactly 'Preview' -Because "the unused probe should pass Preview. Findings $findings"
            $preview[0].findings | Should -BeNullOrEmpty
            $preview[0].created | Should -BeNullOrEmpty
            $preview[0].present | Should -BeNullOrEmpty
            $preview[0].planned.Count | Should -Be $planned.Count
            @($preview[0].planned | Sort-Object) | Should -Be @($planned | Sort-Object)
            $preview[0].iis.initialIdentity | Should -BeExactly $expectedIdentity
            $preview[0].credentialsSupplied | Should -Be $directCredential
            if ($Configured) {
                $preview[0].runtimeAccount | Should -BeExactly $account
                $preview[0].runtimeRootAccess | Should -BeExactly 'Traverse'
                $preview[0].runtimeGrants.Count | Should -Be $grants.Count
                foreach ($grant in $grants.GetEnumerator()) { $preview[0].runtimeGrants[$grant.Key] | Should -BeExactly $grant.Value }
            }
            if ($CredentialHandoff) {
                $preview[0].administratorActions | Should -Contain 'Set the dedicated pool to the expected specific Windows account using approved credentials.'
            }
            (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $before
            Assert-NativeProbeAbsent $layout $target
            Assert-NativeTlsRegistrations $expectedBindings $false

            if ($directCredential) {
                $invalid=$settings.Clone()
                $sentinel='fixture-invalid-credential-sentinel-56!'
                $invalidPassword=[Security.SecureString]::new()
                foreach ($character in $sentinel.ToCharArray()) { $invalidPassword.AppendChar($character) }
                try {
                    $invalid.RuntimeCredential=[pscredential]::new($account,$invalidPassword)
                    $failure=$null
                    try { $null=Initialize-ClcDeploymentHost -Operation Initialize @inputs @invalid } catch { $failure=$_ }
                    if ($null -eq $failure -or $failure.FullyQualifiedErrorId -cnotlike 'Clc.RuntimeCredential*' -or $failure.ToString().Contains($sentinel)) {
                        throw 'The invalid native credential did not fail preflight with a sanitized finding.'
                    }
                } finally { $invalidPassword.Dispose() }
                (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $before
                Assert-NativeProbeAbsent $layout $target
                Assert-NativeTlsRegistrations $expectedBindings $false

                $orphanBinding=$httpsBindings[0].Clone()
                $orphanSettings=$settings.Clone()
                $orphanSettings.HttpsBindings=@($orphanBinding)
                $hostname=$orphanBinding.hostname
                $netsh=Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
                foreach ($kind in 'hostname','CCS') {
                    $appId=[guid]::NewGuid().ToString('B')
                    $certificateArguments=@()
                    if ($kind -ceq 'hostname') {
                        $selector="hostnameport=$($hostname):$port"
                        $certificateArguments=@("certhash=$thumbprint",'certstorename=MY')
                    } else { $selector="ccs=$port" }
                    $null=& $netsh http add sslcert $selector "appid=$appId" @certificateArguments
                    if ($LASTEXITCODE -ne 0) { throw "Could not create the disposable HTTP.sys $kind registration." }
                    $registration=$null
                    try {
                        $registration=(& $netsh http show sslcert $selector) -join [Environment]::NewLine
                        if ($LASTEXITCODE -ne 0) { throw "Could not inspect the disposable HTTP.sys $kind registration." }
                        [Clc.Commissioning.Native]::HasTlsRegistration([ipaddress]::Any,$port,$hostname) | Should -BeTrue
                        foreach ($sni in $true,$false) {
                            $orphanBinding.sni=$sni
                            $blocked=Initialize-ClcDeploymentHost -Operation Preview @inputs @orphanSettings
                            $blocked.status | Should -BeExactly 'Blocked' -Because "the orphan $kind registration conflicts with SNI=$sni"
                            $blocked.findings.code | Should -BeExactly 'Clc.HttpsBinding'
                            $blocked.findings.message | Should -Match 'already has an HTTP.sys TLS registration'
                        }
                        { Initialize-ClcDeploymentHost -Operation Initialize @inputs @orphanSettings } |
                            Should -Throw -ErrorId 'Clc.HttpsBinding*' -ExpectedMessage '*already has an HTTP.sys TLS registration*'
                        Assert-NativeProbeAbsent $layout $target
                        (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $before
                    } finally {
                        $currentRegistration=(& $netsh http show sslcert $selector) -join [Environment]::NewLine
                        if ($LASTEXITCODE -ne 0 -or $currentRegistration -cne $registration -or
                            -not $currentRegistration.Contains($appId,[StringComparison]::OrdinalIgnoreCase) -or
                            ($kind -ceq 'hostname' -and -not $currentRegistration.Contains($thumbprint,[StringComparison]::OrdinalIgnoreCase))) {
                            throw "Cleanup could not confirm the unchanged fixture-owned HTTP.sys $kind registration."
                        }
                        $null=& $netsh http delete sslcert $selector
                        if ($LASTEXITCODE -ne 0) { throw "Could not remove the fixture-owned HTTP.sys $kind registration." }
                    }
                    [Clc.Commissioning.Native]::HasTlsRegistration([ipaddress]::Any,$port,$hostname) | Should -BeFalse
                    (Initialize-ClcDeploymentHost -Operation Preview @inputs @orphanSettings).status | Should -BeExactly 'Preview'
                    Assert-NativeProbeAbsent $layout $target
                    (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $before
                    Write-Information "Native orphan HTTP.sys $kind registration blocked SNI and non-SNI Preview and non-SNI Initialize before scaffold changes. The owned registration was unchanged and Preview passed after removal." -InformationAction Continue
                }
            }
            $adminGroup=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
            if ($directCredential) { Add-LocalGroupMember -SID $adminGroup -Member $user -ErrorAction Stop }
            try {
                if ($directCredential) { (Get-LocalGroupMember -SID $adminGroup).SID.Value | Should -Contain $runtimeSid }
                $initialized=@(Initialize-ClcDeploymentHost -Operation Initialize @inputs @settings)
            } finally {
                if ($directCredential) { Remove-LocalGroupMember -SID $adminGroup -Member $user -ErrorAction Stop }
            }
            $initialized.Count | Should -Be 1
            $initialized[0] | Should -BeOfType ([pscustomobject])
            $initialized[0].status | Should -BeExactly 'InitializedNeedsConfiguration'
            $initialized[0].created | Should -Be $preview[0].planned
            $initialized[0].iis.initialIdentity | Should -BeExactly $expectedIdentity
            $initialized[0].credentialsSupplied | Should -Be $directCredential
            $manager=Invoke-TestPrivate Open-ClcIis
            try {
                $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
                Invoke-TestPrivate Assert-ClcIisOwnership @($manager,$target,$resources)
                $siteState=Get-NativeProbeState $resources.site
                $poolState=Get-NativeProbeState $resources.pool
                $siteId=[long]$resources.site.Id
                $allowed=if ($Configured) { @('Stopped') } else { @('Stopped','Unknown','Null','COMException 0x800710D8') }
                $siteState | Should -BeIn $allowed
                $poolState | Should -BeExactly 'Stopped'
                $expectedSiteState=if ($siteState -cin @('Stopped','Unknown')) { $siteState } else { 'Unavailable' }
                $initialized[0].iis.siteState | Should -BeExactly $expectedSiteState
                $initialized[0].iis.poolState | Should -BeExactly $poolState
                Assert-NativeProbeBindings $resources.site.Bindings $expectedBindings
                $resources.site.get_ServerAutoStart() | Should -BeFalse
                $resources.pool.get_AutoStart() | Should -BeFalse
                [string]$resources.pool.ProcessModel.IdentityType | Should -BeExactly $expectedIdentity
                $workers=$manager.get_WorkerProcesses()
                ($null -ne $workers) | Should -BeTrue
                @($workers | Where-Object AppPoolName -IEQ $inputs.ApplicationPoolName).Count | Should -Be 0
                $nativeConfig=$manager.GetApplicationHostConfiguration()
                $anonymous=$nativeConfig.GetSection('system.webServer/security/authentication/anonymousAuthentication',$inputs.SiteName)
                $anonymous['enabled'] | Should -BeTrue
                $anonymous['userName'] | Should -BeNullOrEmpty
                if ($Configured) {
                    $snapshot=Invoke-TestPrivate Get-ClcIisBindingSnapshot @($manager,$resources.site)
                    $snapshot.valid | Should -Be $expectedBindings.Count
                    Assert-NativeTlsRegistrations $expectedBindings $true
                    $competing=@{ApplicationId="tls-ci-$nonce";TargetId="tls-ci-$nonce";SiteName="tls-ci-$nonce";ApplicationPoolName="tls-ci-$nonce"}
                    $competingLayout=Invoke-TestPrivate Get-ClcHostLayout @($competing.ApplicationId)
                    $boundHash=(Get-FileHash -LiteralPath $configPath).Hash
                    $blocked=Initialize-ClcDeploymentHost -Operation Preview @competing -HttpsBindings $httpsBindings
                    $blocked.status | Should -BeExactly 'Blocked'
                    $blocked.findings.code | Should -BeExactly 'Clc.HttpsBinding'
                    $blocked.findings.message | Should -Match 'competing host or port bindings'
                    Assert-NativeProbeAbsent $competingLayout $competing
                    (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $boundHash
                    Write-Information 'Native HTTP.sys queries found two SNI registrations and one IP registration. Listener checks refused the competing commissioning plan.' -InformationAction Continue
                    $resources.pool.ProcessModel.ShutdownTimeLimit.TotalSeconds | Should -Be 90
                    $resources.pool.ProcessModel.IdleTimeout.TotalSeconds | Should -Be 0
                    [string]$resources.pool.StartMode | Should -BeExactly 'AlwaysRunning'
                    $resources.site.Applications['/']['preloadEnabled'] | Should -BeTrue
                    $nativeConfig.GetSection('system.webServer/applicationInitialization',$inputs.SiteName)['doAppInitAfterRestart'] | Should -BeTrue
                    $ancm=$nativeConfig.GetSection('system.webServer/aspNetCore',$inputs.SiteName)
                    $ancm['shutdownTimeLimit'] | Should -Be 60
                    [string]$ancm.OverrideModeEffective | Should -BeExactly 'Allow'
                    ([string]$ancm.GetMetadata('lockAttributes')).Split(',').Trim() | Should -Contain 'shutdownTimeLimit'
                    $stage=[IO.Directory]::CreateDirectory((Join-Path $TestDrive "stage-$nonce")).FullName
                    $webConfig=Join-Path $stage 'web.config'
                    $explicitTimeout='<configuration><system.webServer><aspNetCore shutdownTimeLimit="60" /></system.webServer></configuration>'
                    [IO.File]::WriteAllText($webConfig,$explicitTimeout)
                    { Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($manager,$resources.site,$stage) } |
                        Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage "*site-locked ANCM attribute 'shutdownTimeLimit'*"
                    [IO.File]::WriteAllText($webConfig,'<configuration><system.webServer><aspNetCore configSource="ancm.config" /></system.webServer></configuration>')
                    { Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($manager,$resources.site,$stage) } |
                        Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*declare its ANCM configuration inline*Remove configSource*'
                    [IO.File]::WriteAllText($webConfig,(Get-TestWebConfig))
                    Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($manager,$resources.site,$stage)
                    # IIS allows one lock form per section, so use a private copy for the exception list.
                    $copyPath=Join-Path $stage 'applicationHost.config'
                    $document=[xml]::new()
                    $document.XmlResolver=$null
                    $document.Load($configPath)
                    $copiedAncm=$document.SelectSingleNode("/configuration/location[@path='$($inputs.SiteName)']/system.webServer/aspNetCore")
                    $copiedAncm.RemoveAttribute('lockAttributes')
                    $copiedAncm.SetAttribute('lockAllAttributesExcept','stdoutLogEnabled')
                    $document.Save($copyPath)
                    [IO.File]::WriteAllText($webConfig,$explicitTimeout)
                    $copyManager=[Microsoft.Web.Administration.ServerManager]::new($copyPath)
                    try {
                        $copySite=$copyManager.Sites[$inputs.SiteName]
                        { Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($copyManager,$copySite,$stage) } |
                            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage "*site-locked ANCM attribute 'shutdownTimeLimit'*"
                        $copyAncm=$copyManager.GetApplicationHostConfiguration().GetSection('system.webServer/aspNetCore',$copySite.Name)
                        $copyAncm.SetMetadata('lockAllAttributesExcept','stdoutLogEnabled,shutdownTimeLimit')
                        Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($copyManager,$copySite,$stage)
                        [IO.File]::WriteAllText($webConfig,'<configuration><system.webServer><aspNetCore processPath="dotnet" /></system.webServer></configuration>')
                        { Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($copyManager,$copySite,$stage) } |
                            Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage "*site-locked ANCM attribute 'processPath'*"
                    } finally { $copyManager.Dispose() }
                    $copiedAncm.RemoveAttribute('lockAllAttributesExcept')
                    $copiedAncm.ParentNode.ParentNode.SetAttribute('overrideMode','Deny')
                    $document.Save($copyPath)
                    $copyManager=[Microsoft.Web.Administration.ServerManager]::new($copyPath)
                    try {
                        $copySite=$copyManager.Sites[$inputs.SiteName]
                        $copyAncm=$copyManager.GetApplicationHostConfiguration().GetSection('system.webServer/aspNetCore',$copySite.Name)
                        Write-Information "Native ANCM whole-section lock at site scope reported OverrideModeEffective=$($copyAncm.OverrideModeEffective) and IsLocked=$($copyAncm.IsLocked)." -InformationAction Continue
                        [string]$copyAncm.OverrideModeEffective | Should -BeExactly 'Deny'
                        [string]$copyAncm.GetMetadata('lockAttributes') | Should -BeNullOrEmpty
                        [string]$copyAncm.GetMetadata('lockAllAttributesExcept') | Should -BeNullOrEmpty
                        $published=Get-TestWebConfig
                        foreach ($candidate in @($published,($published -creplace '<aspNetCore [^>]+ />','<aspNetCore />'))) {
                            [IO.File]::WriteAllText($webConfig,$candidate)
                            { Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($copyManager,$copySite,$stage) } |
                                Should -Throw -ErrorId 'Clc.IisSettings*' -ExpectedMessage '*locks the entire ANCM section*Remove the aspNetCore declaration*'
                        }
                        [IO.File]::WriteAllText($webConfig,($published -creplace '<aspNetCore [^>]+ />',''))
                        Invoke-TestPrivate Assert-ClcAncmAttributeLocks @($copyManager,$copySite,$stage)
                    } finally { $copyManager.Dispose() }
                    (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $boundHash
                    Write-Information 'Native ANCM preflight checked whole-section locks, named attributes, exception lists, inheritance and configSource rejection.' -InformationAction Continue
                    $environment=@($resources.pool.GetCollection('environmentVariables') | Where-Object { $_.IsLocallyStored })
                    @($environment | ForEach-Object { $_['name'] }) | Should -Be @('ASPNETCORE_ENVIRONMENT')
                    $environment[0]['value'] | Should -BeExactly $settings.RuntimeEnvironment
                }
                Write-Information "Native Initialize. Site ID $siteId, site getter $siteState (reported $expectedSiteState), pool getter $poolState, $($resources.site.Bindings.Count) bindings, both startup flags disabled and zero dedicated workers." -InformationAction Continue
            } finally { $manager.Dispose() }

            if ($Configured) {
                Assert-NativeProbeDirectory $layout.root $runtimeSid Traverse None
                foreach ($grant in $grants.GetEnumerator()) {
                    Assert-NativeProbeDirectory (Join-Path $layout.root $grant.Key) $runtimeSid $grant.Value
                }
                foreach ($path in @($layout.deployment,$layout.inbox)) { Assert-NativeProbeDirectory $path }
            } else { foreach ($path in $paths) { Assert-NativeProbeDirectory $path } }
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
            if ($CredentialHandoff) {
                $recordHashes=(Get-FileHash -LiteralPath $records).Hash
                $directoryAcls=(Get-Acl -LiteralPath $paths).Sddl
                (Invoke-TestPrivate Test-ClcStorageEntry @($layout.config)) | Should -BeFalse
                $manager=Invoke-TestPrivate Open-ClcIis
                try {
                    $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
                    Invoke-TestPrivate Assert-ClcIisOwnership @($manager,$target,$resources)
                    $resources.site.Id | Should -Be $hostRecord.siteId
                    $model=$resources.pool.ProcessModel
                    [string]$model.IdentityType | Should -BeExactly 'ApplicationPoolIdentity'
                    $model.IdentityType='SpecificUser'
                    $model.UserName=$account
                    if (-not [Clc.Commissioning.Native]::SetIisPassword($model,$password)) { throw 'IIS refused the disposable pool credential.' }
                    # A failed commit can leave either of the two fixture-owned pool identities on disk.
                    $expectedIdentities+='SpecificUser'
                    if (-not [Clc.Commissioning.Native]::CommitIisWithCredential($manager)) { throw 'Could not commit the disposable pool identity.' }
                } finally { $manager.Dispose() }
                Invoke-TestPrivate Write-ClcLocalBytes @($layout.config,[IO.File]::ReadAllBytes($configSource))
                (Get-FileHash -LiteralPath $records).Hash | Should -Be $recordHashes
                (Get-Acl -LiteralPath $paths).Sddl | Should -Be $directoryAcls
            }
            $preservedFiles=$records
            if ($Configured) {
                $manager=Invoke-TestPrivate Open-ClcIis
                try {
                    $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
                    [string]$resources.pool.ProcessModel.IdentityType | Should -BeExactly 'SpecificUser'
                    (Invoke-TestPrivate Resolve-ClcRuntimeSid @($resources.pool.ProcessModel.UserName)) | Should -BeExactly $runtimeSid
                    $resources.pool.ProcessModel.Attributes['password'].IsProtected | Should -BeTrue
                    Assert-NativeProbeBindings $resources.site.Bindings $expectedBindings
                    if ($directCredential) {
                        # Exercise an existing Staging host with legacy dual selectors and administrator tuning.
                        $variables=$resources.pool.GetCollection('environmentVariables')
                        $dotnetSelector=$variables.CreateElement('add')
                        $dotnetSelector['name']='DOTNET_ENVIRONMENT'
                        $dotnetSelector['value']=$settings.RuntimeEnvironment
                        $null=$variables.Add($dotnetSelector)
                        $tuning=$variables.CreateElement('add')
                        $tuning['name']='ASPNETCORE_DETAILEDERRORS'
                        $tuning['value']='false'
                        $null=$variables.Add($tuning)
                        $resources.pool.ManagedRuntimeVersion='v4.0'
                        $resources.pool.ProcessModel.LoadUserProfile=$false
                        $manager.CommitChanges()
                    }
                } finally { $manager.Dispose() }
                (Get-FileHash -LiteralPath $layout.config).Hash | Should -BeExactly $configurationHash
                $runtimeRule=(Get-Acl -LiteralPath $layout.config).GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) |
                    Where-Object { $_.IdentityReference.Value -ceq $runtimeSid }
                $runtimeRule.IsInherited | Should -BeTrue
                $validation=Test-ClcDeploymentHost -ApplicationId $inputs.ApplicationId -TargetId $inputs.TargetId -ExpectedRuntimeAccount $account -RuntimeEnvironment $settings.RuntimeEnvironment
                $validation.status | Should -BeExactly 'ReadyForFirstDeployment' -Because (($validation.findings | ForEach-Object { $_.message }) -join ' ')
                $validation.siteState | Should -BeExactly 'Stopped'
                $validation.poolState | Should -BeExactly 'Stopped'
                $validation.workerCount | Should -Be 0
                $validation.validBindings | Should -Be $expectedBindings.Count
                $preservedFiles+=@($layout.config)
                if ($directCredential) {
                    Assert-NativeKeyRootAccess (Join-Path $TestDrive "key-access-$nonce") $user $password
                    Assert-NativeConfigurationAccess (Join-Path $TestDrive "config-access-$nonce") $user $password
                    $configurationFile=[IO.FileInfo]::new($layout.config)
                    $configAcl=[IO.FileSystemAclExtensions]::GetAccessControl($configurationFile,'Access')
                    $originalConfigAcl=$configAcl.GetSecurityDescriptorBinaryForm()
                    try {
                        $configAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user.SID,'ReadData','Deny'))
                        [IO.FileSystemAclExtensions]::SetAccessControl($configurationFile,$configAcl)
                        $beforeDenyCheck=(Get-Acl -LiteralPath $layout.config).Sddl
                        $iisBeforeDenyCheck=(Get-FileHash -LiteralPath $configPath).Hash
                        $validation=Test-ClcDeploymentHost -ApplicationId $inputs.ApplicationId -TargetId $inputs.TargetId -ExpectedRuntimeAccount $account -RuntimeEnvironment $settings.RuntimeEnvironment
                        $validation.status | Should -BeExactly 'ReadyForFirstDeployment' -Because (($validation.findings | ForEach-Object { $_.message }) -join ' ')
                        (Get-Acl -LiteralPath $layout.config).Sddl | Should -BeExactly $beforeDenyCheck
                        (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisBeforeDenyCheck
                    } finally {
                        $configAcl.SetSecurityDescriptorBinaryForm($originalConfigAcl,'Access')
                        [IO.FileSystemAclExtensions]::SetAccessControl($configurationFile,$configAcl)
                    }
                    Write-Information 'Native direct credential commissioning accepted a user in Administrators and verified runtime grants, protected IIS credentials and ReadyForFirstDeployment.' -InformationAction Continue
                }
            }

            $preservedHashes=(Get-FileHash -LiteralPath $preservedFiles).Hash
            $preservedAcls=(Get-Acl -LiteralPath ($paths+$preservedFiles)).Sddl
            $iisHash=(Get-FileHash -LiteralPath $configPath).Hash
            foreach ($operation in 'Preview','Initialize') {
                $repeat=@(Initialize-ClcDeploymentHost -Operation $operation @inputs @settings)
                $repeat.Count | Should -Be 1
                $repeat[0].status | Should -BeExactly 'AlreadyInitialized'
                (Get-FileHash -LiteralPath $preservedFiles).Hash | Should -Be $preservedHashes
                (Get-Acl -LiteralPath ($paths+$preservedFiles)).Sddl | Should -Be $preservedAcls
                (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisHash
            }
            if ($directCredential) {
                $repeatSettings=$settings.Clone()
                $repeatSettings.Remove('RuntimeCredential')
                (Initialize-ClcDeploymentHost -Operation Initialize @inputs @repeatSettings).status | Should -BeExactly 'AlreadyInitialized'
                (Get-FileHash -LiteralPath $preservedFiles).Hash | Should -Be $preservedHashes
                (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisHash
            }
            if ($CredentialHandoff) {
                $runner=[Security.Principal.SecurityIdentifier]::new((Invoke-TestPrivate Get-ClcCallerSid))
                $changed=@($layout.application,(Split-Path -Parent $layout.config),$layout.inbox,$layout.deployment,$layout.hostRecord)
                $original=@{}
                foreach ($path in $changed) { $original[$path]=(Get-Acl -LiteralPath $path).GetSecurityDescriptorBinaryForm() }
                Add-LocalGroupMember -SID $adminGroup -Member $user -ErrorAction Stop
                try {
                    (Get-LocalGroupMember -SID $adminGroup -ErrorAction Stop).SID.Value | Should -Contain $runtimeSid
                    (Invoke-TestPrivate Resolve-ClcRuntimeSid @($account)) | Should -BeExactly $runtimeSid
                    $grant=[Security.AccessControl.FileSystemAccessRule]::new($user.SID,
                        'FullControl','ContainerInherit, ObjectInherit','None','Allow')
                    foreach ($path in $changed[0..3]) {
                        $directory=[IO.DirectoryInfo]::new($path)
                        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($directory,'Access')
                        $acl.SetAccessRule($grant)
                        [IO.FileSystemAclExtensions]::SetAccessControl($directory,$acl)
                    }
                    $hostFile=[IO.FileInfo]::new($layout.hostRecord)
                    $acl=[IO.FileSystemAclExtensions]::GetAccessControl($hostFile,'Access, Owner')
                    $acl.SetOwner($runner)
                    $unknown=[Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-3001')
                    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($unknown,'Write','Allow'))
                    [IO.FileSystemAclExtensions]::SetAccessControl($hostFile,$acl)
                    (Get-Acl -LiteralPath $layout.hostRecord).GetOwner([Security.Principal.SecurityIdentifier]) | Should -Be $runner
                    $broaderAcls=(Get-Acl -LiteralPath ($paths+$preservedFiles)).Sddl
                    $validation=Test-ClcDeploymentHost -ApplicationId $inputs.ApplicationId -TargetId $inputs.TargetId -ExpectedRuntimeAccount $account -RuntimeEnvironment $settings.RuntimeEnvironment
                    $validation.status | Should -BeExactly 'ReadyForFirstDeployment' -Because (($validation.findings | ForEach-Object { $_.message }) -join ' ')
                    $validation.workerCount | Should -Be 0
                    (Initialize-ClcDeploymentHost -Operation Initialize @inputs @settings).status | Should -BeExactly 'AlreadyInitialized'
                    (Get-Acl -LiteralPath ($paths+$preservedFiles)).Sddl | Should -Be $broaderAcls
                    (Get-FileHash -LiteralPath $preservedFiles).Hash | Should -Be $preservedHashes
                    (Get-FileHash -LiteralPath $configPath).Hash | Should -BeExactly $iisHash
                    Write-Information 'Native validation accepted broader grants and an administrator-group runtime account while preserving existing ACLs, ownership, records and stopped IIS state.' -InformationAction Continue
                } finally {
                    foreach ($path in $changed) {
                        $entry=Get-Item -LiteralPath $path
                        $acl=[IO.FileSystemAclExtensions]::GetAccessControl($entry,'Access')
                        $acl.SetSecurityDescriptorBinaryForm($original[$path],'Access')
                        [IO.FileSystemAclExtensions]::SetAccessControl($entry,$acl)
                    }
                    Remove-LocalGroupMember -SID $adminGroup -Member $user -ErrorAction Stop
                }
            }
            Write-Information 'Native Initialize verified all protected directories and both record contracts, including the actual IIS site ID and empty state. Repeated Preview and Initialize returned AlreadyInitialized with unchanged records and IIS configuration.' -InformationAction Continue
        } finally {
            try {
                Remove-NativeProbe $target $nonce $layout.root $runtimeSid $expectedBindings $configurationHash -ExpectedIdentities $expectedIdentities
                Assert-NativeProbeAbsent $layout $target
                Assert-NativeTlsRegistrations $expectedBindings $false
            } finally {
                if ($null -ne $trust) { if ($null -ne $certificate) { $trust.Remove($certificate) }; $trust.Dispose() }
                if ($null -ne $certificate) { Remove-Item -LiteralPath "Cert:\LocalMachine\My\$thumbprint" -DeleteKey; $certificate.Dispose() }
                if ($hasLogon) { [Clc.Test.BatchLogon]::Set($user.SID,$false) }
                if ($null -ne $user) { Remove-LocalUser -SID $user.SID }
                if ($null -ne $password) { $password.Dispose() }
            }
            Write-Information 'Native IIS qualification cleanup verified the test site, pool, namespace and HTTP.sys registrations are absent.' -InformationAction Continue
        }
        if ($CredentialHandoff) {
            Write-Information 'Native manual credential handoff verified HTTPS initialization with ApplicationPoolIdentity and runtime grants, locally configured protected SpecificUser credentials, ReadyForFirstDeployment, unchanged repeats, and scoped cleanup.' -InformationAction Continue
        }
    }

    It 'observes inherited selectors and provisions dedicated overrides with native IIS configuration' {
        if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
            throw 'Native IIS configuration qualification requires the designated disposable GitHub-hosted runner.'
        }
        Invoke-TestPrivate Assert-ClcPlatform
        $native=Invoke-TestPrivate Open-ClcIis
        $native.Dispose()
        $nonce=[guid]::NewGuid().ToString('N')
        $id="env-ci-$nonce"
        $work=[IO.Directory]::CreateDirectory((Join-Path $TestDrive $id)).FullName
        $nativePath=Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
        $nativeHash=(Get-FileHash -LiteralPath $nativePath).Hash
        $copyPath=Join-Path $work 'applicationHost.config'
        [IO.File]::Copy($nativePath,$copyPath)
        $manager=[Microsoft.Web.Administration.ServerManager]::new($copyPath)
        try {
            $defaults=$manager.ApplicationPoolDefaults.GetCollection('environmentVariables')
            foreach ($item in @{ASPNETCORE_ENVIRONMENT='Production';DOTNET_ENVIRONMENT='Production';DOTNET_gcServer='1'}.GetEnumerator()) {
                $entry=$defaults.CreateElement('add')
                $entry['name']=$item.Key
                $entry['value']=$item.Value
                $null=$defaults.Add($entry)
            }
            $manager.CommitChanges()
        } finally { $manager.Dispose() }

        Mock Open-ClcIis -ModuleName Clc.Deployment { [Microsoft.Web.Administration.ServerManager]::new($copyPath) }
        Mock Get-ClcMachineEnvironment -ModuleName Clc.Deployment {}
        $copyHash=(Get-FileHash -LiteralPath $copyPath).Hash
        $preview=Initialize-ClcDeploymentHost -Operation Preview -ApplicationId $id -TargetId $id -RuntimeEnvironment Staging -AncmShutdownSeconds 60
        $preview.status | Should -BeExactly 'Preview' -Because (($preview.findings | ForEach-Object { $_.message }) -join ' ')
        (Get-FileHash -LiteralPath $copyPath).Hash | Should -BeExactly $copyHash

        $application=[IO.Directory]::CreateDirectory((Join-Path $work 'Application')).FullName
        $target=@{siteName=$id;applicationPoolName=$id;applicationRoot=$application}
        $manager=[Microsoft.Web.Administration.ServerManager]::new($copyPath)
        try {
            $resources=Invoke-TestPrivate Add-ClcIisResources @($manager,$target)
            $ancm=Invoke-TestPrivate Get-ClcIisAncmConfiguration @($manager,$resources.site)
            $ancm | Should -BeNullOrEmpty
            (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) | Should -BeNullOrEmpty
            # Use the empty fixture ANCM collection to exercise pool defaults before commissioning.
            $ancm=$manager.GetApplicationHostConfiguration().GetSection('system.webServer/aspNetCore',$id)
            (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Production')) | Should -BeNullOrEmpty
            (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) |
                Should -BeLike '*IIS application pool defaults*specifies ''Production''*'
            Invoke-TestPrivate Set-ClcIisCommissioning @($manager,$resources,$preview.iis)
            $entry=$ancm.GetCollection('environmentVariables').CreateElement('environmentVariable')
            $entry['name']='ASPNETCORE_ENVIRONMENT'
            $entry['value']='Production'
            $null=$ancm.GetCollection('environmentVariables').Add($entry)
            $manager.CommitChanges()
        } finally { $manager.Dispose() }

        $webConfig=Join-Path $application 'web.config'
        [IO.File]::WriteAllText($webConfig,'<configuration><system.webServer><aspNetCore processPath="dotnet" /></system.webServer></configuration>')
        $manager=[Microsoft.Web.Administration.ServerManager]::new($copyPath)
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
            Invoke-TestPrivate Assert-ClcIisCommissioning @($manager,$resources,$preview.iis)
            $variables=$resources.pool.GetCollection('environmentVariables')
            @($variables | Where-Object { $_.IsLocallyStored } | ForEach-Object { $_['name'] }) | Should -Be @('ASPNETCORE_ENVIRONMENT')
            $defaults=$manager.ApplicationPoolDefaults.GetCollection('environmentVariables')
            ($defaults | Where-Object { $_['name'] -eq 'ASPNETCORE_ENVIRONMENT' })['value'] | Should -BeExactly 'Production'
            ($defaults | Where-Object { $_['name'] -eq 'DOTNET_ENVIRONMENT' })['value'] | Should -BeExactly 'Production'
            ($defaults | Where-Object { $_['name'] -eq 'DOTNET_gcServer' })['value'] | Should -BeExactly '1'
            $ancm=Invoke-TestPrivate Get-ClcIisAncmConfiguration @($manager,$resources.site)
            ($ancm.GetCollection('environmentVariables') | Where-Object { $_['name'] -eq 'ASPNETCORE_ENVIRONMENT' })['value'] | Should -BeExactly 'Production'
            (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) | Should -BeNullOrEmpty
        } finally { $manager.Dispose() }

        [IO.File]::WriteAllText($webConfig,'<configuration><system.webServer><aspNetCore processPath="dotnet"><environmentVariables><clear /><environmentVariable name="ASPNETCORE_ENVIRONMENT" value="Staging" /></environmentVariables></aspNetCore></system.webServer></configuration>')
        $manager=[Microsoft.Web.Administration.ServerManager]::new($copyPath)
        try {
            $resources=Invoke-TestPrivate Get-ClcIisResources @($manager,$target)
            $ancm=Invoke-TestPrivate Get-ClcIisAncmConfiguration @($manager,$resources.site)
            ($ancm.GetCollection('environmentVariables') | Where-Object { $_['name'] -eq 'ASPNETCORE_ENVIRONMENT' })['value'] | Should -BeExactly 'Staging'
            (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Staging')) | Should -BeNullOrEmpty
            (Invoke-TestPrivate Get-ClcIisEnvironmentMismatch @($manager,$resources,$ancm,'Production')) | Should -BeNullOrEmpty
        } finally { $manager.Dispose() }
        (Get-FileHash -LiteralPath $nativePath).Hash | Should -BeExactly $nativeHash
        Write-Information 'Native IIS exposed inherited pool and ANCM selectors, local pool overrides, and an application ANCM collection override without writes to the host configuration.' -InformationAction Continue
    }

    It 'blocks an orphan location observed by the native IIS API in an isolated configuration copy' {
        if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
            throw 'Native IIS qualification requires the designated disposable GitHub-hosted runner.'
        }
        Invoke-TestPrivate Assert-ClcPlatform
        $nonce=[guid]::NewGuid().ToString('N')
        $target=@{ApplicationId="location-ci-$nonce";TargetId="location-ci-$nonce";
            SiteName="orphan-ci-$nonce";ApplicationPoolName="orphan-ci-$nonce"}
        $layout=Invoke-TestPrivate Get-ClcHostLayout @($target.ApplicationId)
        Assert-NativeProbeAbsent $layout $target

        # The native site removal API also removes its location. Model a retained entry in scratch.
        $nativePath=Join-Path ([Environment]::SystemDirectory) 'inetsrv\config\applicationHost.config'
        $nativeHash=(Get-FileHash -LiteralPath $nativePath).Hash
        $copyPath=Join-Path $TestDrive 'applicationHost.config'
        $document=[xml]::new()
        $document.XmlResolver=$null
        $document.Load($nativePath)
        $location=$document.CreateElement('location')
        $location.SetAttribute('path',$target.SiteName)
        $location.InnerXml='<system.webServer><security><authentication><anonymousAuthentication enabled="false" /></authentication></security></system.webServer>'
        $null=$document.DocumentElement.AppendChild($location)
        $document.Save($copyPath)
        $copyHash=(Get-FileHash -LiteralPath $copyPath).Hash
        Mock Open-ClcIis -ModuleName Clc.Deployment { [Microsoft.Web.Administration.ServerManager]::new($copyPath) }

        Assert-NativeProbeAbsent $layout $target -RetainedLocation
        $blocked=Initialize-ClcDeploymentHost -Operation Preview @target
        $blocked.status | Should -BeExactly 'Blocked' -Because ($blocked.findings.message -join ' ')
        $blocked.findings.code | Should -BeExactly 'Clc.ExistingResources'
        { Initialize-ClcDeploymentHost -Operation Initialize @target } | Should -Throw -ErrorId 'Clc.ExistingResources*'
        Assert-NativeProbeAbsent $layout $target -RetainedLocation
        (Get-FileHash -LiteralPath $copyPath).Hash | Should -BeExactly $copyHash
        (Get-FileHash -LiteralPath $nativePath).Hash | Should -BeExactly $nativeHash
        Write-Information 'Native retained IIS location blocked Preview and Initialize with unchanged IIS configuration and no scaffold.' -InformationAction Continue
    }
}
