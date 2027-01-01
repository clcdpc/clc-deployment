if ($null -eq ('Clc.Commissioning.Native' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Net;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace Clc.Commissioning {
    public static class Native {
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool LogonUser(string user, string domain, IntPtr password, int logonType, int provider, out SafeAccessTokenHandle token);

        public static bool VerifyCredential(string user, string domain, SecureString password, int logonType, string sid) {
            var secret=Marshal.SecureStringToGlobalAllocUnicode(password);
            try {
                if (!LogonUser(user,domain,secret,logonType,0,out var token)) return false;
                using (token)
                using (var identity=new WindowsIdentity(token.DangerousGetHandle()))
                    return identity.User.Value==sid;
            } finally { Marshal.ZeroFreeGlobalAllocUnicode(secret); }
        }

        public static bool SetIisPassword(object model, SecureString password) {
            var secret=Marshal.SecureStringToGlobalAllocUnicode(password);
            try {
                // The native IIS provider encrypts this schema attribute when it serializes the pool.
                model.GetType().GetProperty("Password").SetValue(model,Marshal.PtrToStringUni(secret));
                return true;
            } catch { return false; }
            finally { Marshal.ZeroFreeGlobalAllocUnicode(secret); }
        }

        public static bool CommitIisWithCredential(object manager) {
            try { manager.GetType().GetMethod("CommitChanges",Type.EmptyTypes).Invoke(manager,null); return true; }
            catch { return false; }
        }

        [StructLayout(LayoutKind.Sequential)] private struct IpQuery {
            public int Type;
            public IntPtr Address;
            public uint Token;
        }
        // x64 HTTP_SERVICE_CONFIG_SSL_SNI_QUERY, including the inline SOCKADDR_STORAGE.
        [StructLayout(LayoutKind.Explicit,Size=152)] private struct SniQuery {
            [FieldOffset(0)] public int Type;
            [FieldOffset(8)] public short Family;
            [FieldOffset(10)] public short Port;
            [FieldOffset(136)] public IntPtr Host;
            [FieldOffset(144)] public uint Token;
        }
        // x64 HTTP_SERVICE_CONFIG_SSL_CCS_QUERY uses an inline wildcard IPv4 address and port.
        [StructLayout(LayoutKind.Explicit,Size=144)] private struct CcsQuery {
            [FieldOffset(0)] public int Type;
            [FieldOffset(8)] public short Family;
            [FieldOffset(10)] public short Port;
            [FieldOffset(136)] public uint Token;
        }
        [DllImport("httpapi.dll")] private static extern uint HttpInitialize(uint version, uint flags, IntPtr reserved);
        [DllImport("httpapi.dll")] private static extern uint HttpTerminate(uint flags, IntPtr reserved);
        [DllImport("httpapi.dll")] private static extern uint HttpQueryServiceConfiguration(IntPtr service, int id,
            ref IpQuery input, uint size, IntPtr output, uint available, out uint needed, IntPtr overlapped);
        [DllImport("httpapi.dll")] private static extern uint HttpQueryServiceConfiguration(IntPtr service, int id,
            ref SniQuery input, uint size, IntPtr output, uint available, out uint needed, IntPtr overlapped);
        [DllImport("httpapi.dll")] private static extern uint HttpQueryServiceConfiguration(IntPtr service, int id,
            ref CcsQuery input, uint size, IntPtr output, uint available, out uint needed, IntPtr overlapped);

        private static bool IsRegistered(uint result) {
            if (result==2) return false; // ERROR_FILE_NOT_FOUND with an exact query.
            if (result==0 || result==122 || result==234) return true; // Found, with no output buffer supplied.
            throw new Win32Exception((int)result);
        }

        public static bool HasTlsRegistration(IPAddress address, int port, string host, bool expectSni=false) {
            const uint config=2; // HTTP_INITIALIZE_CONFIG
            const int ipCertificate=1, sniCertificate=5, ccsCertificate=6, scopedCcsCertificate=11;
            uint result=HttpInitialize(2,config,IntPtr.Zero); // HTTPAPI_VERSION 2.0
            if (result!=0) throw new Win32Exception((int)result);
            try {
                var networkPort=IPAddress.HostToNetworkOrder(unchecked((short)port));
                if (!string.IsNullOrEmpty(host)) {
                    var name=Marshal.StringToHGlobalUni(host);
                    try {
                        var query=new SniQuery { Family=2, Port=networkPort, Host=name };
                        uint size=(uint)Marshal.SizeOf<SniQuery>();
                        if (IsRegistered(HttpQueryServiceConfiguration(IntPtr.Zero,sniCertificate,ref query,size,IntPtr.Zero,0,out _,IntPtr.Zero)) != expectSni
                            || IsRegistered(HttpQueryServiceConfiguration(IntPtr.Zero,scopedCcsCertificate,ref query,size,IntPtr.Zero,0,out _,IntPtr.Zero)))
                            return true;
                    } finally { Marshal.FreeHGlobal(name); }
                    var ccs=new CcsQuery { Family=2, Port=networkPort };
                    return IsRegistered(HttpQueryServiceConfiguration(IntPtr.Zero,ccsCertificate,ref ccs,(uint)Marshal.SizeOf<CcsQuery>(),IntPtr.Zero,0,out _,IntPtr.Zero));
                }
                var socket=new IPEndPoint(address,port).Serialize();
                var bytes=new byte[socket.Size];
                for (int i=0;i<bytes.Length;i++) bytes[i]=socket[i];
                var storage=GCHandle.Alloc(bytes,GCHandleType.Pinned);
                try {
                    var query=new IpQuery { Address=storage.AddrOfPinnedObject() };
                    return IsRegistered(HttpQueryServiceConfiguration(IntPtr.Zero,ipCertificate,ref query,(uint)Marshal.SizeOf<IpQuery>(),IntPtr.Zero,0,out _,IntPtr.Zero));
                } finally { storage.Free(); }
            } finally { HttpTerminate(config,IntPtr.Zero); }
        }
    }
}
'@
}

function Get-ClcCommissioningBinding {
    param([object[]] $Bindings)
    if ($null -eq $Bindings) { return }
    if ($Bindings.Count -gt 16) { Stop-ClcError Clc.HttpsBinding 'Supply at most 16 dedicated HTTPS bindings.' }
    foreach ($entry in $Bindings) {
        try {
            $keys=@('hostname','certificateThumbprint')
            foreach ($optional in @('port','address','sni','certificateStore')) { if ($entry.Contains($optional)) { $keys+=$optional } }
            Assert-ClcObject $entry $keys
            Assert-ClcText $entry.hostname 254
            Assert-ClcText $entry.certificateThumbprint 40 '\A[0-9A-Fa-f]{40}\z'
            $port=443
            $ip='*'
            $sni=$true
            $store='My'
            if ($entry.Contains('port')) { Assert-ClcInteger $entry.port 1 65535; $port=[int]$entry.port }
            if ($entry.Contains('address')) { Assert-ClcText $entry.address 64; $ip=$entry.address }
            if ($entry.Contains('sni')) { Assert-ClcBoolean $entry.sni; $sni=$entry.sni }
            if ($entry.Contains('certificateStore')) { Assert-ClcText $entry.certificateStore 64 '\A[a-zA-Z0-9]+\z'; $store=$entry.certificateStore }
            $name=ConvertTo-ClcBindingHostname $entry.hostname
            if (-not $name) { throw 'DNS hostname required.' }
            $address=[ipaddress]::Any
            if ($ip -cne '*') {
                if (-not [ipaddress]::TryParse($ip,[ref]$address) -or $address.ToString() -ine $ip -or $address.IsIPv4MappedToIPv6 -or $ip.Contains('%')) {
                    throw 'Use a canonical local IP address.'
                }
                if ($address.AddressFamily -eq 'InterNetworkV6') { $ip="[$ip]" }
            }
            [pscustomobject]@{Host=$name;Protocol='https';EndPoint=[Net.IPEndPoint]::new($address,$port);SslFlags=[int]$sni;
                BindingInformation="${ip}:${port}:$name";CertificateStoreName=$store;CertificateHash=[Convert]::FromHexString($entry.certificateThumbprint)}
        } catch {
            Stop-ClcError Clc.HttpsBinding 'Supply each HTTPS hostname and a 40-digit certificate thumbprint. Check the optional port, canonical IP address, SNI boolean and certificate store.'
        }
    }
}

function Get-ClcBindingPlan {
    param($Manager,[string] $SiteName,[string] $Hostname,[object[]] $HttpsBindings,$Site,[switch] $Verify)
    if (-not $Hostname) {
        $bindings=@(Get-ClcCommissioningBinding $HttpsBindings)
        $snapshot=Get-ClcIisBindingSnapshot $Manager @{Name=$SiteName;Bindings=$bindings} -Planning
        if ($snapshot.findings.Count) { Stop-ClcError Clc.HttpsBinding ($snapshot.findings.message -join ' ') }
        foreach ($binding in $bindings) { Assert-ClcTlsRegistrationAvailable $binding }
        return @{bindings=$bindings;snapshot=$snapshot}
    }

    # Model the desired pair separately from IIS. Preview must never set a certificate on a live binding.
    $http=@{Protocol='http';Host=$Hostname;BindingInformation="*:80:$Hostname";EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,80)
        SslFlags=0;CertificateHash=$null;CertificateStoreName=$null}
    $tls=@{Protocol='https';Host=$Hostname;BindingInformation="*:443:$Hostname";EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,443)
        SslFlags=1;CertificateHash=$null;CertificateStoreName='My'}
    $hasHttp=$false
    $hasTls=$false
    if ($null -ne $Site) {
        if ($null -eq $Site.Bindings) { Stop-ClcError Clc.HttpsBinding 'Could not inspect the recorded IIS bindings.' }
        foreach ($entry in $Site.Bindings) {
            if (-not $hasHttp -and $entry.Protocol -ieq 'http' -and $entry.BindingInformation -ieq $http.BindingInformation) {
                $hasHttp=$true
            } elseif (-not $hasTls -and $entry.Protocol -ieq 'https' -and $entry.BindingInformation -ieq $tls.BindingInformation -and
                ([int]$entry.SslFlags -band 3) -eq 1) {
                $hasTls=$true
                $tls.SslFlags=[int]$entry.SslFlags
                $tls.CertificateHash=$entry.CertificateHash
                $tls.CertificateStoreName=$entry.CertificateStoreName
                if (($tls.CertificateHash -or $tls.CertificateStoreName) -and $tls.CertificateStoreName -ine 'My') {
                    Stop-ClcError Clc.HttpsBinding "Verify the certificate store for '$Hostname'. Expected LocalMachine\My."
                }
            } else {
                Stop-ClcError Clc.HttpsBinding "Unexpected binding on '$SiteName'. ConfigureHttps accepts only HTTP '*:80:$Hostname' and SNI HTTPS '*:443:$Hostname'. Inspect IIS."
            }
        }
    }
    if ($Verify -and (-not $hasHttp -or -not $hasTls)) {
        Stop-ClcError Clc.HttpsBinding 'Could not verify both committed HTTP and SNI HTTPS bindings.'
    }
    foreach ($other in $Manager.Sites) {
        if ($other.Name -ieq $SiteName) { continue }
        foreach ($listener in $other.Bindings) {
            if ($listener.Protocol -ieq 'http' -and $listener.EndPoint.Port -eq 80 -and
                (ConvertTo-ClcBindingHostname $listener.Host) -ceq $Hostname) {
                Stop-ClcError Clc.HttpsBinding "Resolve the conflicting HTTP binding for '$Hostname' on port 80 on another site."
            }
        }
    }
    $assigned=[bool]$tls.CertificateHash
    Assert-ClcTlsRegistrationAvailable $tls -ExpectSni:$assigned
    if (-not $assigned -and -not $Verify) {
        $certificate=Resolve-ClcHttpsCertificate $Hostname -AllowMissing
        if ($certificate) {
            $tls.CertificateHash=[Convert]::FromHexString($certificate.thumbprint)
            $tls.CertificateStoreName='My'
        }
    }
    $bindings=@($http,$tls)
    $snapshot=Get-ClcIisBindingSnapshot $Manager @{Name=$SiteName;Bindings=$bindings} -Planning -Hostname $Hostname -AllowUnassigned
    if ($snapshot.findings.Count) { Stop-ClcError Clc.HttpsBinding ($snapshot.findings.message -join ' ') }
    $summary=$snapshot.https
    $summary.httpAction=if ($hasHttp) { 'Preserve' } else { 'Create' }
    $summary.action=if ($hasTls) { 'Preserve' } else { 'Create' }
    $summary.certificateAction=if ($assigned) { 'Preserve' } elseif ($tls.CertificateHash) { 'Assign' } else { 'Defer' }
    return @{bindings=$bindings;snapshot=$snapshot;changes=(-not $hasHttp -or -not $hasTls -or $summary.certificateAction -eq 'Assign')}
}

