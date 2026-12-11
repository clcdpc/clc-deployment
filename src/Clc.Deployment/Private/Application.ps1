if ($null -eq ('Clc.Lifecycle.V2.Native' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Diagnostics;
using System.Threading.Tasks;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Security.Cryptography.X509Certificates;
using System.Threading;
namespace Clc.Lifecycle.V2 {
    public sealed record Captured(byte[] Bytes, bool Overflow);
    public sealed record ProcessOutput(byte[] Bytes, bool Overflow, int ExitCode);
    public sealed class HealthOutput { public byte[] Bytes=Array.Empty<byte>(); public bool Accepted; public string Status="InvalidResponse"; }
    public static class Native {
        private static async Task<Captured> Read(Stream source, int limit) {
            using var buffer = new MemoryStream();
            var chunk=new byte[4096];
            int count;
            while ((count=await source.ReadAsync(chunk,0,chunk.Length))>0) {
                if (buffer.Length+count>limit) return new Captured(Array.Empty<byte>(),true);
                buffer.Write(chunk,0,count);
            }
            return new Captured(buffer.ToArray(),false);
        }

        public static ProcessOutput Run(string executable, string[] args, int limit, int milliseconds) {
            var info=new ProcessStartInfo(executable) { UseShellExecute=false, CreateNoWindow=true,
                RedirectStandardOutput=true, RedirectStandardError=true,
                WorkingDirectory=Path.GetDirectoryName(Path.IsPathFullyQualified(args[0]) ? args[0] : executable) };
            info.Environment.Clear();
            var windows=Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            info.Environment["SystemRoot"]=windows;
            info.Environment["WINDIR"]=windows;
            foreach (var arg in args) info.ArgumentList.Add(arg);
            using var process=Process.Start(info) ?? throw new IOException("Could not start the helper.");
            var clock=Stopwatch.StartNew();
            try {
                var stdout=Read(process.StandardOutput.BaseStream,limit);
                var stderr=Read(process.StandardError.BaseStream,limit);
                if (!Task.WhenAll(stdout,stderr).Wait(milliseconds) ||
                    !process.WaitForExit(Math.Max(0,milliseconds-(int)clock.ElapsedMilliseconds)))
                    throw new TimeoutException("Helper exceeded its time limit.");
                return new ProcessOutput(stdout.Result.Bytes,stdout.Result.Overflow || stderr.Result.Overflow,process.ExitCode);
            } finally {
                if (!process.HasExited) {
                    process.Kill(entireProcessTree:true);
                    if (!process.WaitForExit(5000)) throw new TimeoutException("Helper did not exit after termination.");
                }
            }
        }

        public static SocketsHttpHandler ReadinessHandler(Uri uri, IPAddress[] addresses, int round=0) {
            if (uri.Scheme!="https" || uri.HostNameType!=UriHostNameType.Dns || uri.AbsolutePath!="/health/ready" ||
                uri.UserInfo!="" || uri.Query!="" || uri.Fragment!="" || addresses.Length==0) throw new IOException("Invalid readiness endpoint.");
            return new SocketsHttpHandler {
                AllowAutoRedirect=false, UseCookies=false, UseProxy=false,
                SslOptions={ CertificateRevocationCheckMode=X509RevocationMode.Online },
                ConnectCallback=async (context,token)=> {
                    if (context.DnsEndPoint.Host!=uri.IdnHost || context.DnsEndPoint.Port!=uri.Port) throw new IOException("Unexpected readiness endpoint.");
                    // A TCP listener can accept and then fail TLS or return the wrong release.
                    for (int i=0;i<addresses.Length;i++) {
                        var address=addresses[(round+i)%addresses.Length];
                        token.ThrowIfCancellationRequested();
                        if (address.Equals(IPAddress.Any) || address.Equals(IPAddress.IPv6Any)) throw new IOException("Expected a unicast address.");
                        var socket=new Socket(address.AddressFamily,SocketType.Stream,ProtocolType.Tcp) { NoDelay=true };
                        try {
                            // Binding the source to the same IP fails if it is no longer local.
                            socket.Bind(new IPEndPoint(address,0));
                            await socket.ConnectAsync(new IPEndPoint(address,uri.Port),token).ConfigureAwait(false);
                            return new NetworkStream(socket,ownsSocket:true);
                        } catch (SocketException) { socket.Dispose(); }
                        catch { socket.Dispose(); throw; }
                    }
                    throw new IOException("Could not connect to the local binding.");
                }
            };
        }
        public static async Task<HealthOutput> HealthResponse(HttpResponseMessage response, CancellationToken token) {
            var type=response.Content.Headers.ContentType;
            if (response.StatusCode!=HttpStatusCode.OK) return new HealthOutput { Status=$"HTTP{(int)response.StatusCode}" };
            if (type==null || !String.Equals(type.MediaType,"application/json",StringComparison.OrdinalIgnoreCase) ||
                (type.CharSet!=null && !String.Equals(type.CharSet,"utf-8",StringComparison.OrdinalIgnoreCase)) ||
                type.Parameters.Count>1 || (type.Parameters.Count==1 && type.CharSet==null) ||
                response.Headers.Location!=null || response.Headers.WwwAuthenticate.Count>0 || response.Headers.Contains("Set-Cookie") ||
                response.Headers.CacheControl==null || !response.Headers.CacheControl.NoStore ||
                (response.Headers.Age.HasValue && response.Headers.Age.Value>TimeSpan.Zero) || response.Content.Headers.ContentLength>4096) return new HealthOutput();
            using (var stream=await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false))
            using (var memory=new MemoryStream()) {
                var chunk=new byte[1024]; int n;
                while ((n=await stream.ReadAsync(chunk,0,chunk.Length,token).ConfigureAwait(false))>0) {
                    if (memory.Length+n>4096) return new HealthOutput();
                    memory.Write(chunk,0,n);
                }
                return new HealthOutput { Accepted=true, Bytes=memory.ToArray() };
            }
        }
        private static async Task<HealthOutput> Probe(string address, IPAddress[] local, int round, CancellationToken token) {
            var uri=new Uri(address);
            using var client=new HttpClient(ReadinessHandler(uri,local,round)) { Timeout=Timeout.InfiniteTimeSpan };
            try {
                using var request=new HttpRequestMessage(HttpMethod.Get,uri);
                request.Headers.CacheControl=new System.Net.Http.Headers.CacheControlHeaderValue { NoStore=true, NoCache=true };
                request.Headers.Accept.ParseAdd("application/json");
                using var response=await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,token).ConfigureAwait(false);
                return await HealthResponse(response,token).ConfigureAwait(false);
            } catch (OperationCanceledException) { return new HealthOutput { Status="Timeout" }; }
            catch (HttpRequestException e) {
                return new HealthOutput { Status=e.HttpRequestError switch {
                    HttpRequestError.SecureConnectionError => "TlsFailure",
                    HttpRequestError.ConnectionError => "LocalConnectionFailure",
                    _ => "Unreachable"
                } };
            } catch (IOException) { return new HealthOutput { Status="Unreachable" }; }
        }
        public static HealthOutput[] ProbeAll(SortedDictionary<string,IPAddress[]> endpoints, int milliseconds, int round=0) {
            if (endpoints.Count<1 || milliseconds<1 || milliseconds>5000) throw new ArgumentOutOfRangeException();
            using var cancel=new CancellationTokenSource(milliseconds);
            var tasks=new List<Task<HealthOutput>>(endpoints.Count);
            foreach (var endpoint in endpoints) tasks.Add(Probe(endpoint.Key,endpoint.Value,round,cancel.Token));
            return Task.WhenAll(tasks).GetAwaiter().GetResult();
        }
    }
}
'@
}


