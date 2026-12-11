BeforeAll {
    . "$PSScriptRoot/Support.ps1"
    if ($null -eq ('Clc.Test.LocalHealthPeer' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Net.Security;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
namespace Clc.Test {
    public sealed class LocalHealthPeer : IDisposable {
        private TcpListener listener; private CancellationTokenSource cancel=new CancellationTokenSource(10000);
        private Task work; private X509Certificate2 certificate; private RSA key;
        public int Port, Requests; public bool ReceivedHttp; public string Sni, Host;
        public X509Certificate2 Certificate => certificate;
        public LocalHealthPeer(bool tls) : this(tls,IPAddress.Loopback,0,"probe.invalid","{}") {}
        public LocalHealthPeer(bool tls, IPAddress address, int port, string hostname, string body) {
            listener=new TcpListener(address,port); listener.Start(); Port=((IPEndPoint)listener.LocalEndpoint).Port;
            if (tls) {
                key=RSA.Create(2048);
                var request=new CertificateRequest("CN=clc-untrusted-loopback-fixture",key,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1);
                var names=new SubjectAlternativeNameBuilder(); names.AddDnsName(hostname); request.CertificateExtensions.Add(names.Build());
                request.CertificateExtensions.Add(new X509BasicConstraintsExtension(true,false,0,true));
                using var generated=request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-1),DateTimeOffset.UtcNow.AddMinutes(5));
                // Schannel needs a usable private key container for the test server.
                certificate=X509CertificateLoader.LoadPkcs12(generated.Export(X509ContentType.Pkcs12),null,X509KeyStorageFlags.DefaultKeySet);
            }
            work=Task.Run(async()=> {
                try {
                    while (!cancel.IsCancellationRequested) {
                        using var client=await listener.AcceptTcpClientAsync(cancel.Token);
                        if (!tls) { await Task.Delay(10000,cancel.Token); return; }
                        using (var stream=new SslStream(client.GetStream(),false)) {
                            await stream.AuthenticateAsServerAsync(new SslServerAuthenticationOptions {
                                ServerCertificateSelectionCallback=(_,host)=>{ Sni=host; return certificate; },EnabledSslProtocols=SslProtocols.Tls12|SslProtocols.Tls13
                            },cancel.Token);
                            using var reader=new StreamReader(stream,Encoding.ASCII,leaveOpen:true);
                            ReceivedHttp=await reader.ReadLineAsync(cancel.Token)=="GET /health/ready HTTP/1.1";
                            Requests++;
                            string line;
                            while (!String.IsNullOrEmpty(line=await reader.ReadLineAsync(cancel.Token))) {
                                if (line.StartsWith("Host: ",StringComparison.OrdinalIgnoreCase)) Host=line.Substring(6);
                            }
                            var bytes=Encoding.UTF8.GetBytes(body);
                            var headers=Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: "+bytes.Length+"\r\n\r\n");
                            await stream.WriteAsync(headers,cancel.Token);
                            await stream.WriteAsync(bytes,cancel.Token);
                        }
                    }
                } catch (OperationCanceledException) {} catch (AuthenticationException) {} catch (System.IO.IOException) {} catch (ObjectDisposedException) {}
            });
        }
        public void Dispose() {
            cancel.Cancel(); listener.Stop();
            try { if (!work.Wait(6000)) throw new System.IO.IOException("Owned loopback peer did not exit."); }
            finally { certificate?.Dispose(); key?.Dispose(); cancel.Dispose(); }
        }
    }
}
'@
    }
    function New-TestRoutes($Peers) {
        $routes=[Collections.Generic.SortedDictionary[string,ipaddress[]]]::new([StringComparer]::Ordinal)
        foreach ($peer in $Peers) { $routes.Add("https://probe.invalid:$($peer.Port)/health/ready",@([ipaddress]::Loopback)) }
        return ,$routes
    }
    function Read-TestPeer($Handler,$Peers,$Uri) {
        # Trust this fixture only in this client. Platform hostname and revocation checks still run.
        $chain=[Security.Cryptography.X509Certificates.X509ChainPolicy]::new()
        $chain.TrustMode='CustomRootTrust'
        $chain.RevocationMode='Online'
        foreach ($peer in $Peers) { $null=$chain.CustomTrustStore.Add($peer.Certificate) }
        $Handler.SslOptions.CertificateChainPolicy=$chain
        $client=[Net.Http.HttpClient]::new($Handler)
        $client.Timeout=[TimeSpan]::FromSeconds(5)
        try {
            $response=$client.GetAsync($Uri).GetAwaiter().GetResult()
            try { return [Clc.Lifecycle.V2.Native]::HealthResponse($response,[Threading.CancellationToken]::None).GetAwaiter().GetResult() }
            finally { $response.Dispose() }
        } finally { $client.Dispose() }
    }
}
Describe 'Readiness deadline' -Tag EnvironmentTiming {
    It 'retries and records unsuccessful endpoints when exact readiness expires' {
        $ready=Get-Content -Raw -LiteralPath (Join-Path $script:FixtureRoot 'readiness.json') | ConvertFrom-Json
        $manifest=@{applicationId=$ready.applicationId;releaseId=$ready.releaseId;source=@{commit=$ready.sourceCommit}}
        $config=@{revision=$ready.configurationRevision;runtimeEnvironment=$ready.runtimeEnvironment}
        $ready.runtimeEnvironment='Staging'
        $wrongEnvironment=[Text.Encoding]::UTF8.GetBytes(($ready | ConvertTo-Json))
        $endpoints=[ordered]@{'https://alias.invalid/health/ready'=@([ipaddress]::Loopback)
            'https://probe.invalid/health/ready'=@([ipaddress]::Loopback)}
        $context=@{bindings=@{endpoints=$endpoints;configured=2;valid=2};readiness=$null}
        $diagnosticPath=Join-Path $TestDrive 'readiness.json'

        $testClock=[pscustomobject]@{ElapsedMilliseconds=112000L}
        $testClock | Add-Member ScriptProperty Elapsed { [TimeSpan]::FromMilliseconds($this.ElapsedMilliseconds) }
        Mock Start-ClcReadinessClock -ModuleName Clc.Deployment { $testClock }
        Mock Start-Sleep -ModuleName Clc.Deployment { $testClock.ElapsedMilliseconds+=$Milliseconds }
        Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
            if ($Round -gt 1) { throw 'Unexpected readiness probe after expiry.' }
            if ($Round -eq 1) { $testClock.ElapsedMilliseconds=120000L }
            @{Accepted=$false;Status='Timeout'}
            @{Accepted=$true;Status='';Bytes=$wrongEnvironment}
        }

        { Invoke-TestPrivate Wait-ClcApplicationReady @($context,$manifest,$config,$diagnosticPath) } |
            Should -Throw -ErrorId 'Clc.ReadinessFailed*'
        Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 2 -Exactly
        Should -Invoke Invoke-ClcReadinessRequests -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter { $Round -eq 1 }
        Should -Invoke Start-Sleep -ModuleName Clc.Deployment -Times 1 -Exactly -ParameterFilter { $Milliseconds -eq 2000 }
        $testClock.ElapsedMilliseconds | Should -Be 120000

        $report=Get-Content -Raw -LiteralPath $diagnosticPath | ConvertFrom-Json
        $report.counts.verified | Should -Be 0
        $report.counts.unsuccessful | Should -Be 2
        $report.counts.failures.IdentityMismatch | Should -Be 1
        $report.counts.failures.Timeout | Should -Be 1
        $report.endpoints.'https://alias.invalid/health/ready' | Should -BeExactly 'Timeout'
        $report.endpoints.'https://probe.invalid/health/ready' | Should -BeExactly 'IdentityMismatch'
    }
}