function Assert-ClcInitialBindingState {
    param($Manager,$Resources,$State)
    if ($null -ne $State.pending -or $null -ne $State.current) {
        Stop-ClcError Clc.InvalidState 'ConfigureHttps requires a host with no deployed release or pending attempt. Inspect deployment history and resolve recovery first.'
    }
    Assert-ClcMaintenanceState $Manager $Resources 'ConfigureHttps'
}

function Assert-ClcMaintenanceState {
    param($Manager,$Resources,[string] $Operation)
    $unbound=$Resources.site.Bindings.Count -eq 0
    $iis=Get-ClcIisState $Manager $Resources -UnboundInitialization:$unbound
    if ($iis.siteAutoStart -or $iis.poolAutoStart -or $iis.workerCount -or $iis.poolState -cne 'Stopped' -or
        ($iis.siteState -cne 'Stopped' -and (-not $unbound -or $iis.siteState -cne 'Unavailable'))) {
        Stop-ClcError Clc.IisStateUnknown "$Operation requires a stopped pool and site with automatic startup disabled and no workers. Only an unbound site may be Unavailable."
    }
}

function Get-ClcExistingHttps {
    param($Manager,$Site,[string] $Hostname,$Plan)
    if ($null -eq $Plan) {
        $snapshot=Get-ClcIisBindingSnapshot $Manager $Site -Hostname $Hostname
        if ($snapshot.findings.Count) { Stop-ClcError Clc.HttpsBinding ($snapshot.findings.message -join ' ') }
        return $snapshot.https
    }
    $observed=Get-ClcBindingPlan $Manager $Site.Name $Hostname -Site $Site -Verify
    $summary=$observed.snapshot.https
    $expected=$Plan.snapshot.https
    if ($summary.certificateThumbprint -cne $expected.certificateThumbprint -or $observed.bindings[1].SslFlags -ne $Plan.bindings[1].SslFlags) {
        Stop-ClcError Clc.HttpsBinding 'The committed HTTPS binding differs from the commissioning plan. Inspect IIS and HTTP.sys.'
    }
    if ($expected.httpAction -eq 'Create') { $summary.httpAction='Created' }
    if ($expected.action -eq 'Create') { $summary.action='Created' }
    if ($expected.certificateAction -eq 'Assign') { $summary.certificateAction='Assigned' }
    return $summary
}

