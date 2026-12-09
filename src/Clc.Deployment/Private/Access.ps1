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

function Get-ClcSecurityDescriptor {
    param([string] $Path)
    return ,(Get-Acl -LiteralPath $Path -ErrorAction Stop).GetSecurityDescriptorBinaryForm()
}

function Get-ClcEffectiveAccess {
    param([byte[]] $Descriptor,[string] $Sid,
        [Parameter(Mandatory)][ValidateSet('Deployment','Worker')][string] $AuthorizationContext,
        [string[]] $WorkerGroups=@(),$Cache=$null)
    if ($null -ne $Cache) {
        $key="$AuthorizationContext/$Sid/$($WorkerGroups -join ',')/$(Get-ClcBytesHash $Descriptor)"
        if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    }
    $access=[long][Clc.Host.Native]::AccessBounded($Descriptor,$Sid,($AuthorizationContext -eq 'Deployment'),$WorkerGroups)
    if ($null -ne $Cache) { $Cache[$key]=$access }
    return $access
}

function Assert-ClcCallerAccess {
    param([string] $Path,[long] $Required,[string] $Operation,[byte[]] $Descriptor,$Cache,[switch] $AllowParentReadAttributes,[byte[]] $ParentDescriptor)
    $sid=Get-ClcCallerSid
    try {
        if ($null -eq $Descriptor) { $Descriptor=Get-ClcSecurityDescriptor $Path }
        $access=Get-ClcEffectiveAccess $Descriptor $sid Deployment -Cache $Cache
        if ($AllowParentReadAttributes -and ($Required -band (-bnot $access)) -eq 0x80) {
            if ($null -eq $ParentDescriptor) { $ParentDescriptor=Get-ClcSecurityDescriptor ([IO.Path]::GetDirectoryName($Path)) }
            if (((Get-ClcEffectiveAccess $ParentDescriptor $sid Deployment -Cache $Cache) -band 1) -ne 0) { $access=$access -bor 0x80 }
        }
    }
    catch {
        Stop-ClcError Clc.HostPreflightFailed "Could not verify whether deployment account '$sid' can $Operation at '$Path'. Check effective access in Windows."
    }
    if (($access -band $Required) -ne $Required) {
        Stop-ClcError Clc.InsufficientAccess "Grant deployment account '$sid' permission to $Operation at '$Path'."
    }
}

function Assert-ClcCallerCanDelete {
    param([string] $Path,[byte[]] $Descriptor,[byte[]] $ParentDescriptor,$Cache,
        [string] $Operation='remove or replace the entry (Delete on the entry or Delete Child on its parent)')
    if (((Get-ClcEffectiveAccess $ParentDescriptor (Get-ClcCallerSid) Deployment -Cache $Cache) -band 0x40) -eq 0) {
        Assert-ClcCallerAccess $Path 0x10000 $Operation $Descriptor $Cache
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
