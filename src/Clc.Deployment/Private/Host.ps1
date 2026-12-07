
$script:ClcAdministrators = @('S-1-5-18','S-1-5-32-544')
$script:ClcHostDirectories = @('Application','Config','Keys','Logs','Inbox','Deployment')

function Get-ClcHostLayout {
    param([string] $ApplicationId)
    Assert-ClcId $ApplicationId
    $programData=Get-ClcProgramDataRoot
    $root=[IO.Path]::Combine($programData,('clc-'+$ApplicationId))
    Assert-ClcPathSpelling $root
    $deployment=[IO.Path]::Combine($root,'Deployment')
    return @{root=$root;programData=$programData;deployment=$deployment;application=([IO.Path]::Combine($root,'Application'));
        config=([IO.Path]::Combine($root,'Config\application.json'));keys=([IO.Path]::Combine($root,'Keys'));logs=([IO.Path]::Combine($root,'Logs'));
        inbox=([IO.Path]::Combine($root,'Inbox'));hostRecord=([IO.Path]::Combine($deployment,'host.json'));state=([IO.Path]::Combine($deployment,'state.json'));
        lock=([IO.Path]::Combine($deployment,'deployment.lock'))}
}

function Get-ClcPlatformObservation {
    $os=Get-CimInstance -ClassName Win32_OperatingSystem -Property BuildNumber,ProductType -OperationTimeoutSec 10
    return @{build=[string]$os.BuildNumber;productType=[int]$os.ProductType;
        architecture=[Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString();powershell=$PSVersionTable.PSVersion}
}

function Assert-ClcPlatform {
    if (-not $IsWindows) { Stop-ClcError Clc.PlatformUnsupported 'Use x64 Windows Server 2022.' }
    $platform=Get-ClcPlatformObservation
    $version=$platform.powershell
    if ($platform.build -cne '20348' -or $platform.productType -ne 3 -or $platform.architecture -cne 'X64' -or
        $version.Major -ne 7 -or $version.PreReleaseLabel -or $version -lt [semver]'7.6.6') {
        Stop-ClcError Clc.PlatformUnsupported 'Use x64 Windows Server 2022 and stable x64 PowerShell 7.6.6 or later within 7.x.'
    }
    if (-not (Test-ClcAdministratorToken)) {
        Stop-ClcError Clc.InsufficientAccess 'Run under an enabled elevated local Administrators token.'
    }
}
function Get-ClcFileX64 {
    param([string] $Path,$Handles,[string] $Resource)
    try {
        $file=Read-ClcHeldFile $Path $Handles 268435456 -Policy TrustedSystemDependency -NoCapture
        $stream=$file.stream
        $header=[byte[]]::new(64)
        if ($stream.Length -lt $header.Length) { return $false }
        $stream.ReadExactly($header)
        if ($header[0] -ne 0x4d -or $header[1] -ne 0x5a) { return $false }
        $offset=[BitConverter]::ToInt32($header,60)
        if ($offset -lt 64 -or $offset -gt $stream.Length-6) { return $false }
        $stream.Position=$offset
        $pe=[byte[]]::new(6)
        $stream.ReadExactly($pe)
        return [BitConverter]::ToUInt32($pe,0) -eq 0x00004550 -and [BitConverter]::ToUInt16($pe,4) -eq 0x8664
    } catch [NotSupportedException] {
        Stop-ClcError Clc.HostingUnavailable "Could not validate the $Resource. The file must use a native local NTFS volume."
    } catch {
        $detail=if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { $_.Exception.Message }
            else { 'Check local read access and the x64 .NET 10 Hosting Bundle installation.' }
        Stop-ClcError Clc.HostingUnavailable "Could not validate the $Resource. $detail"
    }
}

function Get-ClcHostingRuntime {
    param($Manager)
    $programFiles=[Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    if (-not $programFiles) { Stop-ClcError Clc.HostingUnavailable 'Could not resolve native Program Files for the x64 .NET 10 Hosting Bundle.' }
    $dotnet=Join-Path $programFiles 'dotnet\dotnet.exe'
    $ancm=Join-Path $programFiles 'IIS\Asp.Net Core Module\V2\aspnetcorev2.dll'
    try {
        $modules=@($Manager.GetApplicationHostConfiguration().GetSection('system.webServer/globalModules').GetCollection() |
            Where-Object { $_['name'] -ceq 'AspNetCoreModuleV2' })
        $image=if ($modules.Count -eq 1) { [string]$modules[0]['image'] }
    } catch { Stop-ClcError Clc.HostingUnavailable 'Could not read the IIS global module registration. Check local IIS configuration access.' }
    if ($modules.Count -ne 1) {
        Stop-ClcError Clc.HostingUnavailable 'IIS must register exactly one AspNetCoreModuleV2. Check the x64 .NET 10 Hosting Bundle installation.'
    }
    # The Hosting Bundle owns the x64 module path. An IIS image value alone cannot admit another system file.
    if (-not $image.Replace('%ProgramFiles%',$programFiles,[StringComparison]::OrdinalIgnoreCase).Equals($ancm,[StringComparison]::OrdinalIgnoreCase)) {
        Stop-ClcError Clc.HostingUnavailable 'AspNetCoreModuleV2 must point to the x64 Hosting Bundle DLL under native Program Files.'
    }
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        if (-not (Get-ClcFileX64 $dotnet $handles '.NET runtime executable')) {
            Stop-ClcError Clc.HostingUnavailable 'The native .NET runtime executable is not a valid x64 binary.'
        }
        if (-not (Get-ClcFileX64 $ancm $handles 'ASP.NET Core hosting module')) {
            Stop-ClcError Clc.HostingUnavailable 'The registered ASP.NET Core hosting module is not a valid x64 binary.'
        }
        try { $aspnetVersion=[Diagnostics.FileVersionInfo]::GetVersionInfo($ancm) }
        catch { Stop-ClcError Clc.HostingUnavailable 'Could not read the file version of the ASP.NET Core hosting module.' }
        # The .NET 10 Hosting Bundle registers ANCM V2 file version 20.x.
        if ($aspnetVersion.FileMajorPart -ne 20) {
            Stop-ClcError Clc.HostingUnavailable 'The registered ASP.NET Core hosting module must be ANCM V2 version 20.x from the .NET 10 Hosting Bundle.'
        }
        try {
            $bytes=[Clc.Host.Native]::ListRuntimes($dotnet)
            $list=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)
        } catch { Stop-ClcError Clc.HostingUnavailable 'The native .NET runtime executable could not list installed runtimes. Check dotnet --list-runtimes locally.' }
        foreach ($framework in @('Microsoft.NETCore.App','Microsoft.AspNetCore.App')) {
            if ($list -cnotmatch ('(?m)^'+[regex]::Escape($framework)+' 10\.0\.[0-9]+ \[')) {
                Stop-ClcError Clc.HostingUnavailable "The x64 .NET installation is missing a stable $framework 10.0 runtime."
            }
        }
        return $dotnet
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}

function Test-ClcStorageEntry {
    param([string] $Path)
    Assert-ClcPathSpelling $Path
    try { $handle=[Clc.Foundation.NativePaths]::OpenExistingOrNull($Path) }
    catch { Stop-ClcError Clc.UnsafePath 'Could not inspect the native storage entry. Check its path and read access.' }
    if ($null -eq $handle) { return $false }
    $handle.Dispose()
    return $true
}
function Assert-ClcStoragePath {
    param([string] $Path,[switch] $Directory,
        [ValidateSet('ManagedStorage','TrustedSystemDependency')][string] $Policy='ManagedStorage',[string] $Resource='Managed application storage')
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try { $null=Get-ClcPathObservation $Path $handles -Directory:$Directory -Policy $Policy }
    catch [NotSupportedException] { Stop-ClcError Clc.UnsafePath "$Resource. The path must use a native local NTFS volume." }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { Stop-ClcError Clc.UnsafePath "$Resource. $($_.Exception.Message)" }
        Stop-ClcError Clc.UnsafePath "$Resource. Could not open or inspect the native path. Check that it exists and is readable."
    }
    finally { foreach ($handle in $handles) { $handle.Dispose() } }
}
function Assert-ClcInitializationAccess {
    param($Layout)
    Assert-ClcStoragePath $Layout.programData -Directory -Policy TrustedSystemDependency -Resource 'Native ProgramData'
    try {
        $security=Get-ClcSecurityObservation $Layout.programData
        $access=Get-ClcEffectiveAccess $security.bytes (Get-ClcCallerSid)
    } catch { Stop-ClcError Clc.HostPreflightFailed 'Could not verify administrator access to native ProgramData. Inspect its access control in Windows.' }
    if (($access -band 4) -eq 0) {
        Stop-ClcError Clc.InsufficientAccess 'The deployment administrator needs permission to create a directory in native ProgramData.'
    }
    $iisConfig=Join-Path ([Clc.Foundation.NativePaths]::WindowsDirectory()) 'System32\inetsrv\config\applicationHost.config'
    Assert-ClcStoragePath $iisConfig -Policy TrustedSystemDependency -Resource 'IIS configuration file'
    try {
        $security=Get-ClcSecurityObservation $iisConfig
        $access=Get-ClcEffectiveAccess $security.bytes (Get-ClcCallerSid)
    } catch { Stop-ClcError Clc.HostPreflightFailed 'Could not verify administrator access to the IIS configuration file. Inspect its access control in Windows.' }
    if (($access -band 2) -eq 0) {
        Stop-ClcError Clc.InsufficientAccess 'The deployment administrator needs write access to local IIS configuration.'
    }
}