function Invoke-ClcApplicationValidation {
    param($Context,$Manifest,[string] $Stage)
    if (-not $Manifest.validateConfiguration) { return }
    try {
        $dll=Join-Path $Stage $Manifest.entryPoint
        $arguments=[string[]]@($dll,'--validate-deployment','--configuration-path',$Context.layout.config,'--environment',$Context.environment)
        $output=[Clc.Lifecycle.V2.Native]::Run($Context.dotnet,$arguments,8192,30000)
        if ($output.Overflow) { throw 'Validator output exceeded its limit.' }
        $validation=Read-ClcJson $output.Bytes 'application-validation'
    } catch {
        Stop-ClcError Clc.ConfigurationInvalid "The optional validator '$($Manifest.entryPoint)' did not complete with a valid result within 30 seconds. Check application validation and '$($Context.layout.config)'."
    }
    if (-not $validation.valid) {
        Stop-ClcError Clc.ConfigurationInvalid "Application validation reported '$($validation.diagnostic)' for '$($Context.layout.config)'. Correct the named setting or prerequisite and retry."
    }
    if ($output.ExitCode -ne 0) {
        Stop-ClcError Clc.ConfigurationInvalid "The optional validator '$($Manifest.entryPoint)' reported success but exited with code $($output.ExitCode)."
    }
}