function Add-ClcPlannedBindings {
    param($Site,$Plan,$Target,[string] $Hostname,$State)
    if ($Hostname) {
        # Reopen IIS independently of the staged changes and repeat discovery before Bindings.Add.
        $live=Open-ClcIis
        try {
            $resources=Get-ClcIisResources $live $Target
            if ($null -ne $State) {
                Assert-ClcIisOwnership $live $Target $resources
                Assert-ClcIisPhysicalIsolation $live $Target
                if ($resources.site.Id -ne $Target.siteId) {
                    Stop-ClcError Clc.HttpsBinding 'The site or binding list changed. Inspect IIS and repeat Preview.'
                }
                Assert-ClcInitialBindingState $live $resources $State
            } elseif ($null -ne $resources.site -or $null -ne $resources.pool) {
                Stop-ClcError Clc.IisConflict 'The site or pool appeared during commissioning. Inspect IIS.'
            }
            $current=Get-ClcBindingPlan $live $Target.siteName $Hostname -Site $resources.site
            $expected=$Plan.snapshot.https
            foreach ($field in 'httpAction','action','certificateAction','certificateThumbprint') {
                if ($current.snapshot.https[$field] -cne $expected[$field] -or $current.bindings[1].SslFlags -ne $Plan.bindings[1].SslFlags) {
                    Stop-ClcError Clc.HttpsBinding 'Binding or certificate selection changed during commissioning. Inspect IIS and the store and repeat Preview.'
                }
            }
        } finally { $live.Dispose() }
        if ($expected.httpAction -eq 'Create') { $null=$Site.Bindings.Add($Plan.bindings[0].BindingInformation,'http') }
        $tls=$Plan.bindings[1]
        if ($expected.certificateAction -eq 'Assign') {
            Assert-ClcTlsRegistrationAvailable $tls
            if ($expected.action -eq 'Create') {
                $null=$Site.Bindings.Add($tls.BindingInformation,$tls.CertificateHash,$tls.CertificateStoreName,$tls.SslFlags)
            } else {
                Register-ClcSniCertificate $tls
            }
        } elseif ($expected.action -eq 'Create') {
            $binding=$Site.Bindings.Add($tls.BindingInformation,'https')
            $binding.SslFlags=$tls.SslFlags
        }
        return
    }
    foreach ($binding in $Plan.bindings) {
        Assert-ClcTlsRegistrationAvailable $binding
        $null=$Site.Bindings.Add($binding.BindingInformation,$binding.CertificateHash,$binding.CertificateStoreName,$binding.SslFlags)
    }
}

