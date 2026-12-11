function Get-ClcIisPhysicalRoot {
    param([string] $Path,[Diagnostics.Stopwatch] $Clock)
    # Read-only IIS configuration observation, not a selectable deployment root.
    # Unknown expansion, network paths and physical aliases are uncertain and
    # refuse. Never expand IIS paths through the caller's environment.
    $windows=[Clc.Foundation.NativePaths]::WindowsDirectory()
    $drive=[IO.Path]::GetPathRoot($windows).TrimEnd('\')
    foreach ($token in [regex]::Matches($Path,'%([^%]+)%')) {
        if ($token.Groups[1].Value -inotin @('SystemDrive','SystemRoot','windir','ProgramData')) {Stop-ClcError Clc.HostPreflightFailed}
    }
    $expanded=[regex]::Replace($Path,'%([^%]+)%',[Text.RegularExpressions.MatchEvaluator]{param($match)
        switch ($match.Groups[1].Value.ToLowerInvariant()) {
            systemdrive {return $drive}
            systemroot {return $windows}
            windir {return $windows}
            programdata {return Get-ClcProgramDataRoot}
            default {Stop-ClcError Clc.HostPreflightFailed}
        }
    })
    if ($expanded.Contains('%')) {Stop-ClcError Clc.HostPreflightFailed}
    Assert-ClcPathSpelling $expanded
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $cursor=$expanded;$parts=[Collections.Generic.List[string]]::new()
        while (-not [IO.Directory]::Exists($cursor)) {
            Assert-ClcDeadline $Clock 30
            if ([IO.File]::Exists($cursor) -or $parts.Count -ge 32) {Stop-ClcError Clc.HostPreflightFailed}
            $existing=[Clc.Foundation.NativePaths]::OpenExistingOrNull($cursor)
            if ($null -ne $existing) { $existing.Dispose();Stop-ClcError Clc.HostPreflightFailed }
            $parts.Insert(0,[IO.Path]::GetFileName($cursor));$cursor=[IO.Path]::GetDirectoryName($cursor)
            if (-not $cursor) {Stop-ClcError Clc.HostPreflightFailed}
        }
        $facts=Get-ClcPathObservation $cursor $handles -Directory -Policy ExternalReference
        $physical=$facts.PhysicalPath
        foreach ($part in $parts) {$physical=Join-Path $physical $part}
        return @{physicalPath=$physical;volumeId=$facts.VolumeId;fileId=$(if ($parts.Count -eq 0) {$facts.FileId} else {$null})}
    } finally {foreach ($handle in $handles) {$handle.Dispose()}}
}

function Assert-ClcIisPhysicalIsolation {
    param($Manager,$Target,[switch] $IncludeSelected)
    $clock=[Diagnostics.Stopwatch]::StartNew()
    if ($Manager.Sites.Count -gt 4096 -or $Manager.ApplicationPools.Count -gt 4096) {Stop-ClcError Clc.HostPreflightFailed}
    $selected=Get-ClcIisPhysicalRoot $Target.applicationRoot $clock
    $apps=0;$directories=0
    foreach ($site in $Manager.Sites) {
        foreach ($app in $site.Applications) {
            $apps++;if ($apps -gt 4096) {Stop-ClcError Clc.HostPreflightFailed}
            foreach ($directory in $app.VirtualDirectories) {
                Assert-ClcDeadline $clock 30
                $directories++;if ($directories -gt 4096) {Stop-ClcError Clc.HostPreflightFailed}
                # Only the selected root application/root vdir may use this tree.
                if (-not $IncludeSelected -and $site.Name -ieq $Target.siteName -and $app.Path -ceq '/' -and $directory.Path -ceq '/' -and $app.ApplicationPoolName -ieq $Target.applicationPoolName) {continue}
                $other=Get-ClcIisPhysicalRoot ([string]$directory.PhysicalPath) $clock
                if (($null -ne $selected.fileId -and $null -ne $other.fileId -and $selected.volumeId -ceq $other.volumeId -and $selected.fileId -ceq $other.fileId) -or
                    (Test-ClcPathAncestry $selected.physicalPath $other.physicalPath) -or (Test-ClcPathAncestry $other.physicalPath $selected.physicalPath)) {Stop-ClcError Clc.HostPreflightFailed}
            }
        }
    }
    Assert-ClcDeadline $clock 30
}