function New-ClcHostDirectory {
    param([string] $Path,[string] $RuntimeSid,[Security.AccessControl.FileSystemRights] $RuntimeRights,
        [switch] $InheritRuntimeRights)
    if (Test-ClcStorageEntry $Path) { Stop-ClcError Clc.ExistingResources 'A scaffold directory already exists. Inspect the partial or unrelated installation.' }
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true,$false)
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach ($id in $script:ClcAdministrators) {
        $rule=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($id),
            'FullControl','ContainerInherit, ObjectInherit','None','Allow')
        $acl.AddAccessRule($rule)
    }
    if ($RuntimeSid -and $RuntimeRights) {
        $inheritance=if ($InheritRuntimeRights) { 'ContainerInherit, ObjectInherit' } else { 'None' }
        $rule=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($RuntimeSid),
            $RuntimeRights,$inheritance,'None','Allow')
        $acl.AddAccessRule($rule)
    }
    [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path),$acl)
    Assert-ClcStoragePath $Path -Directory
    $security=Get-ClcSecurityObservation $Path
    if ($security.ownerSid -cnotin $script:ClcAdministrators) {
        Stop-ClcError Clc.DeploymentTrustBoundary 'The new directory must have an administrative owner.'
    }
    if (-not $RuntimeSid -or $RuntimeRights -ne 'Modify') {
        $null=Assert-ClcAccess $Path $script:ClcAdministrators $script:ClcAdministrators -Security $security
    }
}