function Register-ClcSniCertificate {
    param($Binding)
    # Setting certificate properties on a persisted binding can leave HTTP.sys unchanged.
    # Add only, using the IIS application ID. A competing registration must never be updated.
    $netsh=Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    $options=@(
        if ($Binding.SslFlags -band 4) { 'disablehttp2=enable' }
        if ($Binding.SslFlags -band 8) { 'disableocspstapling=enable' }
        if ($Binding.SslFlags -band 16) { 'disablequic=enable' }
        if ($Binding.SslFlags -band 32) { 'disabletls13=enable' }
        if ($Binding.SslFlags -band 64) { 'disablelegacytls=enable' }
    )
    try {
        $hash=[Convert]::ToHexString($Binding.CertificateHash)
        $null=& $netsh http add sslcert "hostnameport=$($Binding.Host):443" "certhash=$hash" 'certstorename=MY' 'appid={4dc3e181-e14b-4a21-b022-59fc669b0914}' @options 2>&1
        if ($LASTEXITCODE -ne 0) { throw 'Registration failed.' }
    } catch {
        Stop-ClcError Clc.HttpsBinding "Could not add the HTTP.sys SNI registration for '$($Binding.Host)' on port 443. Check netsh access, the private key and listener ownership."
    }
}

function Assert-ClcTlsRegistrationAvailable {
    param($Binding,[switch] $ExpectSni)
    try {
        $port=$Binding.EndPoint.Port
        $address=$Binding.EndPoint.Address
        $ips=@($address,[ipaddress]::Any,[ipaddress]::IPv6Any)
        if ($address.Equals([ipaddress]::Any) -or $address.Equals([ipaddress]::IPv6Any)) { $ips+=@(Get-ClcLocalUnicastAddresses) }
        $occupied=[Clc.Commissioning.Native]::HasTlsRegistration($address,$port,$Binding.Host,[bool]$ExpectSni)
        foreach ($ip in ($ips | Sort-Object -Property { $_.ToString() } -Unique)) {
            if ($occupied) { break }
            $occupied=[Clc.Commissioning.Native]::HasTlsRegistration($ip,$port,$null)
        }
    } catch { Stop-ClcError Clc.HttpsBinding 'Could not inspect the existing HTTP.sys TLS registrations. Check them locally before commissioning HTTPS.' }
    if ($occupied) { Stop-ClcError Clc.HttpsBinding 'The HTTP.sys TLS registrations differ from the expected IIS ownership. Check hostname, IP and Centralized Certificate Store entries and resolve the ownership conflict before commissioning.' }
}

