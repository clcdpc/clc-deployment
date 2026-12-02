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
    public sealed class Captured { public byte[] Bytes; public bool Overflow; }
    public sealed class Running { public Process Process; public Task<Captured> Output, Errors; }
    public sealed class ValidationOutput { public byte[] Bytes; public bool Failed; public bool Overflow; }
    public sealed class HealthOutput { public byte[] Bytes=Array.Empty<byte>(); public bool Accepted; public string Status="InvalidResponse"; }
    public static class Native {
        private static async Task<Captured> Read(Stream source, int limit) {
            using (var buffer = new MemoryStream()) {
                var chunk=new byte[4096]; int n; bool overflow=false;
                while ((n=await source.ReadAsync(chunk,0,chunk.Length))>0) {
                    if (buffer.Length+n>limit) overflow=true;
                    if (!overflow) buffer.Write(chunk,0,n);
                }
                return new Captured { Bytes=buffer.ToArray(), Overflow=overflow };
            }
        }
        private static ProcessStartInfo Info(string executable, string directory) {
            var info=new ProcessStartInfo(executable) { UseShellExecute=false, CreateNoWindow=true,
                RedirectStandardOutput=true, RedirectStandardError=true, WorkingDirectory=directory };
            info.Environment.Clear();
            var windows=Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            info.Environment["SystemRoot"]=windows; info.Environment["WINDIR"]=windows;
            return info;
        }
        private static Running Start(ProcessStartInfo info, int limit) {
            var p=new Process { StartInfo=info };
            try {
                if (!p.Start()) throw new IOException("Helper launch failed.");
                return new Running { Process=p, Output=Read(p.StandardOutput.BaseStream,limit), Errors=Read(p.StandardError.BaseStream,limit) };
            } catch { p.Dispose(); throw; }
        }
        public static Running Validator(string executable, string dll, string configuration, string keys, string environment) {
            if (!String.Equals(Path.GetFileName(executable),"dotnet.exe",StringComparison.OrdinalIgnoreCase) ||
                Path.GetExtension(dll)!=".dll" || (environment!="Production" && environment!="Staging")) throw new IOException("Invalid validator.");
            var info=Info(executable,Path.GetDirectoryName(dll));
            foreach (var arg in new[] {dll,"--validate-deployment","--configuration-path",configuration,"--data-protection-root",keys,"--environment",environment}) info.ArgumentList.Add(arg);
            return Start(info,8192);
        }
        public static ValidationOutput Finish(Running running, int milliseconds) {
            var clock=Stopwatch.StartNew(); var all=Task.WhenAll(running.Output,running.Errors);
            if (!all.Wait(milliseconds)) return new ValidationOutput { Failed=true };
            int remaining=Math.Max(0,milliseconds-(int)clock.ElapsedMilliseconds);
            if (!running.Process.WaitForExit(remaining)) return new ValidationOutput { Failed=true };
            var output=running.Output.GetAwaiter().GetResult(); var errors=running.Errors.GetAwaiter().GetResult();
            return new ValidationOutput { Bytes=output.Bytes, Overflow=output.Overflow || errors.Overflow, Failed=output.Overflow || errors.Overflow || running.Process.ExitCode!=0 };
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
            if (response.StatusCode!=HttpStatusCode.OK || type==null || !String.Equals(type.MediaType,"application/json",StringComparison.OrdinalIgnoreCase) ||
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
            if (endpoints.Count<1 || endpoints.Count>16 || milliseconds<1 || milliseconds>5000) throw new ArgumentOutOfRangeException();
            using var cancel=new CancellationTokenSource(milliseconds);
            var tasks=new List<Task<HealthOutput>>(endpoints.Count);
            foreach (var endpoint in endpoints) tasks.Add(Probe(endpoint.Key,endpoint.Value,round,cancel.Token));
            return Task.WhenAll(tasks).GetAwaiter().GetResult();
        }
    }
}
'@
}


function Start-ClcApplicationValidator {
    param($Context,[string] $Dll)
    return [Clc.Lifecycle.V2.Native]::Validator($Context.dotnet,$Dll,$Context.layout.config,$Context.layout.keys,$Context.environment)
}
function Complete-ClcApplicationValidator {
    param($Running)
    return [Clc.Lifecycle.V2.Native]::Finish($Running,30000)
}
function Assert-ClcHelperExited {
    param($Helper)
    if ($null -eq $Helper -or $Helper.status -ceq 'Exited') { return }
    if ($Helper.status -ceq 'Started' -and (Get-ClcNativeProcessObservation $Helper.processId $Helper.creationUtc) -ceq 'Exited') { return }
    Stop-ClcError Clc.HelperQuiescenceUnknown 'The application validator may still be running. Preserve the attempt and reconcile the process identity before recovery.'
}