function Resolve-ClcRuntimeSid {
    param([string] $Account)
    try {
        return [Security.Principal.NTAccount]::new($Account).Translate([Security.Principal.SecurityIdentifier]).Value
    } catch { Stop-ClcError Clc.RuntimeIdentity 'Set the dedicated pool to the expected specific service account and verify directory or local account resolution.' }
}

function Assert-ClcRuntimeIdentity {
    param([string] $RuntimeSid)
    $privileged=$script:ClcAdministrators+@((Get-ClcCallerSid),'S-1-5-19','S-1-5-20')
    if ($RuntimeSid -cin $privileged -or $RuntimeSid -like 'S-1-5-82-*') {
        Stop-ClcError Clc.RuntimeIdentity 'Configure a distinct nonadministrator service account for the application pool.'
    }
    $aces=($privileged | Select-Object -Unique | ForEach-Object {'(A;;0x1;;;'+$_+')'}) -join ''
    $descriptor=[Security.AccessControl.RawSecurityDescriptor]::new(('O:SYG:SYD:'+$aces))
    $bytes=[byte[]]::new($descriptor.BinaryLength)
    $descriptor.GetBinaryForm($bytes,0)
    if ((Get-ClcEffectiveAccess $bytes $RuntimeSid) -ne 0) {
        Stop-ClcError Clc.RuntimeIdentity 'Remove the runtime account from local Administrators, including indirect membership.'
    }
}

function Test-ClcRuntimeCanListParent {
    param([string] $Path,[string] $RuntimeSid,[string[]] $WorkerGroups)
    $parent=Get-ClcSecurityObservation ([IO.Path]::GetDirectoryName($Path))
    return ((Get-ClcEffectiveAccess $parent.bytes $RuntimeSid $WorkerGroups) -band 0x1) -ne 0
}