function Set-ClcIisCommissioning {
    param($Manager,$Resources,$Plan)
    $hostConfig=$Manager.GetApplicationHostConfiguration()
    $site=$Resources.site
    $pool=$Resources.pool
    try {
        $app=$site.Applications['/']
        $pool.StartMode=$Plan.poolStartMode
        $app['preloadEnabled']=$Plan.preloadEnabled
        if ($null -ne $Plan.poolShutdownSeconds) { $pool.ProcessModel.ShutdownTimeLimit=[TimeSpan]::FromSeconds($Plan.poolShutdownSeconds) }
        if ($null -ne $Plan.poolIdleSeconds) { $pool.ProcessModel.IdleTimeout=[TimeSpan]::FromSeconds($Plan.poolIdleSeconds) }
        $anonymous=$hostConfig.GetSection('system.webServer/security/authentication/anonymousAuthentication',$site.Name)
        $anonymous['enabled']=$Plan.anonymousAuthentication
        if ($Plan.anonymousAuthentication) { $anonymous['userName']='' }
        $ancm=$hostConfig.GetSection('system.webServer/aspNetCore',$site.Name)
        $ancm['hostingModel']='inprocess'
        if ($null -ne $Plan.ancmShutdownSeconds) {
            $ancm.OverrideMode='Allow'
            $ancm['shutdownTimeLimit']=$Plan.ancmShutdownSeconds
            if ($Plan.lockAncmShutdown) {
                $locks=@(([string]$ancm.GetMetadata('lockAttributes')).Split(',').Trim() | Where-Object { $_ })
                if ($locks -inotcontains 'shutdownTimeLimit') { $ancm.SetMetadata('lockAttributes',(($locks+@('shutdownTimeLimit')) -join ',')) }
            }
        }
    } catch {
        $cause=$_.Exception.GetBaseException()
        Stop-ClcError Clc.IisSettings ('Could not prepare the pool, site authentication or ASP.NET Core Module policy (0x{0:X8}). Check IIS feature registration and site configuration locks.' -f $cause.HResult)
    }
    if ($Plan.preloadEnabled -or $null -ne $Plan.applicationInitializationEnabled) {
        try {
            $modules=$hostConfig.GetSection('system.webServer/modules',$site.Name).GetCollection()
            if (-not @($modules | Where-Object { $_['name'] -ceq 'ApplicationInitializationModule' }).Count) { throw 'Application Initialization module missing.' }
            $warmup=$hostConfig.GetSection('system.webServer/applicationInitialization',$site.Name)
            if ($null -ne $Plan.applicationInitializationEnabled) { $warmup['doAppInitAfterRestart']=$Plan.applicationInitializationEnabled }
        } catch { Stop-ClcError Clc.IisPrerequisite 'Install the IIS Application Initialization role service (Web-AppInit) and enable its module for the selected site before requesting preload or application initialization.' }
    }
    if ($Plan.runtimeEnvironment) {
        try {
            $variables=$pool.GetCollection('environmentVariables')
            $element=$variables.CreateElement('add')
            $element['name']='ASPNETCORE_ENVIRONMENT'
            $element['value']=$Plan.runtimeEnvironment
            $null=$variables.Add($element)
        } catch { Stop-ClcError Clc.IisEnvironment "Could not set ASP.NET Core environment '$($Plan.runtimeEnvironment)' on the new IIS application pool '$($pool.Name)'. Check the pool environment settings in IIS Manager." }
    }
}