function Assert-ClcIisStorage {
    param([switch] $Write)
    $directory=Join-Path ([Clc.Foundation.NativePaths]::WindowsDirectory()) 'System32\inetsrv\config'
    $config=Join-Path $directory 'applicationHost.config'
    $facts=Assert-ClcStoragePath $config -Policy TrustedSystemDependency -Resource 'Native IIS configuration' -PassThru
    $redirection=Join-Path $directory 'redirection.config'
    if (Test-ClcStorageEntry $redirection) {
        Assert-ClcStoragePath $redirection -Policy TrustedSystemDependency -Resource 'Native IIS configuration redirection'
    }
    if ($Write) {
        if ($facts.Attributes -band [IO.FileAttributes]::ReadOnly) {
            Stop-ClcError Clc.InsufficientAccess "Clear the Read-only attribute on '$config' before writing local IIS configuration."
        }
        Assert-ClcCallerAccess $config 2 'write local IIS configuration'
        try { $handle=[Clc.Foundation.NativePaths]::OpenForWriteData($config) }
        catch { Stop-ClcError Clc.InsufficientAccess "Could not open '$config' for writing. Close readers that deny write sharing and check Write Data access." }
        try { Assert-ClcOpenedFileIdentity $handle $facts TrustedSystemDependency }
        finally { $handle.Dispose() }
    }
}