Describe 'Production HTTPS client against bounded test-owned loopback peers without IIS or trust-store changes' {
    It 'rejects a self-signed loopback TLS certificate before sending application HTTP' {
        $peer=[Clc.Test.LocalHealthPeer]::new($true)
        try {
            $response=[Clc.Lifecycle.V2.Native]::ProbeAll((New-TestRoutes $peer),5000)[0]
            $response.Status | Should -Be 'TlsFailure'
            $response.Accepted | Should -BeFalse; $response.Bytes.Length | Should -Be 0
        } finally { $peer.Dispose() }
        $peer.ReceivedHttp | Should -BeFalse
    }
    It 'classifies several concurrent stalled peers within one cancellation window' {
        $peers=@(1..4 | ForEach-Object { [Clc.Test.LocalHealthPeer]::new($false) })
        $clock=[Diagnostics.Stopwatch]::StartNew()
        try {
            $results=[Clc.Lifecycle.V2.Native]::ProbeAll((New-TestRoutes $peers),1000)
            $results.Count | Should -Be 4
            @($results | Where-Object Status -ne Timeout).Count | Should -Be 0
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 3.5
        } finally { foreach ($peer in $peers) { $peer.Dispose() } }
    }
    It 'cancels an unresponsive loopback TLS peer within the fixed per-request budget' {
        $peer=[Clc.Test.LocalHealthPeer]::new($false); $clock=[Diagnostics.Stopwatch]::StartNew()
        try {
            $response=[Clc.Lifecycle.V2.Native]::ProbeAll((New-TestRoutes $peer),5000)[0]
            $response.Accepted | Should -BeFalse; $response.Bytes.Length | Should -Be 0
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 12
        } finally { $peer.Dispose() }
    }
    It 'preserves the TLS name, HTTP Host and port over an approved <_> connection' -ForEach @('127.0.0.1','::1') {
        $address=[ipaddress]$_
        $body=Get-Content -Raw -LiteralPath (Join-Path $script:FixtureRoot 'readiness.json')
        $peer=[Clc.Test.LocalHealthPeer]::new($true,$address,0,'cutover.invalid',$body)
        try {
            $uri=[uri]"https://cutover.invalid:$($peer.Port)/health/ready"
            $handler=[Clc.Lifecycle.V2.Native]::ReadinessHandler($uri,@($address))
            $result=Read-TestPeer $handler $peer $uri
            $result.Accepted | Should -BeTrue
            [Text.Encoding]::UTF8.GetString($result.Bytes) | Should -BeExactly $body
            $peer.Sni | Should -BeExactly 'cutover.invalid'
            $peer.Host | Should -BeExactly "cutover.invalid:$($peer.Port)"
        } finally { $peer.Dispose() }
    }
    It 'rejects a trusted fixture certificate for a different DNS name' {
        $peer=[Clc.Test.LocalHealthPeer]::new($true)
        try {
            $uri=[uri]"https://other.invalid:$($peer.Port)/health/ready"
            $handler=[Clc.Lifecycle.V2.Native]::ReadinessHandler($uri,@([ipaddress]::Loopback))
            { Read-TestPeer $handler $peer $uri } | Should -Throw
            $peer.Sni | Should -Be 'other.invalid'
            $peer.ReceivedHttp | Should -BeFalse
        } finally { $peer.Dispose() }
    }
    It 'qualifies another address of the same wildcard binding after a local identity mismatch' {
        $body=Get-Content -Raw -LiteralPath (Join-Path $script:FixtureRoot 'readiness.json')
        $ready=$body | ConvertFrom-Json
        $manifest=@{applicationId=$ready.applicationId;releaseId=$ready.releaseId;source=@{commit=$ready.sourceCommit}}
        $config=@{revision=$ready.configurationRevision;runtimeEnvironment=$ready.runtimeEnvironment}
        $ready.releaseId='older'
        $first=[Clc.Test.LocalHealthPeer]::new($true,[ipaddress]::Loopback,0,'wildcard.invalid',($ready | ConvertTo-Json))
        try {
            $second=[Clc.Test.LocalHealthPeer]::new($true,[ipaddress]'127.0.0.2',$first.Port,'wildcard.invalid',$body)
            try {
                Mock Get-ClcLocalUnicastAddresses -ModuleName Clc.Deployment { [ipaddress]::Loopback; [ipaddress]'127.0.0.2' }
                Mock Test-ClcBindingCertificate -ModuleName Clc.Deployment { $true }
                $binding=@{Protocol='https';Host='wildcard.invalid';BindingInformation="*:$($first.Port):wildcard.invalid";SslFlags=1
                    CertificateHash=[byte[]](42);CertificateStoreName='My';EndPoint=[Net.IPEndPoint]::new([ipaddress]::Any,$first.Port)}
                $site=@{Name='fixture';Bindings=@($binding)}
                $snapshot=Invoke-TestPrivate Get-ClcIisBindingSnapshot @(@{Sites=@($site)},$site)
                $snapshot.valid | Should -Be 1
                $context=@{bindings=$snapshot;readiness=$null}
                Mock Invoke-ClcReadinessRequests -ModuleName Clc.Deployment {
                    $uri=@($Endpoints.Keys)[0]
                    $handler=[Clc.Lifecycle.V2.Native]::ReadinessHandler($uri,$Endpoints[$uri],$Round)
                    Read-TestPeer $handler @($first,$second) $uri
                }
                Mock Get-ClcLiveIisState -ModuleName Clc.Deployment { @{siteState='Started';poolState='Started';workerCount=1} }
                Mock Write-ClcLocalBytes -ModuleName Clc.Deployment {}
                Mock Start-Sleep -ModuleName Clc.Deployment {}
                $null=Invoke-TestPrivate Wait-ClcApplicationReady @($context,$manifest,$config,'fixture')
                $context.readiness.verified | Should -Be 1
                $first.Requests | Should -Be 1
                $second.Requests | Should -Be 1
            } finally { $second.Dispose() }
        } finally { $first.Dispose() }
    }
    It 'rotates past a stalled TCP listener on the next bounded probe round' {
        $stalled=[Clc.Test.LocalHealthPeer]::new($false)
        try {
            $tls=[Clc.Test.LocalHealthPeer]::new($true,[ipaddress]'127.0.0.2',$stalled.Port,'probe.invalid','{}')
            try {
                $routes=New-TestRoutes $stalled
                $routes[@($routes.Keys)[0]]=@([ipaddress]::Loopback,[ipaddress]'127.0.0.2')
                [Clc.Lifecycle.V2.Native]::ProbeAll($routes,500,0)[0].Status | Should -Be 'Timeout'
                [Clc.Lifecycle.V2.Native]::ProbeAll($routes,5000,1)[0].Status | Should -Be 'TlsFailure'
                $tls.Sni | Should -Be 'probe.invalid'
            } finally { $tls.Dispose() }
        } finally { $stalled.Dispose() }
    }
    It 'cannot use a healthy DNS destination when the selected local binding is unhealthy' {
        $body=Get-Content -Raw -LiteralPath (Join-Path $script:FixtureRoot 'readiness.json')
        $ready=$body | ConvertFrom-Json
        $manifest=@{applicationId=$ready.applicationId;releaseId=$ready.releaseId;source=@{commit=$ready.sourceCommit}}
        $config=@{revision=$ready.configurationRevision;runtimeEnvironment=$ready.runtimeEnvironment}
        # Two loopback addresses stand in for the old DNS destination and the new target.
        $old=[Clc.Test.LocalHealthPeer]::new($true,[ipaddress]::Loopback,0,'localhost',$body)
        try {
            $uri=[uri]"https://localhost:$($old.Port)/health/ready"
            $dns=[Net.Http.SocketsHttpHandler]::new()
            $dns.UseProxy=$false
            $oldResult=Read-TestPeer $dns $old $uri
            Invoke-TestPrivate Test-ClcReadinessIdentity @($oldResult.Bytes,$manifest,$config) | Should -BeTrue
            $ready.configurationRevision='previous'
            $targetIp=[ipaddress]'127.0.0.2'
            [Net.Dns]::GetHostAddresses('localhost') | Should -Not -Contain $targetIp
            $target=[Clc.Test.LocalHealthPeer]::new($true,$targetIp,$old.Port,'localhost',($ready | ConvertTo-Json))
            try {
                $pinned=[Clc.Lifecycle.V2.Native]::ReadinessHandler($uri,@($targetIp))
                $localResult=Read-TestPeer $pinned @($old,$target) $uri
                $target.ReceivedHttp | Should -BeTrue
                Invoke-TestPrivate Test-ClcReadinessIdentity @($localResult.Bytes,$manifest,$config) | Should -BeFalse
            } finally { $target.Dispose() }
            $routes=[Collections.Generic.SortedDictionary[string,ipaddress[]]]::new()
            $routes.Add($uri.AbsoluteUri,@($targetIp))
            $failed=[Clc.Lifecycle.V2.Native]::ProbeAll($routes,5000)[0]
            $failed.Status | Should -Be 'LocalConnectionFailure'
            $failed.Accepted | Should -BeFalse
            $old.Requests | Should -Be 1
        } finally { $old.Dispose() }
    }
}