function Assert-ClcRuntimeAccess {
    param([string] $Path,[string] $RuntimeSid,[ValidateSet('Protected','Read','ReadFile','Write')][string] $Role,
        [string[]] $WorkerGroups=@(),$Cache=$null)
    if ($Role -ceq 'Write') {
        $security=Get-ClcSecurityObservation $Path
        Assert-ClcRuntimeMinimum $Path (Get-ClcEffectiveAccess $security.bytes $RuntimeSid $WorkerGroups) 0x1301bf
        Assert-ClcInheritedAccess $Path $security.bytes $RuntimeSid $WorkerGroups Logs
        return
    }
    $required=switch ($Role) { Read { 0x1200A9 } ReadFile { 0x120089 } Protected { 0 } }
    if ($Role -ceq 'ReadFile' -and $RuntimeSid -and (Test-ClcRuntimeCanListParent $Path $RuntimeSid $WorkerGroups)) {
        $required=0x120009 # Parent listing supplies Read Attributes. The required mask also scopes the cache.
    }
    $null=Assert-ClcAccess $Path $script:ClcAdministrators $script:ClcAdministrators $RuntimeSid $WorkerGroups -RequiredMask $required -Cache $Cache
}

function Assert-ClcApplicationAcl {
    param([string] $Path,[string] $RuntimeSid,[string[]] $WorkerGroups=@())
    $security=Get-ClcSecurityObservation $Path
    $null=Assert-ClcAccess $Path $script:ClcAdministrators $script:ClcAdministrators $RuntimeSid $WorkerGroups -RequiredMask 0x1200A9 -Security $security
    Assert-ClcInheritedAccess $Path $security.bytes $RuntimeSid $WorkerGroups Application
}

function Assert-ClcInheritedAccess {
    param([string] $Path,[byte[]] $Parent,[string] $RuntimeSid,[string[]] $WorkerGroups,
        [ValidateSet('Application','Config','NewDirectory','Logs')][string] $Role,[int] $Depth=2)
    $creator=if ($Role -ceq 'Logs') { $RuntimeSid }
    $required=if ($Role -ceq 'Logs') { 0x1301bf } else { 0x1200A9 }
    $seen=[Collections.Generic.HashSet[string]]::new()
    # A second generation tests inheritance after NoPropagateInherit entries expire.
    for ($level=0; $level -lt $Depth; $level++) {
        foreach ($directory in @($false,$true)) {
            if (-not $directory -and $Role -ceq 'NewDirectory') { continue }
            $child=[Clc.Host.Native]::InheritedDescriptor($Parent,$creator,$directory)
            # Each Config parent must pass the directory minimum, including list access.
            $minimum=if (-not $directory -and $Role -ceq 'Config') { 0x120009 } else { $required }
            if ($seen.Add("$minimum/$(Get-ClcBytesHash $child)")) {
                $access=Get-ClcEffectiveAccess $child $RuntimeSid $WorkerGroups
                if ($Role -cne 'Logs' -and ($access -band $script:ClcMutationMask) -ne 0) {
                    Stop-ClcError Clc.DeploymentTrustBoundary "Remove inherited IIS worker write access on '$Path'. Elevated deployment trusts its contents."
                }
                Assert-ClcRuntimeMinimum $Path $access $minimum
            }
            if ($directory) { $Parent=$child }
        }
    }
}