function Invoke-ClcReadinessRequests {
    param($Endpoints,[int] $Milliseconds,[int] $Round)
    return [Clc.Lifecycle.V2.Native]::ProbeAll($Endpoints,$Milliseconds,$Round)
}

function Test-ClcReadinessIdentity {
    param([byte[]] $Bytes,$Manifest,[string] $Environment)
    try {
        $ready=Read-ClcJson $Bytes readiness
        return $ready.applicationId -ceq $Manifest.applicationId -and $ready.releaseId -ceq $Manifest.releaseId -and
            $ready.sourceCommit -ceq $Manifest.source.commit -and $ready.runtimeEnvironment -ceq $Environment
    } catch { return $false }
}

function Start-ClcReadinessClock {
    [Diagnostics.Stopwatch]::StartNew()
}

function Wait-ClcApplicationReady {
    param($Context,$Manifest)
    $clock=Start-ClcReadinessClock
    $endpoints=$Context.bindings.endpoints
    $statuses=[ordered]@{}
    $round=0
    Write-Host "Checking HTTPS readiness for $($Manifest.releaseId) on $($Context.target.siteName)."
    do {
        $budget=[Math]::Min(5000,120000-$clock.ElapsedMilliseconds)
        if ($budget -le 0) { break }
        $responses=@(Invoke-ClcReadinessRequests $endpoints $budget $round)
        $round++
        $i=0
        $exact=$false
        foreach ($uri in $endpoints.Keys) {
            $response=$responses[$i++]
            if ($response.Accepted) {
                $matches=Test-ClcReadinessIdentity $response.Bytes $Manifest $Context.environment
                $statuses[$uri]=if ($matches) {'Verified'} else {'IdentityMismatch'}
                $exact=$exact -or $matches
            } else { $statuses[$uri]=$response.Status }
        }
        if ($exact) {
            $iis=Get-ClcLiveIisState $Context
            if ($iis.siteState -ceq 'Started' -and $iis.poolState -ceq 'Started' -and $iis.workerCount -eq 1) {
                $Context.readiness=$statuses
                return $iis
            }
        }
        if ($clock.ElapsedMilliseconds -lt 118000) { Start-Sleep -Milliseconds 2000 }
    } while ($clock.ElapsedMilliseconds -lt 120000)
    $summary=($statuses.GetEnumerator() | ForEach-Object {"$($_.Key) [$($_.Value)]"}) -join ', '
    Stop-ClcError Clc.ReadinessFailed "Expected release '$($Manifest.releaseId)' commit '$($Manifest.source.commit)' in '$($Context.environment)' with one IIS worker. Last local HTTPS results: $summary. Check the application and IIS startup logs."
}