function Open-ClcIis {
    try { $path = Join-Path ([Clc.Foundation.NativePaths]::WindowsDirectory()) 'System32\inetsrv\Microsoft.Web.Administration.dll' }
    catch { Stop-ClcError Clc.IisUnavailable 'Could not resolve the native Windows directory for IIS management.' }
    $handles = [Collections.Generic.List[IDisposable]]::new()
    try {
        try {
            $exists = Test-ClcStorageEntry $path
            if ($exists) { $null = Get-ClcPathObservation $path $handles -Policy TrustedSystemDependency }
        } catch [NotSupportedException] {
            Stop-ClcError Clc.IisUnavailable 'Could not validate the native IIS management assembly. The path must use a native local NTFS volume.'
        } catch {
            $detail = if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { $_.Exception.Message }
                else { 'Check the native IIS directory and administrator read access.' }
            Stop-ClcError Clc.IisUnavailable "Could not validate the native IIS management assembly. $detail"
        }
        if (-not $exists) { Stop-ClcError Clc.IisUnavailable 'The native IIS management assembly is missing. Check IIS Management Scripts and Tools.' }
        $type = 'Microsoft.Web.Administration.ServerManager' -as [type]
        if ($null -eq $type) {
            try { Add-Type -LiteralPath $path -ErrorAction Stop }
            catch { Stop-ClcError Clc.IisUnavailable 'Could not load the native IIS management assembly. Check local IIS servicing and PowerShell architecture.' }
            $type = 'Microsoft.Web.Administration.ServerManager' -as [type]
        }
        if ($null -eq $type -or $type.Assembly.IsDynamic -or $type.Assembly.GetName().Name -cne 'Microsoft.Web.Administration' -or
            -not $type.Assembly.Location.Equals($path,[StringComparison]::OrdinalIgnoreCase)) {
            Stop-ClcError Clc.IisUnavailable 'The IIS ServerManager type has an unexpected assembly identity or location. Use a fresh x64 PowerShell process.'
        }
        try { $manager=[Activator]::CreateInstance($type) }
        catch { Stop-ClcError Clc.IisUnavailable 'Could not initialize IIS ServerManager. Check local IIS configuration access and IIS diagnostics.' }
        try {
            $redirection=$manager.GetRedirectionConfiguration().GetSection('configurationRedirection')
            if ($redirection['enabled'] -ne $false) { throw 'Shared IIS configuration.' }
            return $manager
        } catch {
            $manager.Dispose()
            Stop-ClcError Clc.IisSettings 'Use verifiable local IIS configuration on the dedicated host. Check IIS Shared Configuration.'
        }
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}

function Get-ClcIisResources {
    param($Manager,$Target)
    if ($Manager.Sites.Count -gt 4096 -or $Manager.ApplicationPools.Count -gt 4096) {
        Stop-ClcError Clc.IisConflict 'The IIS inventory exceeds the supported inspection bound.'
    }
    return @{
        site=$Manager.Sites[$Target.siteName]
        pool=$Manager.ApplicationPools[$Target.applicationPoolName]
    }
}

function Assert-ClcIisOwnership {
    param($Manager,$Target,$Resources)
    $site=$Resources.site; $pool=$Resources.pool
    if ($null -eq $site -or $null -eq $pool -or $site.Applications.Count -ne 1) {
        Stop-ClcError Clc.IisConflict 'The recorded site and pool must exist with exactly one root application.'
    }
    $app=$site.Applications['/']
    if ($null -eq $app -or $app.ApplicationPoolName -ine $Target.applicationPoolName -or
        $app.VirtualDirectories.Count -ne 1 -or $app.VirtualDirectories['/'].PhysicalPath -ine $Target.applicationRoot) {
        Stop-ClcError Clc.IisConflict 'The recorded site must use the dedicated pool and canonical Application directory.'
    }
    $count=0
    foreach ($other in $Manager.Sites) {
        foreach ($entry in $other.Applications) {
            $count++
            if ($count -gt 4096 -or ($entry.ApplicationPoolName -ieq $pool.Name -and $other.Name -ine $site.Name)) {
                Stop-ClcError Clc.IisConflict 'Remove competing IIS applications from the dedicated pool through IIS Manager.'
            }
        }
    }
}

function Test-ClcIisPoolSettings {
    param($Pool)
    $enable32Bit=$Pool.Enable32BitAppOnWin64
    return $Pool.ManagedPipelineMode.ToString() -ceq 'Integrated' -and
        $enable32Bit -is [bool] -and -not $enable32Bit -and $Pool.ProcessModel.MaxProcesses -eq 1 -and
        $Pool.Recycling.DisallowOverlappingRotation
}

function Get-ClcIisLogonSettings {
    param($Pool)
    $manual=$Pool.ProcessModel['manualGroupMembership']
    if ($manual -isnot [bool]) {
        Stop-ClcError Clc.RuntimeIdentity 'Verify the IIS pool manualGroupMembership setting.'
    }
    $logonType=switch ([string]$Pool.ProcessModel['logonType']) {
        { $_ -in 'LogonBatch','0' }   { 4 }
        { $_ -in 'LogonService','1' } { 5 }
        default      { Stop-ClcError Clc.RuntimeIdentity 'Verify the batch or service logon type on the IIS pool.' }
    }
    return @{logonType=$logonType;manualGroupMembership=$manual}
}

function Add-ClcIisResources {
    param($Manager,$Target)
    $resources=Get-ClcIisResources $Manager $Target
    if ($null -ne $resources.site -or $null -ne $resources.pool) {
        Stop-ClcError Clc.IisConflict 'An IIS site or pool with the requested name already exists.'
    }
    Assert-ClcIisPhysicalIsolation $Manager $Target -IncludeSelected
    $pool=$Manager.ApplicationPools.Add($Target.applicationPoolName)
    $pool.AutoStart=$false
    $pool.ManagedRuntimeVersion=''
    $pool.ManagedPipelineMode='Integrated'
    $pool.Enable32BitAppOnWin64=$false
    $pool.ProcessModel.MaxProcesses=1
    $pool.ProcessModel.LoadUserProfile=$true
    $pool.ProcessModel['setProfileEnvironment']=$true
    $pool.ProcessModel.IdentityType='ApplicationPoolIdentity'
    $pool.Recycling.DisallowOverlappingRotation=$true

    # Create the typed configuration element without the binding required by the string Add overloads.
    $id=1L
    $used=[Collections.Generic.HashSet[long]]::new()
    foreach ($existing in $Manager.Sites) { $null=$used.Add([long]$existing.Id) }
    while ($used.Contains($id)) { $id++ }
    $sites=$Manager.Sites
    $site=$sites.CreateElement('site')
    $site.Name=$Target.siteName
    $site.Id=$id
    $site.ServerAutoStart=$false
    # Clear inherited siteDefaults bindings before this element is committed.
    $site.GetCollection('bindings').Clear()
    $app=$site.Applications.Add('/',$Target.applicationRoot)
    $app.ApplicationPoolName=$Target.applicationPoolName
    $app['serviceAutoStartEnabled']=$false
    $null=$sites.Add($site)
    return @{site=$site;pool=$pool}
}
function Get-ClcIisRuntimeState {
    param($Resource,[ValidateSet('site','pool')][string] $Kind,[switch] $UnboundInitialization)
    # PowerShell property access can turn a throwing native getter into $null.
    try { $state=$Resource.get_State() }
    catch {
        $cause=$_.Exception.GetBaseException()
        # ERROR_OBJECT_NOT_FOUND means the freshly committed unbound site lacks a runtime object.
        if ($Kind -ceq 'site' -and $UnboundInitialization -and $cause -is [Runtime.InteropServices.COMException] -and
            $cause.HResult -eq 0x800710D8) { return 'Unavailable' }
        Stop-ClcError Clc.IisStateUnknown "Could not inspect the IIS $Kind runtime state. Check local IIS diagnostics."
    }
    if ($null -eq $state) { return 'Unavailable' }
    return $state.ToString()
}
function Get-ClcIisState {
    param($Manager,$Resources,[switch] $UnboundInitialization)
    $workers=0; $observed=0
    try {
        $inventory=$Manager.WorkerProcesses
        $poolName=$Resources.pool.Name
        if ($null -eq $inventory -or -not $poolName) { Stop-ClcError Clc.IisStateUnknown 'Could not inspect the IIS worker inventory.' }
        foreach ($worker in $inventory) {
            if (++$observed -gt 4096) { Stop-ClcError Clc.IisStateUnknown 'IIS worker inventory exceeded the inspection bound.' }
            $workerPool=$worker.AppPoolName
            if (-not $workerPool) { Stop-ClcError Clc.IisStateUnknown 'Could not identify the pool for an observed IIS worker.' }
            if ($workerPool -ieq $poolName) { $workers++ }
        }
    } catch {
        if ($_.FullyQualifiedErrorId -ceq 'Clc.IisStateUnknown,Stop-ClcError') { throw }
        Stop-ClcError Clc.IisStateUnknown 'Could not inspect the IIS worker inventory.'
    }
    $siteState=Get-ClcIisRuntimeState $Resources.site site -UnboundInitialization:$UnboundInitialization
    $poolState=Get-ClcIisRuntimeState $Resources.pool pool
    $siteAutoStart=$Resources.site.ServerAutoStart; $poolAutoStart=$Resources.pool.AutoStart
    if ($siteAutoStart -isnot [bool] -or $poolAutoStart -isnot [bool]) {
        Stop-ClcError Clc.IisStateUnknown 'Could not inspect the IIS automatic-start settings.'
    }
    return @{siteState=$siteState;poolState=$poolState;workerCount=$workers;siteAutoStart=$siteAutoStart;poolAutoStart=$poolAutoStart}
}

function ConvertTo-ClcBindingHostname {
    param([string] $Name)
    # Canonical ASCII DNS labels make comparison independent of casing and IDN spelling.
    if (-not $Name -or $Name.Length -gt 254) { return }
    try { $dns=[Globalization.IdnMapping]::new().GetAscii($Name).ToLowerInvariant() } catch { return }
    if ($dns.EndsWith('.')) { $dns=$dns.Substring(0,$dns.Length-1) }
    if ($dns.Length -gt 253 -or $dns -cnotmatch '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$' -or
        [uri]::CheckHostName($dns) -ne 'Dns') { return }
    return $dns
}

function Test-ClcCertificateIdentity {
    param([Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,[string] $Hostname)
    $now=[DateTime]::Now
    return $Certificate.HasPrivateKey -and $Certificate.NotBefore -le $now -and $Certificate.NotAfter -gt $now -and
        $Certificate.MatchesHostname($Hostname,$true,$false)
}

function Test-ClcBindingTrust {
    param([Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,
        [Security.Cryptography.X509Certificates.X509Chain] $Chain)
    # Read-only preflight uses local trust and cached revocation data. Each HTTPS
    # request independently performs the platform's online TLS checks.
    $policy=$Chain.ChainPolicy
    $policy.DisableCertificateDownloads=$true
    $policy.RevocationMode='Offline'
    $policy.VerificationFlags='IgnoreEndRevocationUnknown, IgnoreCertificateAuthorityRevocationUnknown, IgnoreRootRevocationUnknown'
    $null=$policy.ApplicationPolicy.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
    return $Chain.Build($Certificate)
}

function Test-ClcBindingCertificate {
    param($Binding,[string] $Hostname)
    $inventory=$null; $certificates=$null
    $store=[Security.Cryptography.X509Certificates.X509Store]::new($Binding.CertificateStoreName,'LocalMachine')
    try {
        $store.Open('ReadOnly, OpenExistingOnly')
        $inventory=$store.Certificates
        $certificates=$inventory.Find('FindByThumbprint',[Convert]::ToHexString($Binding.CertificateHash),$false)
        if ($certificates.Count -ne 1 -or -not (Test-ClcCertificateIdentity $certificates[0] $Hostname)) { return $false }
        $chain=[Security.Cryptography.X509Certificates.X509Chain]::new($true)
        try { return Test-ClcBindingTrust $certificates[0] $chain }
        finally { $chain.Dispose() }
    } catch { return $false }
    finally {
        foreach ($certificate in $certificates) { $certificate.Dispose() }
        foreach ($certificate in $inventory) { $certificate.Dispose() }
        $store.Dispose()
    }
}

function Get-ClcLocalUnicastAddresses {
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($adapter.OperationalStatus -ne 'Up') { continue }
        foreach ($unicast in $adapter.GetIPProperties().UnicastAddresses) {
            if ($unicast.DuplicateAddressDetectionState -in 'Preferred','Deprecated') { $unicast.Address }
        }
    }
}

function Get-ClcIisBindingSnapshot {
    param($Manager,$Site,[switch] $Planning)
    $count=$Site.Bindings.Count
    $endpoints=[Collections.Generic.SortedDictionary[string,ipaddress[]]]::new([StringComparer]::Ordinal)
    $result=@{configured=$count;valid=0;endpoints=$endpoints;signature='';findings=@()}
    $messages=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    $entries=[Collections.Generic.List[object]]::new()
    $clock=[Diagnostics.Stopwatch]::StartNew()
    try {
        if ($count -lt 1 -or $count -gt 16 -or $Manager.Sites.Count -gt 4096) {
            throw 'Binding inspection limit.'
        }
        $local=@(Get-ClcLocalUnicastAddresses | Sort-Object -Property { -not [ipaddress]::IsLoopback($_) },{ $_.ToString() } -Unique)
        foreach ($binding in $Site.Bindings) {
            Assert-ClcDeadline $clock 30
            $name=ConvertTo-ClcBindingHostname $binding.Host
            if ($binding.Protocol -cne 'https' -or -not $name -or $binding.EndPoint -isnot [Net.IPEndPoint] -or
                $binding.EndPoint.Port -lt 1 -or [int]$binding.SslFlags -notin @(0,1)) {
                $null=$messages.Add('Use HTTPS with an explicit DNS hostname, port and local certificate, with optional SNI.')
                continue
            }
            $port=$binding.EndPoint.Port
            $address=$binding.EndPoint.Address
            if ($address.IsIPv4MappedToIPv6) { $address=$address.MapToIPv4() }
            $wildcard=$address.Equals([ipaddress]::Any) -or $address.Equals([ipaddress]::IPv6Any)
            $allUnassigned=$wildcard -and $binding.BindingInformation.StartsWith('*:',[StringComparison]::Ordinal)
            $addresses=[ipaddress[]]@($local | Where-Object {
                $address.Equals($_) -or ($wildcard -and ($allUnassigned -or $_.AddressFamily -eq $address.AddressFamily))
            })
            $uri=[UriBuilder]::new('https',$name,$port,'/health/ready').Uri.AbsoluteUri
            $thumbprint=if ($null -ne $binding.CertificateHash) { [Convert]::ToHexString($binding.CertificateHash) }
            $valid=$binding.CertificateStoreName -match '^[a-z0-9]+$' -and $thumbprint -and
                (Test-ClcBindingCertificate $binding $name)
            if (-not $valid) { $null=$messages.Add('Verify every binding has a trusted server certificate and private key in LocalMachine. Check the hostname, dates and installed chain.') }
            if ($addresses.Length -eq 0) {
                $valid=$false
                $null=$messages.Add('Configure each binding with an active local unicast address or a wildcard with a local address in its family.')
            }
            $signature="$uri|$address|$allUnassigned|$([int]$binding.SslFlags)|$(([string]$binding.CertificateStoreName).ToUpperInvariant())|$thumbprint"
            $entries.Add(@{name=$name;port=$port;address=$address;local=$addresses;sni=([int]$binding.SslFlags -eq 1);uri=$uri;signature=$signature;valid=$valid})
        }
        # Keep hostname/port routes unique even across disjoint addresses.
        # On overlapping listeners require distinct SNI names for TLS isolation.
        $inspected=0
        $sites=@($Manager.Sites)
        if ($Planning) { $sites+=@($Site) }
        foreach ($other in $sites) {
            Assert-ClcDeadline $clock 30
            foreach ($binding in $other.Bindings) {
                if (++$inspected -gt 4096) { throw 'Binding inspection limit.' }
                if ($binding.Protocol -cnotin @('https','http')) { continue }
                $sameSite=$other.Name -ieq $Site.Name
                $name=ConvertTo-ClcBindingHostname $binding.Host
                $wildcardSuffix=if ($binding.Host -and $binding.Host.StartsWith('*.')) { ConvertTo-ClcBindingHostname $binding.Host.Substring(2) }
                $address=$binding.EndPoint.Address
                if ($address.IsIPv4MappedToIPv6) { $address=$address.MapToIPv4() }
                $port=$binding.EndPoint.Port
                foreach ($entry in $entries) {
                    if ($entry.port -ne $port) { continue }
                    $sameHost=$entry.name -ceq $name
                    $overlap=$address.Equals($entry.address) -or $address.ToString() -in @('0.0.0.0','::') -or $entry.address.ToString() -in @('0.0.0.0','::')
                    if ($sameSite -and $sameHost -and $address.Equals($entry.address) -and $binding.Protocol -ceq 'https') { continue }
                    $matchesRoute=$sameHost -or (-not $name -and -not $wildcardSuffix) -or
                        ($wildcardSuffix -and $entry.name.EndsWith('.'+$wildcardSuffix,[StringComparison]::Ordinal))
                    $sharesTlsListener=$overlap -and (-not $name -or -not $entry.sni -or $binding.Protocol -cne 'https' -or [int]$binding.SslFlags -ne 1)
                    if (($matchesRoute -and $binding.Protocol -ceq 'https') -or $sharesTlsListener) {
                        $entry.valid=$false
                        $null=$messages.Add('Remove competing host or port bindings and use distinct SNI names on shared listeners.')
                    }
                }
            }
        }
        $signatures=[Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        foreach ($entry in $entries) {
            $null=$signatures.Add($entry.signature)
        }
        foreach ($group in ($entries | Group-Object -Property { $_.uri })) {
            $entry=$group.Group[0]
            if ($group.Count -ne 1) { $null=$messages.Add('Remove duplicate hostname and port definitions.') }
            elseif ($entry.valid) { $endpoints.Add($entry.uri,$entry.local) }
        }
        $result.valid=$endpoints.Count
        $result.signature=$signatures -join "`n"
        Assert-ClcDeadline $clock 30
    } catch {
        $null=$messages.Add('Configure 1 to 16 dedicated HTTPS bindings and verify the local IIS binding and certificate inventory can be inspected.')
    }
    $result.findings=@(foreach ($message in $messages) { @{code='Clc.HttpsBinding';message=$message} })
    return $result
}

function Invoke-ClcIisChange {
    param($HostContext,[ValidateSet('DisableStartup','EnableStartup','StopSite','StopPool','StartPool','StartSite')][string] $Operation)
    $manager=Open-ClcIis
    try {
        $target=$HostContext.target
        $resources=Get-ClcIisResources $manager $target
        Assert-ClcIisOwnership $manager $target $resources
        if ($resources.site.Id -ne $HostContext.siteId) { Stop-ClcError Clc.IisConflict 'The recorded IIS site ID changed during the attempt.' }
        $clock=[Diagnostics.Stopwatch]::StartNew()
        switch ($Operation) {
            DisableStartup {
                $resources.site.ServerAutoStart=$false
                $resources.pool.AutoStart=$false
                $manager.CommitChanges()
            }
            EnableStartup {
                $resources.site.ServerAutoStart=$true
                $resources.pool.AutoStart=$true
                $manager.CommitChanges()
            }
            StopSite { if ((Get-ClcIisRuntimeState $resources.site site) -cne 'Stopped') { $null=$resources.site.Stop() } }
            StopPool { if ((Get-ClcIisRuntimeState $resources.pool pool) -cne 'Stopped') { $null=$resources.pool.Stop() } }
            StartPool { if ((Get-ClcIisRuntimeState $resources.pool pool) -cne 'Started') { $null=$resources.pool.Start() } }
            StartSite { if ((Get-ClcIisRuntimeState $resources.site site) -cne 'Started') { $null=$resources.site.Start() } }
        }
        $seconds=if ($Operation -eq 'StopPool') { [Math]::Max(60,[int]$HostContext['iisStopSeconds']) } else { 60 }
        Assert-ClcDeadline $clock $seconds
    } finally { $manager.Dispose() }
}

function Get-ClcLiveIisState {
    param($HostContext)
    $manager=Open-ClcIis
    try {
        $resources=Get-ClcIisResources $manager $HostContext.target
        Assert-ClcIisOwnership $manager $HostContext.target $resources
        if ($resources.site.Id -ne $HostContext.siteId) { Stop-ClcError Clc.IisConflict 'The recorded IIS site ID changed.' }
        return Get-ClcIisState $manager $resources
    } finally { $manager.Dispose() }
}

function Wait-ClcIisState {
    param($HostContext,[ValidateSet('Stopped','Started')][string] $State)
    $seconds=if ($State -ceq 'Stopped') { [Math]::Max(60,[int]$HostContext['iisStopSeconds']) } else { 60 }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        $iis=Get-ClcLiveIisState $HostContext
        if ($clock.Elapsed.TotalSeconds -lt $seconds -and $iis.siteState -ceq $State -and $iis.poolState -ceq $State -and
            $iis.workerCount -le 1 -and ($State -ceq 'Started' -or $iis.workerCount -eq 0)) { return $iis }
        Start-Sleep -Milliseconds 500
    } while ($clock.Elapsed.TotalSeconds -lt $seconds)
    Stop-ClcError Clc.IisStateUnknown "Could not verify the requested site, pool and worker state within $seconds seconds. Inspect IIS before recovery."
}

function Get-ClcMachineEnvironment {
    param([ValidateSet('ASPNETCORE_ENVIRONMENT','DOTNET_ENVIRONMENT')][string] $Name)
    $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment',$false)
    if ($null -eq $key) { throw 'Could not open the machine environment key.' }
    try {
        $value=$key.GetValue($Name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($value -is [string]) { return $value }
        if ($null -eq $value) {
            # GetValue can return its default for an unreadable value. Confirm absence by name.
            try { $null=$key.GetValueKind($Name) }
            catch [IO.IOException] {
                if ($_.Exception.GetBaseException().HResult -eq 2) { return } # ERROR_FILE_NOT_FOUND
                throw
            }
        }
        throw 'Could not observe a string value for the machine environment selector.'
    } finally { $key.Dispose() }
}

function Test-ClcAncmApplicationArguments {
    param([string] $ProcessPath,[string] $Arguments)
    if ([string]::IsNullOrWhiteSpace($Arguments)) { return $false }
    # shortcut: recognize the usual dotnet DLL operand, defer other launch forms to startup.
    return $ProcessPath -ine 'dotnet' -or $Arguments.Trim() -notmatch '\A\.[\\/][^\s%"'']+\.dll\z'
}

function Assert-ClcAncmAttributeLocks {
    param($Manager,$Site,[string] $ApplicationRoot,[switch] $ObserveInheritedEnvironment)
    $path=Join-Path $ApplicationRoot 'web.config'
    if (-not (Test-ClcStorageEntry $path)) { return }
    $ancm=$Manager.GetApplicationHostConfiguration().GetSection('system.webServer/aspNetCore',$Site.Name)
    $sectionLocked=[string]$ancm.OverrideModeEffective -ceq 'Deny'
    $split=[StringSplitOptions]'RemoveEmptyEntries, TrimEntries'
    $locks=([string]$ancm.GetMetadata('lockAttributes')).Split([char]',',$split)
    $exceptions=([string]$ancm.GetMetadata('lockAllAttributesExcept')).Split([char]',',$split)
    $lockedAttributes=@(if ($locks.Count -or $exceptions.Count) {
        foreach ($attribute in $ancm.Schema.AttributeSchemas) {
            if ($locks -contains '*' -or $locks -icontains $attribute.Name -or
                ($exceptions.Count -and $exceptions -inotcontains $attribute.Name)) { $attribute.Name }
        }
    })
    $verifyLocks=$sectionLocked -or $lockedAttributes.Count -gt 0
    if (-not $verifyLocks -and -not $ObserveInheritedEnvironment) { return }

    # Read only the protected release file. IIS must not load the staged configuration.
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $facts=Get-ClcPathObservation $path $handles
        $stream=Open-ClcReadFile $path $facts $handles
        if ($stream.Length -gt $script:ClcLimits.File) { Stop-ClcError Clc.IisSettings 'The release web.config exceeds the supported file size.' }
        $settings=[Xml.XmlReaderSettings]::new()
        $settings.DtdProcessing='Prohibit'
        $settings.XmlResolver=$null
        $settings.MaxCharactersInDocument=$script:ClcLimits.File
        $reader=[Xml.XmlReader]::Create($stream,$settings)
        try {
            # shortcut: observe inheritance for ordinary inline ANCM or an omitted section, defer other shapes to startup.
            $inheritsEnvironment=[bool]$ObserveInheritedEnvironment
            $currentLocation=$false
            $rootAncmDepth=-1
            $environmentCollectionDepth=-1
            $inlineSections=0
            $processPath=$null
            $arguments=$null
            # IIS reads the section directly under configuration or inside a location.
            $elements=[string[]]::new(4)
            while ($reader.Read()) {
                Assert-ClcDeadline $clock 30
                if ($reader.NodeType -ne 'Element') { continue }
                $depth=$reader.Depth
                if ($depth -eq 1) {
                    $currentLocation=$reader.LocalName -ceq 'location' -and $reader.GetAttribute('path') -cin @($null, '', '.')
                }
                if ($depth -le 3) { $elements[$depth]=$reader.Name }
                $ancmSection=$depth -in 2,3 -and $reader.LocalName -ceq 'aspNetCore' -and $elements[0] -ceq 'configuration' -and
                    $elements[$depth-1] -ceq 'system.webServer' -and ($depth -eq 2 -or $elements[1] -ceq 'location')
                if ($ancmSection -and $reader.Name -ceq 'aspNetCore') {
                    if ($sectionLocked) {
                        Stop-ClcError Clc.IisSettings 'IIS locks the entire ANCM section for this site. Remove the aspNetCore declaration from the release web.config to inherit the IIS settings.'
                    }
                    if ($verifyLocks -and $null -ne $reader.GetAttribute('configSource')) {
                        Stop-ClcError Clc.IisSettings 'The release must declare its ANCM configuration inline in web.config when the site locks ANCM attributes. Remove configSource before publishing.'
                    }
                    foreach ($name in $lockedAttributes) {
                        if ($null -ne $reader.GetAttribute($name)) {
                            Stop-ClcError Clc.IisSettings "The release web.config sets the site-locked ANCM attribute '$name'. Remove the attribute to inherit the IIS setting."
                        }
                    }
                }

                if (-not $inheritsEnvironment) { continue }
                if ($depth -le $rootAncmDepth) { $rootAncmDepth=-1 }
                if ($depth -le $environmentCollectionDepth) { $environmentCollectionDepth=-1 }
                if ($ancmSection -and ($depth -eq 2 -or $currentLocation)) { $rootAncmDepth=$depth }
                $rootWebServer=$reader.LocalName -ceq 'system.webServer' -and ($depth -eq 1 -or ($depth -eq 2 -and $currentLocation))
                if ($rootAncmDepth -lt 0 -and $depth -ne 0 -and -not $rootWebServer -and
                    -not ($depth -eq 1 -and $currentLocation)) { continue }

                if ($reader.NamespaceURI -or $null -ne $reader.GetAttribute('configSource') -or
                    $null -ne $reader.GetAttribute('configProtectionProvider')) {
                    $inheritsEnvironment=$false
                } elseif ($depth -eq $rootAncmDepth) {
                    $inlineSections++
                    $processPath=$reader.GetAttribute('processPath')
                    $arguments=$reader.GetAttribute('arguments')
                } elseif ($environmentCollectionDepth -ge 0) {
                    $variableName=$reader.GetAttribute('name')
                    $inheritsEnvironment=$depth -eq ($environmentCollectionDepth+1) -and $reader.LocalName -ceq 'environmentVariable' -and
                        -not [string]::IsNullOrWhiteSpace($variableName) -and
                        -not [string]::Equals($variableName,'ASPNETCORE_ENVIRONMENT',[StringComparison]::OrdinalIgnoreCase) -and
                        -not [string]::Equals($variableName,'DOTNET_ENVIRONMENT',[StringComparison]::OrdinalIgnoreCase)
                } elseif ($reader.LocalName -ieq 'environmentVariables') {
                    $environmentCollectionDepth=$depth
                }
            }
            Assert-ClcDeadline $clock 30
            if ($inheritsEnvironment -and $inlineSections -le 1) {
                $processPath=$processPath ?? $ancm['processPath']
                $arguments=$arguments ?? $ancm['arguments']
                if (-not (Test-ClcAncmApplicationArguments $processPath $arguments)) { return $ancm }
            }
        } finally { $reader.Dispose() }
    } catch {
        if (-not $verifyLocks) { return }
        if ($_.FullyQualifiedErrorId -like 'Clc.*') { throw }
        Stop-ClcError Clc.IisSettings 'Could not inspect the release web.config for site-managed ANCM attribute locks. Verify that it uses well-formed XML without a document type.'
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}

function Get-ClcIisAncmConfiguration {
    param($Manager,$Site,[switch] $SkipApplicationConfiguration)
    if ($SkipApplicationConfiguration) { return }
    $webConfig=Join-Path $Site.Applications['/'].VirtualDirectories['/'].PhysicalPath 'web.config'
    if (-not (Test-ClcStorageEntry $webConfig)) { return }
    Assert-ClcStoragePath $webConfig
    $ancm=$Manager.GetWebConfiguration($Site.Name).GetSection('system.webServer/aspNetCore')
    if ([string]$ancm['hostingModel'] -ine 'inprocess') {
        Stop-ClcError Clc.IisSettings "Configure in-process ASP.NET Core Module hosting for IIS site '$($Site.Name)'. Check the effective hostingModel in IIS and web.config."
    }
    # Startup arguments can select the environment independently of the worker variables.
    if (Test-ClcAncmApplicationArguments $ancm['processPath'] $ancm['arguments']) { return }
    return $ancm
}

function Get-ClcIisEnvironmentMismatch {
    param($Manager,$Resources,$Ancm,[string] $Environment)
    if ($null -eq $Ancm) { return }
    $poolVariables=$Resources.pool.GetCollection('environmentVariables')
    $defaults=$Manager.ApplicationPoolDefaults.GetCollection('environmentVariables')
    $ancmVariables=$Ancm.GetCollection('environmentVariables')
    $selectors=@(foreach ($name in 'ASPNETCORE_ENVIRONMENT','DOTNET_ENVIRONMENT') {
        $scope="IIS application pool '$($Resources.pool.Name)'"
        $entry=$poolVariables | Where-Object { [string]::Equals($_['name'],$name,[StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($null -eq $entry) {
            $entry=$defaults | Where-Object { [string]::Equals($_['name'],$name,[StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
            # IIS exposes defaults separately. A local collection could remove the missing default.
            if ($null -ne $entry -and $poolVariables.IsLocallyStored) { return }
            $scope='IIS application pool defaults'
        }
        if ($null -ne $entry) {
            @{name=$name;value=[string]$entry['value'];scope=$scope}
        } else {
            try { $value=Get-ClcMachineEnvironment $name }
            catch { return }
            if ($null -ne $value) { @{name=$name;value=$value;scope='the machine environment'} }
        }
        foreach ($entry in $ancmVariables) {
            if ([string]::Equals($entry['name'],$name,[StringComparison]::OrdinalIgnoreCase)) {
                @{name=$name;value=[string]$entry['value'];scope="the effective ANCM configuration for IIS site '$($Resources.site.Name)'"}
            }
        }
    })
    if (-not $selectors.Count) {
        if ($Environment -cne 'Production') {
            return "Expected ASP.NET Core environment '$Environment'. Without ASPNETCORE_ENVIRONMENT or DOTNET_ENVIRONMENT, ASP.NET Core normally defaults to 'Production'. Configure a selector for '$Environment'."
        }
        return
    }
    # Hosting APIs can prioritize the two selectors differently, and ANCM can prefer existing worker values.
    $observed=$selectors[0]
    if ([string]::Equals($observed.value,$Environment,[StringComparison]::Ordinal) -or -not $observed.value -or $observed.value -match '%[^%]+%' -or
        @($selectors | Where-Object { -not [string]::Equals($_.value,$observed.value,[StringComparison]::Ordinal) }).Count) { return }
    $value=if ($observed.value -cmatch '\A(?:Production|Staging|Development)\z') { "'$($observed.value)'" } else { 'an unexpected value' }
    return "Expected ASP.NET Core environment '$Environment'. $($observed.name) in $($observed.scope) specifies $value. Configure the selector for '$Environment'."
}