function Assert-ClcKeyAccess {
    param([string] $Path,[string] $RuntimeSid,[ValidateSet('Root','Directory','File')][string] $Kind,$Cache,[string[]] $WorkerGroups=@())
    try {
        $security=Get-ClcSecurityObservation $Path
        $cacheKey="$Kind/$RuntimeSid/$($WorkerGroups -join ',')/$($security.sha256)"
        if ($Kind -cne 'Root' -and $Cache.Contains($cacheKey)) { return }
        # NTFS grants READ_ATTRIBUTES through LIST_DIRECTORY on the already checked parent.
        $fileRead=0x120009 # FILE_GENERIC_READ without READ_ATTRIBUTES.
        $required=switch ($Kind) {
            Root      { 0x1000a3 } # The key repository also opens the root to read its attributes.
            Directory { 0x100023 } # Synchronize, traverse, list and add file.
            File      { $fileRead }
        }
        $owners=$script:ClcAdministrators+@($RuntimeSid)
        $null=Assert-ClcAccess $Path $owners ($owners+@('S-1-3-0')) -Security $security
        $access=Get-ClcEffectiveAccess $security.bytes $RuntimeSid $WorkerGroups
        if ($Kind -ceq 'Root' -and ($access -band $required) -eq ($required -bxor 0x80) -and
            (Test-ClcRuntimeCanListParent $Path $RuntimeSid $WorkerGroups)) {
            $access=$access -bor 0x80
        }
        if (($access -band $required) -ne $required) { Stop-ClcError Clc.RuntimeAccess }
        if ($Kind -ne 'File') {
            # The writer writes through its create handle. Later opens need rename and read access.
            $child=[Clc.Host.Native]::InheritedDescriptor($security.bytes,$RuntimeSid,$false)
            $fileAccess=Get-ClcEffectiveAccess $child $RuntimeSid $WorkerGroups
            if (($fileAccess -band $fileRead) -ne $fileRead -or
                (($fileAccess -band 0x10000) -eq 0 -and ($access -band 0x40) -eq 0)) {
                Stop-ClcError Clc.RuntimeAccess
            }
        }
        if ($Kind -cne 'Root') { $null=$Cache.Add($cacheKey) }
    } catch {
        if ($_.FullyQualifiedErrorId -like 'Clc.DeploymentTrustBoundary,*') { throw }
        $location=switch ($Kind) {
            Root      { 'root access, including Read Attributes, and file inheritance for key creation and rename' }
            Directory { 'directory access and file inheritance for key creation and rename' }
            File      { 'file read access' }
        }
        Stop-ClcError Clc.KeyStoreAccess "Verify the IIS worker's $location at '$Path'."
    }
}

function Assert-ClcSafeDescendants {
    param([string] $Root,[string] $ConfigRuntimeSid,[Diagnostics.Stopwatch] $Clock=$null,[string] $KeyRuntimeSid,[string[]] $WorkerGroups=@())
    if ($null -eq $Clock) { $Clock=[Diagnostics.Stopwatch]::StartNew() }
    $directoryHandles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $rootFacts=Get-ClcPathObservation $Root $directoryHandles -Directory
        $queue=[Collections.Generic.Queue[object]]::new(); $queue.Enqueue($rootFacts)
        $count=0
        $aclCache=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if ($KeyRuntimeSid) { Assert-ClcKeyAccess $Root $KeyRuntimeSid Root $aclCache $WorkerGroups }
        while ($queue.Count -gt 0) {
            $parent=$queue.Dequeue()
            foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($parent.CanonicalPath)) {
                Assert-ClcDeadline $Clock; $count++; if ($count -gt 20000) { Stop-ClcError Clc.UnsafePath }
                $directory=([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::Directory) -ne 0
                $handles=[Collections.Generic.List[IDisposable]]::new()
                try {
                    $facts=Get-ClcChildPathObservation $path $parent $handles -Directory:$directory
                    if ($ConfigRuntimeSid) {
                        $null=Assert-ClcAccess $path $script:ClcAdministrators $script:ClcAdministrators $ConfigRuntimeSid $WorkerGroups -Cache $aclCache
                    }
                    if ($KeyRuntimeSid) {
                        $kind=if ($directory) { 'Directory' } else { 'File' }
                        Assert-ClcKeyAccess $path $KeyRuntimeSid $kind $aclCache $WorkerGroups
                    }
                    if ($directory) { $queue.Enqueue($facts); foreach ($handle in $handles) { $directoryHandles.Add($handle) }; $handles.Clear() }
                } finally { foreach ($handle in $handles) { $handle.Dispose() } }
            }
        }
        Assert-ClcDeadline $Clock
    } finally { foreach ($handle in $directoryHandles) { $handle.Dispose() } }
}