function Invoke-ClcApplicationValidation {
    param($Context,$Attempt,$Paths,$Manifest,[string] $Root)
    $null=Get-ClcTreeInventory $Root $Manifest.files -HostContext $Context -Protected:($Root -ine $Context.layout.application)
    Assert-ClcEffectContext $Context
    $running=$null; $identity=$null
    $Attempt.helper=@{status='Intent';processId=$null;creationUtc=$null}
    Write-ClcLocalRecord $Paths.journal $Attempt -Replace
    if ($Attempt.phase -ceq 'PreparingRecovery') {
        try { Sync-ClcLocalRecordVolume $Paths.journal }
        catch {
            Stop-ClcError Clc.RecoveryIntentUnconfirmed 'Could not flush the recovery validator intent to disk. Recovery stopped before launch. Preserve the journal and check the deployment volume.'
        }
    }
    try {
        $running=Start-ClcApplicationValidator $Context (Join-Path $Root $Manifest.validation.entryPoint)
        $identity=Get-ClcProcessIdentity $running.Process
        $Attempt.helper=@{status='Started';processId=$identity.processId;creationUtc=$identity.creationUtc}
        Write-ClcLocalRecord $Paths.journal $Attempt -Replace
        $output=Complete-ClcApplicationValidator $running
    } finally {
        if ($null -ne $running) {
            try {
                if ($null -ne $identity) {
                    $exitCode=Wait-ClcTrackedProcess $running.Process $identity.creationUtc 0 30000
                    $Attempt.helper=@{status='Exited';processId=$identity.processId;creationUtc=$identity.creationUtc}
                    Write-ClcLocalRecord $Paths.journal $Attempt -Replace
                }
            } finally { $running.Process.Dispose() }
        }
    }
    if ($output.Failed -or $exitCode -ne 0) { Stop-ClcError Clc.ConfigurationInvalid 'The application validator failed. Review application prerequisites and local configuration.' }
    try { $validation=Read-ClcJson $output.Bytes 'application-validation' }
    catch { Stop-ClcError Clc.ConfigurationInvalid 'The application validator did not return a valid deployment result.' }
    if (-not $validation.valid -or $validation.errorCodes.Count -ne 0 -or $validation.applicationId -cne $Manifest.applicationId -or
        $validation.releaseId -cne $Manifest.releaseId -or $validation.sourceCommit -cne $Manifest.source.commit -or
        $validation.runtimeEnvironment -cne $Context.environment) {
        Stop-ClcError Clc.ConfigurationInvalid 'The application validator rejected configuration or reported a different release, source or environment.'
    }
    Assert-ClcEffectContext $Context
    $null=Get-ClcTreeInventory $Root $Manifest.files -HostContext $Context -Protected:($Root -ine $Context.layout.application)
    return @{revision=$validation.configurationRevision;keyStoreCompatibilityId=$validation.keyStoreCompatibilityId;runtimeEnvironment=$validation.runtimeEnvironment}
}
function Invoke-ClcReadinessRequests {
    param($Endpoints,[int] $Milliseconds,[int] $Round)
    return [Clc.Lifecycle.V2.Native]::ProbeAll($Endpoints,$Milliseconds,$Round)
}
function Test-ClcReadinessIdentity {
    param([byte[]] $Bytes, $Manifest, $Configuration)
    try {
        $ready=Read-ClcJson $Bytes readiness
        return $ready.applicationId -ceq $Manifest.applicationId -and $ready.releaseId -ceq $Manifest.releaseId -and
            $ready.sourceCommit -ceq $Manifest.source.commit -and $ready.runtimeEnvironment -ceq $Configuration.runtimeEnvironment -and
            $ready.configurationRevision -ceq $Configuration.revision
    } catch { return $false }
}


function Wait-ClcApplicationReady {
    param($Context,$Manifest,$Configuration,[string] $DiagnosticPath)
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $endpoints=$Context.bindings.endpoints
    $statuses=[ordered]@{}
    $ready=$false
    $verified=0
    $round=0
    do {
        $budget=[Math]::Min(5000,120000-$clock.ElapsedMilliseconds)
        if ($budget -le 0) { break }
        $responses=@(Invoke-ClcReadinessRequests $endpoints $budget $round)
        $round++
        $verified=0
        $i=0
        foreach ($uri in $endpoints.Keys) {
            $response=$responses[$i++]
            $status=$response.Status
            if ($response.Accepted) {
                if (Test-ClcReadinessIdentity $response.Bytes $Manifest $Configuration) {
                    $status='Verified'
                    $verified++
                } else { $status='IdentityMismatch' }
            }
            $statuses[$uri]=$status
        }
        if ($verified -gt 0) {
            $iis=Get-ClcLiveIisState $Context
            $ready=$iis.siteState -ceq 'Started' -and $iis.poolState -ceq 'Started' -and $iis.workerCount -eq 1 -and $clock.ElapsedMilliseconds -lt 120000
            if ($ready) { break }
        }
        if ($clock.Elapsed.TotalSeconds -ge 113) { break }
        Start-Sleep -Milliseconds 2000
    } while ($clock.Elapsed.TotalSeconds -lt 115)
    $classifications=@{}
    foreach ($status in $statuses.Values) {
        if ($status -cne 'Verified') { $classifications[$status]++ }
    }
    $Context.readiness=@{verified=$verified;unsuccessful=$endpoints.Count-$verified;failures=$classifications}
    $evidence=@{configured=$Context.bindings.configured;valid=$Context.bindings.valid;counts=$Context.readiness;endpoints=$statuses}
    Write-ClcLocalBytes $DiagnosticPath ([Text.Encoding]::UTF8.GetBytes(($evidence | ConvertTo-Json -Depth 4)))
    if ($ready) { return $iis }
    Stop-ClcError Clc.ReadinessFailed 'Readiness did not report the expected release, source, environment and configuration with one IIS worker. Inspect local readiness diagnostics.'
}
