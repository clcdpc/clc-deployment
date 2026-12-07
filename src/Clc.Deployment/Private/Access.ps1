function Get-ClcCallerSid {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { return $identity.User.Value } finally { $identity.Dispose() }
}

function Test-ClcAdministratorToken {
    # IsInRole tests the enabled role in THIS token. A deny-only Administrators
    # SID in a UAC-filtered token is not admission. Never attempt self-elevation.
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { return [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    finally { $identity.Dispose() }
}

function Get-ClcSecurityObservation {
    param([string] $Path)
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $bytes = $acl.GetSecurityDescriptorBinaryForm()
        $raw = [Security.AccessControl.RawSecurityDescriptor]::new($bytes,0)
        if ($null -eq $raw.DiscretionaryAcl) { Stop-ClcError Clc.HostPreflightFailed }
        foreach ($ace in $raw.DiscretionaryAcl) {
            if ($ace -isnot [Security.AccessControl.CommonAce] -or $ace.IsCallback -or
                $ace.AceQualifier -notin @([Security.AccessControl.AceQualifier]::AccessAllowed,[Security.AccessControl.AceQualifier]::AccessDenied)) { Stop-ClcError Clc.HostPreflightFailed }
        }
        return @{ ownerSid=$raw.Owner.Value; sha256=(Get-ClcBytesHash $bytes); bytes=$bytes; dacl=$raw.DiscretionaryAcl }
    } catch { Stop-ClcError Clc.HostPreflightFailed }
}

function Get-ClcEffectiveAccess {
    param([byte[]] $Descriptor, [string] $Sid, [string[]] $WorkerGroups=@())
    try { return [long][Clc.Host.Native]::AccessBounded($Descriptor,$Sid,($Sid -ceq (Get-ClcCallerSid)),$WorkerGroups) }
    catch { Stop-ClcError Clc.HostPreflightFailed }
}

$script:ClcMutationMask = 0x000D0156L # data/append/EA/attributes/delete-child/delete/DACL/owner

function Test-ClcAdministrativeTrustee {
    param([string] $Sid)
    if ($Sid -cin $script:ClcAdministrators) { return $true }
    if ($Sid -notlike 'S-1-5-21-*') { return $false }
    $descriptor=[Security.AccessControl.RawSecurityDescriptor]::new('O:SYG:SYD:(A;;0x1;;;BA)')
    $bytes=[byte[]]::new($descriptor.BinaryLength)
    $descriptor.GetBinaryForm($bytes,0)
    try { return ((Get-ClcEffectiveAccess $bytes $Sid) -band 1) -ne 0 }
    catch { return $false }
}

function Assert-ClcAccess {
    param([string] $Path, [string[]] $Owners, [string[]] $Writers, [string] $RuntimeSid,
        [string[]] $WorkerGroups=@(), [long] $RequiredMask=0, $Cache=$null, $Security=$null)
    if ($null -eq $Security) { $Security = Get-ClcSecurityObservation $Path }
    if ($null -ne $Cache) {
        $cacheKey="$($security.sha256)/$RuntimeSid/$($WorkerGroups -join ',')/$RequiredMask/$($Owners -join ',')/$($Writers -join ',')"
        if ($Cache.Contains($cacheKey)) { return $security.sha256 }
    }
    if ($Owners -cnotcontains $security.ownerSid) {
        Stop-ClcError Clc.DeploymentTrustBoundary "Keep the owner of '$Path' within the deployment trust boundary."
    }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $verified=[Collections.Generic.HashSet[string]]::new([string[]]$Writers,[StringComparer]::Ordinal)
    # Generic read and execute grants also leave protected contents intact.
    foreach ($ace in $security.dacl) {
        if ($ace.AceQualifier -eq [Security.AccessControl.AceQualifier]::AccessAllowed -and
            ([long]$ace.AccessMask -band ($script:ClcMutationMask -bor 0x50000000L)) -ne 0) {
            $trustee=$ace.SecurityIdentifier.Value
            if ($verified.Add($trustee)) {
                Assert-ClcDeadline $clock 30
                if (-not (Test-ClcAdministrativeTrustee $trustee)) {
                    Stop-ClcError Clc.DeploymentTrustBoundary "Restrict write access on '$Path' to principals trusted for its deployment role."
                }
            }
        }
    }
    if ($RuntimeSid) {
        $mask=Get-ClcEffectiveAccess $security.bytes $RuntimeSid $WorkerGroups
        if (($mask -band $script:ClcMutationMask) -ne 0 -or $security.ownerSid -ceq $RuntimeSid) {
            Stop-ClcError Clc.DeploymentTrustBoundary "Remove IIS worker write access on '$Path'. Elevated deployment trusts this resource."
        }
        Assert-ClcRuntimeMinimum $Path $mask $RequiredMask
    }
    if ($null -ne $Cache) { $null=$Cache.Add($cacheKey) }
    return $security.sha256
}

function Assert-ClcRuntimeMinimum {
    param([string] $Path,[long] $Access,[long] $Required)
    if (($Access -band $Required) -ne $Required) {
        Stop-ClcError Clc.InsufficientRuntimeAccess "Grant the IIS worker the required access at '$Path', including access through its IIS groups."
    }
}

function Read-ClcHeldFile {
    param([string] $Path, [Collections.Generic.List[IDisposable]] $Handles, [long] $Limit = 4194304,
        [ValidateSet('ManagedStorage','TrustedSystemDependency')][string] $Policy = 'ManagedStorage', [switch] $NoCapture, [switch] $Temporary,
        [Diagnostics.Stopwatch] $Clock=$null, [int] $Seconds=300)
    if ($null -eq $Clock) { $Clock=[Diagnostics.Stopwatch]::StartNew() }
    $facts = Get-ClcPathObservation $Path $Handles -Policy $Policy -Temporary:$Temporary
    $stream = Open-ClcReadFile $Path $facts $Handles -Policy $Policy
    $digest = Read-ClcStream $stream $Limit $Clock -Capture:(-not $NoCapture) -Seconds $Seconds
    $stream.Position = 0
    return @{ path=$Path; facts=$facts; stream=$stream; bytes=$digest.bytes; sha256=$digest.sha256 }
}