function Assert-ClcHostDirectoryAccess {
    param($Layout,[string] $RuntimeSid,[string[]] $WorkerGroups,[switch] $Scaffold)
    $cache=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $protected=@($Layout.root,$Layout.deployment,$Layout.inbox)
    if (-not $Scaffold) { $protected+=@($Layout.hostRecord,$Layout.state) }
    foreach ($path in $protected) {
        Assert-ClcRuntimeAccess $path $RuntimeSid Protected $WorkerGroups $cache
    }
    if (Test-ClcStorageEntry $Layout.lock) {
        Assert-ClcStoragePath $Layout.lock
        # A lock created by the elevated runner can have that account as its owner.
        $owners=$script:ClcAdministrators+@((Get-ClcCallerSid))
        $null=Assert-ClcAccess $Layout.lock $owners $script:ClcAdministrators $RuntimeSid $WorkerGroups -Cache $cache
    }
    Assert-ClcApplicationAcl $Layout.application $RuntimeSid $WorkerGroups
    $configRoot=Join-Path $Layout.root 'Config'
    Assert-ClcRuntimeAccess $configRoot $RuntimeSid Read $WorkerGroups $cache
    if (-not $Scaffold -or (Test-ClcStorageEntry $Layout.config)) {
        Assert-ClcRuntimeAccess $Layout.config $RuntimeSid ReadFile $WorkerGroups $cache
    }
    if ($Scaffold) {
        $rootAcl=Get-ClcSecurityObservation $Layout.root
        Assert-ClcRuntimeMinimum $Layout.root (Get-ClcEffectiveAccess $rootAcl.bytes $RuntimeSid $WorkerGroups) 0x20
        Assert-ClcInheritedAccess $configRoot (Get-ClcSecurityObservation $configRoot).bytes $RuntimeSid $WorkerGroups Config
    }
    Assert-ClcRuntimeAccess $Layout.logs $RuntimeSid Write $WorkerGroups $cache
    Assert-ClcSafeDescendants $configRoot -ConfigRuntimeSid $RuntimeSid -WorkerGroups $WorkerGroups
    Assert-ClcSafeDescendants $Layout.keys -KeyRuntimeSid $RuntimeSid -WorkerGroups $WorkerGroups
    Assert-ClcProtectedParents $Layout.programData $RuntimeSid $WorkerGroups
}

function Assert-ClcProtectedParents {
    param([string] $Path,[string] $RuntimeSid,[string[]] $WorkerGroups)
    $cursor=$Path
    while ($cursor) {
        $acl=Get-ClcSecurityObservation $cursor
        if (((Get-ClcEffectiveAccess $acl.bytes $RuntimeSid $WorkerGroups) -band 0x000D0040) -ne 0 -or $acl.ownerSid -ceq $RuntimeSid) {
            Stop-ClcError Clc.DeploymentTrustBoundary "Remove IIS worker delete or security-control access at '$cursor'. It protects elevated deployment resources."
        }
        $cursor=[IO.Path]::GetDirectoryName($cursor)
    }
}

function Assert-ClcRuntimeIisStorage {
    param([string] $RuntimeSid,[string[]] $WorkerGroups)
    $directory=Join-Path ([Clc.Foundation.NativePaths]::WindowsDirectory()) 'System32\inetsrv\config'
    Assert-ClcProtectedParents $directory $RuntimeSid $WorkerGroups
    foreach ($name in @('applicationHost.config','redirection.config')) {
        $path=Join-Path $directory $name
        if ($name -ceq 'redirection.config' -and -not (Test-ClcStorageEntry $path)) { continue }
        Assert-ClcStoragePath $path -Policy TrustedSystemDependency -Resource 'Native IIS configuration'
        $acl=Get-ClcSecurityObservation $path
        if (((Get-ClcEffectiveAccess $acl.bytes $RuntimeSid $WorkerGroups) -band $script:ClcMutationMask) -ne 0 -or $acl.ownerSid -ceq $RuntimeSid) {
            Stop-ClcError Clc.DeploymentTrustBoundary 'Remove IIS worker write or security-control access to the native IIS configuration.'
        }
    }
}