function Assert-ClcIisCommissioning {
    param($Manager,$Resources,$Plan)
    $site=$Resources.site
    $pool=$Resources.pool
    $app=$site.Applications['/']
    $config=$Manager.GetApplicationHostConfiguration()
    $anonymous=$config.GetSection('system.webServer/security/authentication/anonymousAuthentication',$site.Name)
    $ancm=$config.GetSection('system.webServer/aspNetCore',$site.Name)
    if (-not (Test-ClcIisPoolSettings $pool) -or $pool.ManagedRuntimeVersion -cne '' -or
        -not $pool.ProcessModel.LoadUserProfile -or $pool.ProcessModel['setProfileEnvironment'] -ne $true -or
        [string]$pool.StartMode -cne $Plan.poolStartMode -or $app['preloadEnabled'] -ne $Plan.preloadEnabled -or
        $app['serviceAutoStartEnabled'] -ne $false -or [string]$pool.ProcessModel.IdentityType -cne $Plan.initialIdentity -or
        $anonymous['enabled'] -ne $Plan.anonymousAuthentication -or ($Plan.anonymousAuthentication -and $anonymous['userName']) -or
        [string]$ancm['hostingModel'] -ine 'inprocess' -or
        ($null -ne $Plan.poolShutdownSeconds -and $pool.ProcessModel.ShutdownTimeLimit.TotalSeconds -ne $Plan.poolShutdownSeconds) -or
        ($null -ne $Plan.poolIdleSeconds -and $pool.ProcessModel.IdleTimeout.TotalSeconds -ne $Plan.poolIdleSeconds) -or
        ($null -ne $Plan.ancmShutdownSeconds -and $ancm['shutdownTimeLimit'] -ne $Plan.ancmShutdownSeconds) -or
        ($Plan.lockAncmShutdown -and ([string]$ancm.GetMetadata('lockAttributes')).Split(',').Trim() -inotcontains 'shutdownTimeLimit')) {
        Stop-ClcError Clc.IisSettings 'Could not verify the new pool settings, site authentication or ASP.NET Core Module policy.'
    }
    if ($null -ne $Plan.applicationInitializationEnabled -and
        $config.GetSection('system.webServer/applicationInitialization',$site.Name)['doAppInitAfterRestart'] -ne $Plan.applicationInitializationEnabled) {
        Stop-ClcError Clc.IisSettings 'Could not verify the site Application Initialization setting.'
    }
    if ($Plan.runtimeEnvironment) {
        $variables=$pool.GetCollection('environmentVariables')
        if (@($variables | Where-Object { $_.IsLocallyStored -and
            [string]::Equals($_['name'],'ASPNETCORE_ENVIRONMENT',[StringComparison]::OrdinalIgnoreCase) -and
            [string]::Equals($_['value'],$Plan.runtimeEnvironment,[StringComparison]::Ordinal) }).Count -ne 1) {
            Stop-ClcError Clc.IisEnvironment 'Could not verify ASPNETCORE_ENVIRONMENT on the new IIS application pool.'
        }
    }
}

