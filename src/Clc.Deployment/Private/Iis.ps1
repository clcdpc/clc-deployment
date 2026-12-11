function Resolve-ClcIisContentPath {
    param([string] $Path,[switch] $ResolveNamedShare)
    if (-not $Path) { return }
    $windows=[Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
    $known=@{SystemDrive=[IO.Path]::GetPathRoot($windows).TrimEnd('\');SystemRoot=$windows;windir=$windows;ProgramData=(Get-ClcProgramDataRoot)}
    $expanded=[regex]::Replace($Path,'%([^%]+)%',{
        param($match)
        $name=$match.Groups[1].Value
        if ($known.ContainsKey($name)) { return $known[$name] }
        $value=[Environment]::GetEnvironmentVariable($name,'Machine')
        if ($value) { return $value }
        return $match.Value
    })
    if ($expanded.StartsWith('\\?\',[StringComparison]::Ordinal)) { $expanded=$expanded.Substring(4) }
    if ($expanded -match '^\\\\([^\\]+)\\([^\\]+)(?:\\(.*))?$') {
        $server=$Matches[1]; $name=$Matches[2]; $relative=[string]$Matches[3]
        $local=$server -in @('localhost','127.0.0.1',[Environment]::MachineName)
        if ($ResolveNamedShare -and -not $local) {
            $address=$null
            if ([ipaddress]::TryParse($server,[ref]$address)) {
                $local=$address -in @(Get-ClcLocalUnicastAddresses)
            } else {
                $hostNames=[Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
                $local=$server -ieq $hostNames.HostName -or
                    ($hostNames.DomainName -and $server -ieq "$($hostNames.HostName).$($hostNames.DomainName)")
            }
        }
        if (-not $local) { return }
        if ($name -match '^[a-z]\$$') {
            $expanded=$name.Substring(0,1)+':\'+$relative
        } elseif ($ResolveNamedShare) {
            $shares=@(Get-SmbShare -Name $name -ErrorAction Stop | Where-Object { $_.Name -ieq $name -and $_.Path })
            if ($shares.Count -ne 1) { return }
            $expanded=[IO.Path]::Combine($shares[0].Path,$relative)
        }
    }
    if ($expanded -notmatch '^[A-Za-z]:\\') { return }
    return [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($expanded))
}

function Get-ClcIisPhysicalRoot {
    param([string] $Path)
    $suffix=[Collections.Generic.List[string]]::new()
    while ($null -eq (Get-ClcPathAttributes $Path)) {
        $suffix.Insert(0,[IO.Path]::GetFileName($Path))
        $Path=[IO.Path]::GetDirectoryName($Path)
        if (-not $Path) { return }
    }
    $resolved=[Clc.Deployment.NativeStorage]::PhysicalPath($Path)
    if ($suffix.Count) { $resolved=$resolved.TrimEnd('\')+'\'+($suffix -join '\') }
    return $resolved
}

function Assert-ClcIisPhysicalIsolation {
    param($Manager,$Target,[switch] $IncludeSelected)
    $selected=Get-ClcIisPhysicalRoot $Target.applicationRoot
    foreach ($site in $Manager.Sites) {
        foreach ($app in $site.Applications) {
            if ($app.ApplicationPoolName -ieq $Target.applicationPoolName -and
                ($IncludeSelected -or $site.Name -ine $Target.siteName -or $app.Path -cne '/')) {
                Stop-ClcError Clc.IisConflict "IIS application '$($site.Name)$($app.Path)' already uses the dedicated pool."
            }
            foreach ($directory in $app.VirtualDirectories) {
                if (-not $IncludeSelected -and $site.Name -ieq $Target.siteName -and $app.Path -ceq '/' -and $directory.Path -ceq '/') { continue }
                $other=$null
                $physical=$null
                try {
                    $other=Resolve-ClcIisContentPath $directory.PhysicalPath -ResolveNamedShare
                    if ($other) { $physical=Get-ClcIisPhysicalRoot $other }
                } catch {
                    # A site may use an unavailable or unrelated physical path.
                }
                if (($other -and ((Test-ClcPathAncestry $other $Target.applicationRoot) -or (Test-ClcPathAncestry $Target.applicationRoot $other))) -or
                    ($physical -and $selected -and ((Test-ClcPathAncestry $physical $selected) -or (Test-ClcPathAncestry $selected $physical)))) {
                    Stop-ClcError Clc.IisConflict "IIS application '$($site.Name)$($app.Path)' uses '$($directory.PhysicalPath)', which overlaps the managed directory '$($Target.applicationRoot)'."
                }
            }
        }
    }
}

function Open-ClcIis {
    $path=Join-Path ([Environment]::SystemDirectory) 'inetsrv\Microsoft.Web.Administration.dll'
    try {
        $type='Microsoft.Web.Administration.ServerManager' -as [type]
        if ($null -eq $type) {
            Add-Type -LiteralPath $path
            $type='Microsoft.Web.Administration.ServerManager' -as [type]
        }
        if ($type.Assembly.Location -ine $path) { throw 'Unexpected IIS assembly.' }
        $manager=[Activator]::CreateInstance($type)
    } catch { Stop-ClcError Clc.IisUnavailable 'Install IIS Management Scripts and Tools and use a fresh elevated x64 PowerShell process.' }
    try {
        if ($manager.GetRedirectionConfiguration().GetSection('configurationRedirection')['enabled']) {
            throw 'IIS Shared Configuration.'
        }
        return $manager
    } catch {
        $manager.Dispose()
        Stop-ClcError Clc.IisSettings 'Use local IIS configuration on the dedicated host. Check IIS Shared Configuration and management access.'
    }
}

function Get-ClcIisResources {
    param($Manager,$Target)
    return @{site=$Manager.Sites[$Target.siteName];pool=$Manager.ApplicationPools[$Target.applicationPoolName]}
}

function Assert-ClcIisOwnership {
    param($Manager,$Target,$Resources)
    $site=$Resources.site; $pool=$Resources.pool
    if ($null -eq $site -or $null -eq $pool -or $site.Applications.Count -ne 1) {
        Stop-ClcError Clc.IisConflict 'Select an existing dedicated site with one root application and its dedicated pool.'
    }
    $app=$site.Applications['/']
    if ($null -eq $app -or $app.ApplicationPoolName -ine $Target.applicationPoolName -or
        $null -eq $app.VirtualDirectories['/'] -or
        (Resolve-ClcIisContentPath $app.VirtualDirectories['/'].PhysicalPath) -ine $Target.applicationRoot) {
        Stop-ClcError Clc.IisConflict "The selected IIS root application must use pool '$($Target.applicationPoolName)' and directory '$($Target.applicationRoot)'."
    }
}

function Assert-ClcInProcessHosting {
    param($Context,[switch] $BeforeShutdown)
    $manager=Open-ClcIis
    try {
        $target=$Context.target
        $resources=Get-ClcIisResources $manager $target
        Assert-ClcIisOwnership $manager $target $resources
        if ($resources.site.Id -ne $Context.siteId) { Stop-ClcError Clc.IisConflict 'The recorded IIS site ID changed.' }
        if ($BeforeShutdown) {
            $iis=Get-ClcIisState $manager $resources
            # A stopped target can have no web.config yet, or a failed config that recovery will replace.
            if ($iis.siteState -ceq 'Stopped' -and $iis.poolState -ceq 'Stopped' -and $iis.workerCount -eq 0) { return }
        }
        try {
            $ancm=$manager.GetWebConfiguration($target.siteName).GetSection('system.webServer/aspNetCore')
            $model=[string]$ancm['hostingModel']
        } catch { $model='' }
        if ($model -ine 'inprocess') {
            $message="Could not confirm in-process ASP.NET Core hosting for site '$($target.siteName)'. Check the effective hostingModel in IIS and web.config."
            if ($BeforeShutdown) { $message+=' Stop the site and pool and confirm the application process has exited before retrying.' }
            Stop-ClcError Clc.IisSettings $message
        }
    } finally { $manager.Dispose() }
}

function Test-ClcIisPoolSettings {
    param($Pool)
    return $Pool.ManagedPipelineMode.ToString() -ceq 'Integrated' -and
        $Pool.Enable32BitAppOnWin64 -eq $false -and $Pool.ProcessModel.MaxProcesses -eq 1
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
    $workers=[Collections.Generic.List[int]]::new()
    try {
        $inventory=$Manager.WorkerProcesses
        $poolName=$Resources.pool.Name
        if ($null -eq $inventory -or -not $poolName) { Stop-ClcError Clc.IisStateUnknown 'Could not inspect the IIS worker inventory.' }
        foreach ($worker in $inventory) {
            $workerPool=$worker.AppPoolName
            if (-not $workerPool) { Stop-ClcError Clc.IisStateUnknown 'Could not identify the pool for an observed IIS worker.' }
            if ($workerPool -ieq $poolName) { $workers.Add([int]$worker.ProcessId) }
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
    return @{siteState=$siteState;poolState=$poolState;workerCount=$workers.Count;workerIds=$workers.ToArray();siteAutoStart=$siteAutoStart;poolAutoStart=$poolAutoStart}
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
    $bindings=@($Site.Bindings | Where-Object Protocol -eq 'https')
    $endpoints=[Collections.Generic.SortedDictionary[string,ipaddress[]]]::new([StringComparer]::Ordinal)
    $findings=@()
    $local=@(Get-ClcLocalUnicastAddresses | Sort-Object -Property { -not [ipaddress]::IsLoopback($_) },{ $_.ToString() } -Unique)
    foreach ($binding in $bindings) {
        $name=ConvertTo-ClcBindingHostname $binding.Host
        if (-not $name -and -not $binding.Host -and $binding.CertificateHash -and $binding.CertificateStoreName) {
            $store=[Security.Cryptography.X509Certificates.X509Store]::new($binding.CertificateStoreName,'LocalMachine')
            $certificates=$null
            try {
                $store.Open('ReadOnly, OpenExistingOnly')
                $certificates=$store.Certificates.Find('FindByThumbprint',[Convert]::ToHexString($binding.CertificateHash),$false)
                if ($certificates.Count) { $name=ConvertTo-ClcBindingHostname $certificates[0].GetNameInfo('DnsName',$false) }
            } catch { }
            finally {
                foreach ($certificate in $certificates) { $certificate.Dispose() }
                $store.Dispose()
            }
        }
        if (-not $name -or $binding.EndPoint -isnot [Net.IPEndPoint]) { continue }
        $port=$binding.EndPoint.Port
        $address=$binding.EndPoint.Address
        if ($address.IsIPv4MappedToIPv6) { $address=$address.MapToIPv4() }
        $all=$binding.BindingInformation.StartsWith('*:',[StringComparison]::Ordinal)
        $wildcard=$address.Equals([ipaddress]::Any) -or $address.Equals([ipaddress]::IPv6Any)
        $addresses=[ipaddress[]]@($local | Where-Object {
            $address.Equals($_) -or ($wildcard -and ($all -or $_.AddressFamily -eq $address.AddressFamily))
        })
        $uri=[UriBuilder]::new('https',$name,$port,'/health/ready').Uri.AbsoluteUri
        if ($Planning -and (-not $addresses.Length -or -not (Test-ClcBindingCertificate $binding $name))) {
            $findings+=@{code='Clc.HttpsBinding';message="Check the local address and trusted certificate for '$uri'."}
            continue
        }
        if ($addresses.Length) {
            if ($endpoints.ContainsKey($uri)) { $addresses=[ipaddress[]]@(($endpoints[$uri]+$addresses) | Select-Object -Unique) }
            $endpoints[$uri]=$addresses
        }
    }
    if (-not $endpoints.Count) {
        $findings+=@{code='Clc.HttpsBinding';message="Configure a local HTTPS binding with a DNS hostname on site '$($Site.Name)' for /health/ready."}
    }
    return @{configured=$bindings.Count;valid=$endpoints.Count;endpoints=$endpoints;findings=$findings}
}

function Invoke-ClcIisChange {
    param($HostContext,[ValidateSet('DisableStartup','EnableStartup','StopSite','StopPool','StartPool','StartSite','RestoreStartup')][string] $Operation)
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
            RestoreStartup {
                $resources.site.ServerAutoStart=$HostContext.state.pending.previousIis.siteAutoStart
                $resources.pool.AutoStart=$HostContext.state.pending.previousIis.poolAutoStart
                $manager.CommitChanges()
            }
            StopSite { if ((Get-ClcIisRuntimeState $resources.site site) -cne 'Stopped') { $null=$resources.site.Stop() } }
            StopPool { if ((Get-ClcIisRuntimeState $resources.pool pool) -cne 'Stopped') { $null=$resources.pool.Stop() } }
            StartPool { if ((Get-ClcIisRuntimeState $resources.pool pool) -cne 'Started') { $null=$resources.pool.Start() } }
            StartSite { if ((Get-ClcIisRuntimeState $resources.site site) -cne 'Started') { $null=$resources.site.Start() } }
        }
        $seconds=if ($Operation -eq 'StopPool') { [Math]::Max(60,[int]$HostContext['iisStopSeconds']) } else { 60 }
        if ($clock.Elapsed.TotalSeconds -gt $seconds) { Stop-ClcError Clc.IisStateUnknown "IIS $Operation exceeded $seconds seconds." }
    } catch {
        if ($_.FullyQualifiedErrorId -like 'Clc.*') { throw }
        Stop-ClcError Clc.IisOperationFailed ("IIS {0} failed for site '{1}', pool '{2}' (0x{3:X8}). Check IIS and Windows events." -f
            $Operation,$HostContext.target.siteName,$HostContext.target.applicationPoolName,$_.Exception.GetBaseException().HResult)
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

function Get-ClcIisEnvironmentMismatch {
    param($Manager,$Resources,[string] $Expected)
    try {
        $selectors=@('DOTNET_ENVIRONMENT','ASPNETCORE_ENVIRONMENT')
        $values=@(foreach ($name in $selectors) { [Environment]::GetEnvironmentVariable($name,'Machine') })
        foreach ($pool in @($Manager.ApplicationPoolDefaults,$Resources.pool)) {
            foreach ($entry in $pool.GetCollection('environmentVariables')) {
                if ([string]$entry['name'] -in $selectors) { $values+=[string]$entry['value'] }
            }
        }
        $ancm=$Manager.GetWebConfiguration($Resources.site.Name).GetSection('system.webServer/aspNetCore')
        foreach ($entry in $ancm.GetCollection('environmentVariables')) {
            if ([string]$entry['name'] -in $selectors) { $values+=[string]$entry['value'] }
        }
        $values=@($values | Where-Object { $_ } | Select-Object -Unique)
        if ($values.Count -eq 1 -and $values[0] -cin @('Staging','Production') -and $values[0] -cne $Expected) {
            return "IIS environment selectors report '$($values[0])'. Check that startup selects '$Expected'."
        }
    } catch {
        # Startup and exact readiness establish the effective environment.
    }
}