function Open-ClcHostContext {
    param([string] $ApplicationId,[string] $TargetId,[string] $ExpectedRuntimeAccount,[string] $RuntimeEnvironment,
        [switch] $Recovery)
    Assert-ClcId $TargetId
    Assert-ClcPlatform
    $layout=Get-ClcHostLayout $ApplicationId
    $manager=Open-ClcIis
    try {
        if (-not (Test-ClcStorageEntry $layout.root)) { Stop-ClcError Clc.NotInitialized 'Run initialization Preview to check for existing IIS resources before scaffolding.' }
        Assert-ClcStoragePath $layout.root -Directory
        if (-not (Test-ClcStorageEntry $layout.hostRecord)) { Stop-ClcError Clc.ExistingResources 'The application root exists without a completed host record. Inspect the partial or existing resources.' }
        foreach ($name in $script:ClcHostDirectories) { Assert-ClcStoragePath (Join-Path $layout.root $name) -Directory }
        $target=Read-ClcLocalRecord $layout.hostRecord host
        if ($target.applicationId -cne $ApplicationId -or $target.targetId -cne $TargetId -or $target.applicationRoot -ine $layout.application) {
            Stop-ClcError Clc.TargetMismatch 'Select the application and deployment target recorded by initialization.'
        }
        $resources=Get-ClcIisResources $manager $target
        Assert-ClcIisOwnership $manager $target $resources
        Assert-ClcIisPhysicalIsolation $manager $target
        if ($resources.site.Id -ne $target.siteId -or -not (Test-ClcIisPoolSettings $resources.pool)) {
            Stop-ClcError Clc.IisSettings 'Verify the recorded IIS site and standard dedicated one-worker pool settings.'
        }

        $state=Read-ClcLocalRecord $layout.state state
        if ($null -ne $state.pending -and -not $Recovery) {
            Assert-ClcHostState @{target=$target;state=$state;iis=$null}
        }
        $runtime=Get-ClcHostingRuntime $manager
        $findings=[Collections.Generic.List[object]]::new()
        $sid=$null
        $workerGroups=@()
        try {
            if ($resources.pool.ProcessModel.IdentityType.ToString() -cne 'SpecificUser') { Stop-ClcError Clc.RuntimeIdentity 'Configure the expected service account on the dedicated pool in IIS Manager.' }
            $sid=Resolve-ClcRuntimeSid $ExpectedRuntimeAccount
            if ((Resolve-ClcRuntimeSid $resources.pool.ProcessModel.UserName) -cne $sid) { Stop-ClcError Clc.RuntimeIdentity 'The pool identity must resolve to the expected service account.' }
            Assert-ClcRuntimeIdentity $sid
            $workerGroups=@(Get-ClcIisWorkerGroups $resources.pool)
        } catch { $findings.Add(@{code='Clc.RuntimeIdentity';message='Configure the expected distinct nonadministrator service account in IIS Manager and verify account resolution.'}); $sid=$null }
        $bindings=Get-ClcIisBindingSnapshot $manager $resources.site
        foreach ($finding in $bindings.findings) { $findings.Add($finding) }
        if (-not (Test-ClcStorageEntry $layout.config)) {
            $findings.Add(@{code='Clc.ConfigurationMissing';message='Provision Config\application.json and the application dependencies before deployment.'})
        } else {

            Assert-ClcStoragePath $layout.config
            $configurationInfo=[IO.FileInfo]::new($layout.config)
            if ($configurationInfo.Length -le 0 -or $configurationInfo.Length -gt 4194304) {
                $findings.Add(@{code='Clc.ConfigurationInvalid';message='Provision a nonempty external configuration file of at most 4 MiB.'})
            }
            if ($null -ne $sid) {
                try {
                    Assert-ClcHostDirectoryAccess $layout $sid $workerGroups
                    Assert-ClcRuntimeIisStorage $sid $workerGroups
                }
                catch {
                    $finding=Get-ClcSafeFinding $_
                    if ($finding.code -cin @('Clc.KeyStoreAccess','Clc.InsufficientRuntimeAccess','Clc.DeploymentTrustBoundary')) { $findings.Add($finding) }
                    else { $findings.Add(@{code='Clc.RuntimeAccess';message='Verify inherited runtime Read and Execute on Application and Config, Modify on Keys and Logs, and write isolation for the remaining directories.'}) }
                }
            }
        }

        if (-not (Test-ClcIisEnvironment $manager $resources $RuntimeEnvironment -SkipApplicationConfiguration:($Recovery -or -not $sid) `
                -InspectSiteConfiguration -RuntimeSid $sid -WorkerGroups $workerGroups)) {
            $findings.Add(@{code='Clc.IisEnvironment';message='Set the expected ASP.NET Core environment on the dedicated pool. Check machine, pool defaults and site ANCM settings for conflicting overrides.'})
        }
        $iis=Get-ClcIisState $manager $resources
        $stopSeconds=[int][Math]::Clamp([Math]::Ceiling($resources.pool.ProcessModel.ShutdownTimeLimit.TotalSeconds)+5,60,605)
        $context=@{bindings=$bindings;readiness=$null;target=$target;layout=$layout;siteId=$target.siteId;runtimeSid=$sid;workerGroups=$workerGroups;dotnet=$runtime;environment=$RuntimeEnvironment;
            ignoreLiveWebConfig=[bool]$Recovery;iis=$iis;iisStopSeconds=$stopSeconds;state=$state;findings=$findings.ToArray()}
        Assert-ClcHostState $context -Recovery:$Recovery
        return $context
    } finally { $manager.Dispose() }
}