function Set-ClcIisSpecificIdentity {
    param($Pool,[pscredential] $Credential,[string] $Sid,[int] $LogonType,[switch] $Preview)
    try {
        $model=$Pool.ProcessModel
        if (-not $model.Attributes['password'].Schema.IsEncrypted) { throw 'IIS password encryption is unavailable.' }
        $account=([Security.Principal.SecurityIdentifier]::new($Sid)).Translate([Security.Principal.NTAccount]).Value
        $model.IdentityType='SpecificUser'
        $model.UserName=$account
        if (-not $Preview) {
            $parts=$account.Split('\',2)
            if (-not [Clc.Commissioning.Native]::VerifyCredential($parts[1],$parts[0],$Credential.Password,$LogonType,$Sid) -or
                -not [Clc.Commissioning.Native]::SetIisPassword($model,$Credential.Password)) { throw 'IIS credential preflight failed.' }
        }
    } catch {
        Stop-ClcError Clc.RuntimeCredential 'IIS could not prepare the runtime credential. Verify the password, account status, configured Batch or Service logon right and IIS password encryption locally.'
    }
}

function Read-ClcCommissioningConfiguration {
    param([string] $Path)
    $stream=$null
    try {
        $stream=Open-ClcReadFile $Path
        $file=Read-ClcStream $stream 4194304 ([Diagnostics.Stopwatch]::StartNew()) -Capture -Seconds 30
        $options=[Text.Json.JsonDocumentOptions]::new()
        $options.MaxDepth=64
        $options.CommentHandling='Skip'
        $options.AllowTrailingCommas=$true
        $offset=if ($file.bytes.Length -ge 3 -and $file.bytes[0] -eq 239 -and $file.bytes[1] -eq 187 -and $file.bytes[2] -eq 191) { 3 } else { 0 }
        $json=[Text.UTF8Encoding]::new($false,$true).GetString($file.bytes,$offset,$file.bytes.Length-$offset)
        $document=[Text.Json.JsonDocument]::Parse($json,$options)
        try { if ($document.RootElement.ValueKind -ne 'Object') { throw 'An application configuration object is required.' } }
        finally { $document.Dispose() }
        return @{bytes=$file.bytes;sha256=$file.sha256}
    } catch { Stop-ClcError Clc.ConfigurationInvalid 'Supply a reviewed, readable local NTFS configuration file with a UTF-8 JSON object of at most 4 MiB.' }
    finally { if ($null -ne $stream) { $stream.Dispose() } }
}
