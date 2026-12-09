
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
        [ValidateSet('ManagedStorage','TrustedSystemDependency')][string] $Policy='ManagedStorage',
        [string] $Resource='Managed application storage',[switch] $PassThru)
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $facts=Get-ClcPathObservation $Path $handles -Directory:$Directory -Policy $Policy
        if ($PassThru) { return $facts }
    }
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
    Assert-ClcCallerAccess $Layout.programData 4 'create the application namespace'
    Assert-ClcIisStorage -Write
}

function New-ClcHostDirectory {
    param([string] $Path,[string] $RuntimeSid,[Security.AccessControl.FileSystemRights] $RuntimeRights,
        [switch] $InheritRuntimeRights)
    if (Test-ClcStorageEntry $Path) { Stop-ClcError Clc.ExistingResources 'A scaffold directory already exists. Inspect the partial or unrelated installation.' }
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true,$false)
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    foreach ($id in @('S-1-5-18','S-1-5-32-544')) {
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
}

function Resolve-ClcRuntimeSid {
    param([string] $Account,[switch] $Pool)
    try {
        if ($Pool) { return [Security.Principal.NTAccount]::new($Account).Translate([Security.Principal.SecurityIdentifier]).Value }
        return [Clc.Host.Native]::ResolveUserSid($Account)
    } catch {
        if ($Pool) { Stop-ClcError Clc.RuntimeIdentity 'Verify the registered IIS pool SID.' }
        Stop-ClcError Clc.RuntimeIdentity 'Specify a resolvable local or domain Windows user account for the IIS SpecificUser identity. Verify the account name and directory availability.'
    }
}

function Get-ClcWorkerAccess {
    param([string] $Path,[string] $RuntimeSid,[string[]] $WorkerGroups,[string] $Operation,[byte[]] $Descriptor,$Cache)
    try {
        if ($null -eq $Descriptor) { $Descriptor=Get-ClcSecurityDescriptor $Path }
        return Get-ClcEffectiveAccess $Descriptor $RuntimeSid Worker $WorkerGroups $Cache
    } catch {
        Stop-ClcError Clc.InsufficientRuntimeAccess "Could not verify whether IIS worker '$RuntimeSid' can $Operation at '$Path'. Check effective access in Windows."
    }
}

function Assert-ClcRuntimeMinimum {
    param([string] $Path,[string] $RuntimeSid,[long] $Access,[long] $Required,[string] $Operation)
    if (($Access -band $Required) -ne $Required) {
        Stop-ClcError Clc.InsufficientRuntimeAccess "Grant IIS worker '$RuntimeSid' permission to $Operation at '$Path'."
    }
}

function Test-ClcRuntimeCanListParent {
    param([string] $Path,[string] $RuntimeSid,[string[]] $WorkerGroups,[byte[]] $ParentDescriptor,$Cache)
    $parent=[IO.Path]::GetDirectoryName($Path)
    return ((Get-ClcWorkerAccess $parent $RuntimeSid $WorkerGroups 'list the parent directory for Read Attributes' $ParentDescriptor $Cache) -band 0x1) -ne 0
}

function Assert-ClcRuntimeAccess {
    param([string] $Path,[string] $RuntimeSid,[ValidateSet('Read','ReadFile','Logs','Traverse')][string] $Role,
        [string[]] $WorkerGroups=@(),$Cache=$null,[byte[]] $Descriptor,[byte[]] $ParentDescriptor)
    $required,$operation=switch ($Role) {
        Read     { 0x1200a9,'read and execute' }
        ReadFile { 0x120089,'read external application configuration' }
        Logs     { 0x1000a7,'list, traverse and create files and directories in the log directory' }
        Traverse { 0x20,'traverse the application namespace' }
    }
    $access=Get-ClcWorkerAccess $Path $RuntimeSid $WorkerGroups $operation $Descriptor $Cache
    # NTFS can supply Read Attributes on a child through listing its parent.
    if (($required -band (-bnot $access)) -eq 0x80 -and
        (Test-ClcRuntimeCanListParent $Path $RuntimeSid $WorkerGroups $ParentDescriptor $Cache)) { $access=$access -bor 0x80 }
    Assert-ClcRuntimeMinimum $Path $RuntimeSid $access $required $operation
}

function Assert-ClcInheritedAccess {
    param([string] $Path,[string] $RuntimeSid,[string[]] $WorkerGroups,
        [ValidateSet('Application','ConfigFile','Logs')][string] $Role)
    try { $parent=Get-ClcSecurityDescriptor $Path }
    catch {
        Stop-ClcError Clc.InsufficientRuntimeAccess "Could not verify inherited access for IIS worker '$RuntimeSid' on new $Role content under '$Path'. Check the directory's access control in Windows."
    }
    $creator=if ($Role -ceq 'Logs') { $RuntimeSid }
    $cache=[Collections.Generic.Dictionary[string,long]]::new()
    $depth=if ($Role -ceq 'ConfigFile') { 1 } else { 2 }
    # A second generation tests inheritance after NoPropagateInherit entries expire.
    for ($level=0; $level -lt $Depth; $level++) {
        foreach ($directory in @($false,$true)) {
            if ($directory -and $Role -ceq 'ConfigFile') { continue }
            try { $child=[Clc.Host.Native]::InheritedDescriptor($parent,$creator,$directory) }
            catch {
                Stop-ClcError Clc.InsufficientRuntimeAccess "Could not verify inherited access for IIS worker '$RuntimeSid' on new $Role content under '$Path'. Check inheritance in Windows."
            }
            $minimum,$operation=switch ($Role) {
                # The root and each projected parent have already been checked for listing access.
                ConfigFile { 0x120009,'read a new configuration file' }
                Logs {
                    if ($directory) { 0x100027,'list, traverse and create entries in new log directories' }
                    else {
                        $rights=0x12011f # Read and write a log file without execute or file Read Attributes.
                        if (((Get-ClcWorkerAccess $Path $RuntimeSid $WorkerGroups 'maintain logs' $parent $cache) -band 0x40) -eq 0) {
                            $rights=$rights -bor 0x10000 # Delete on the file or Delete Child on the parent supports rotation.
                        }
                        $rights,'read, write and rotate new log files'
                    }
                }
                default { 0x120029,'read and execute newly deployed application content' }
            }
            $access=Get-ClcWorkerAccess $Path $RuntimeSid $WorkerGroups $operation $child $cache
            Assert-ClcRuntimeMinimum $Path $RuntimeSid $access $minimum $operation
            if ($directory) { $parent=$child }
        }
    }
}

function Assert-ClcKeyAccess {
    param([string] $Path,[string] $RuntimeSid,[ValidateSet('Root','Directory','File')][string] $Kind,$Cache,[string[]] $WorkerGroups=@())
    try {
        $descriptor=Get-ClcSecurityDescriptor $Path
        # NTFS grants READ_ATTRIBUTES through LIST_DIRECTORY on the already checked parent.
        $fileRead=0x120009 # FILE_GENERIC_READ without READ_ATTRIBUTES.
        $required=switch ($Kind) {
            Root      { 0x1000a3 } # The key repository also opens the root to read its attributes.
            Directory { 0x100023 } # Synchronize, traverse, list and add file.
            File      { $fileRead }
        }
        $access=Get-ClcEffectiveAccess $descriptor $RuntimeSid Worker $WorkerGroups $Cache
        if ($Kind -ceq 'Root' -and ($access -band $required) -eq ($required -bxor 0x80) -and
            (Test-ClcRuntimeCanListParent $Path $RuntimeSid $WorkerGroups)) {
            $access=$access -bor 0x80
        }
        if (($access -band $required) -ne $required) { Stop-ClcError Clc.RuntimeAccess }
        if ($Kind -ne 'File') {
            # The writer writes through its create handle. Later opens need rename and read access.
            $child=[Clc.Host.Native]::InheritedDescriptor($descriptor,$RuntimeSid,$false)
            $fileAccess=Get-ClcEffectiveAccess $child $RuntimeSid Worker $WorkerGroups $Cache
            if (($fileAccess -band $fileRead) -ne $fileRead -or
                (($fileAccess -band 0x10000) -eq 0 -and ($access -band 0x40) -eq 0)) {
                Stop-ClcError Clc.RuntimeAccess
            }
        }
    } catch {
        $location=switch ($Kind) {
            Root      { 'root access, including Read Attributes, and file inheritance for key creation and rename' }
            Directory { 'directory access and file inheritance for key creation and rename' }
            File      { 'file read access' }
        }
        Stop-ClcError Clc.KeyStoreAccess "Verify $location for IIS worker '$RuntimeSid' at '$Path'."
    }
}

function Assert-ClcSafeDescendants {
    param([string] $Root,[Diagnostics.Stopwatch] $Clock=$null,[string] $KeyRuntimeSid,[string[]] $WorkerGroups=@())
    if ($null -eq $Clock) { $Clock=[Diagnostics.Stopwatch]::StartNew() }
    $directoryHandles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $rootFacts=Get-ClcPathObservation $Root $directoryHandles -Directory
        $queue=[Collections.Generic.Queue[object]]::new(); $queue.Enqueue($rootFacts)
        $count=0
        $aclCache=[Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
        if ($KeyRuntimeSid) { Assert-ClcKeyAccess $Root $KeyRuntimeSid Root $aclCache $WorkerGroups }
        while ($queue.Count -gt 0) {
            $parent=$queue.Dequeue()
            foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($parent.CanonicalPath)) {
                Assert-ClcDeadline $Clock; $count++; if ($count -gt 20000) { Stop-ClcError Clc.UnsafePath }
                $directory=([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::Directory) -ne 0
                $handles=[Collections.Generic.List[IDisposable]]::new()
                try {
                    $facts=Get-ClcChildPathObservation $path $parent $handles -Directory:$directory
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
    Assert-ClcRuntimeAccess $Layout.application $RuntimeSid Read $WorkerGroups
    $configRoot=Join-Path $Layout.root 'Config'
    Assert-ClcRuntimeAccess $configRoot $RuntimeSid Read $WorkerGroups
    if (-not $Scaffold -or (Test-ClcStorageEntry $Layout.config)) {
        Assert-ClcRuntimeAccess $Layout.config $RuntimeSid ReadFile $WorkerGroups
    }
    if ($Scaffold) {
        Assert-ClcRuntimeAccess $Layout.root $RuntimeSid Traverse $WorkerGroups
        Assert-ClcInheritedAccess $Layout.application $RuntimeSid $WorkerGroups Application
        Assert-ClcInheritedAccess $configRoot $RuntimeSid $WorkerGroups ConfigFile
    }
    Assert-ClcRuntimeAccess $Layout.logs $RuntimeSid Logs $WorkerGroups
    Assert-ClcInheritedAccess $Layout.logs $RuntimeSid $WorkerGroups Logs
    Assert-ClcSafeDescendants $configRoot
    Assert-ClcSafeDescendants $Layout.keys -KeyRuntimeSid $RuntimeSid -WorkerGroups $WorkerGroups
}

function Read-ClcConfigurationFile {
    param($Layout,[Collections.Generic.List[IDisposable]] $Handles)
    try { return Read-ClcHeldFile $Layout.config $Handles 4194304 -NoCapture }
    catch [UnauthorizedAccessException] {
        Stop-ClcError Clc.InsufficientAccess "Grant deployment account '$(Get-ClcCallerSid)' read access to '$($Layout.config)'."
    }
}

function Open-ClcHostContext {
    param([string] $ApplicationId,[string] $TargetId,[string] $ExpectedRuntimeAccount,[string] $RuntimeEnvironment,
        [switch] $Recovery,[IO.FileStream] $HeldLock)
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
        Assert-ClcIisStorage -Write
        if (-not $Recovery) {
            Assert-ClcCallerAccess $layout.deployment 6 'create deployment records and attempt directories'
        }
        if ($null -eq $HeldLock) {
            if (Test-ClcStorageEntry $layout.lock) {
                $lockFacts=Assert-ClcStoragePath $layout.lock -PassThru
                if ($lockFacts.Attributes -band [IO.FileAttributes]::ReadOnly) {
                    Stop-ClcError Clc.InsufficientAccess "Clear the Read-only attribute on '$($layout.lock)' so the deployment lock can be opened for writing."
                }
                if ([IO.FileInfo]::new($layout.lock).Length -ne 0) {
                    Stop-ClcError Clc.UnsafePath "The deployment lock '$($layout.lock)' must be empty. Preserve it and check for an unexpected file."
                }
                Assert-ClcCallerAccess $layout.lock 0x12019f 'open the deployment lock for reading and writing' -AllowParentReadAttributes
            } else {
                $descriptor=[Clc.Host.Native]::InheritedDescriptor((Get-ClcSecurityDescriptor $layout.deployment),$null,$false)
                Assert-ClcCallerAccess $layout.lock 0x12019f 'reopen a new deployment lock for reading and writing' $descriptor -AllowParentReadAttributes
            }
            Assert-ClcRecordPublication $layout.state -Replace -ObserveOnly
        }
        $runtime=Get-ClcHostingRuntime $manager
        $findings=[Collections.Generic.List[object]]::new()
        $sid=$null
        $workerGroups=@()
        try {
            if ($resources.pool.ProcessModel.IdentityType.ToString() -cne 'SpecificUser') { Stop-ClcError Clc.RuntimeIdentity 'Configure the expected service account on the dedicated pool in IIS Manager.' }
            $sid=Resolve-ClcRuntimeSid $ExpectedRuntimeAccount
            if ((Resolve-ClcRuntimeSid $resources.pool.ProcessModel.UserName) -cne $sid) { Stop-ClcError Clc.RuntimeIdentity 'The pool identity must resolve to the expected service account.' }
            $workerGroups=@(Get-ClcIisWorkerGroups $resources.pool)
        } catch { $findings.Add(@{code='Clc.RuntimeIdentity';message='Configure the expected SpecificUser account in IIS Manager and verify account resolution and the pool logon settings.'}); $sid=$null }
        $bindings=Get-ClcIisBindingSnapshot $manager $resources.site
        foreach ($finding in $bindings.findings) { $findings.Add($finding) }
        if (-not (Test-ClcStorageEntry $layout.config)) {
            $findings.Add(@{code='Clc.ConfigurationMissing';message='Provision Config\application.json and the application dependencies before deployment.'})
        } else {

            Assert-ClcStoragePath $layout.config
            $configurationInfo=[IO.FileInfo]::new($layout.config)
            if ($configurationInfo.Length -le 0 -or $configurationInfo.Length -gt 4194304) {
                $findings.Add(@{code='Clc.ConfigurationInvalid';message='Provision a nonempty external configuration file of at most 4 MiB.'})
            } elseif ($null -eq $HeldLock) {
                $handles=[Collections.Generic.List[IDisposable]]::new()
                try { $null=Read-ClcConfigurationFile $layout $handles }
                finally { foreach ($handle in $handles) { $handle.Dispose() } }
            }
            if ($null -ne $sid) {
                try { Assert-ClcHostDirectoryAccess $layout $sid $workerGroups }
                catch {
                    $finding=Get-ClcSafeFinding $_
                    if ($finding.code -cin @('Clc.KeyStoreAccess','Clc.InsufficientRuntimeAccess','Clc.UnsafePath')) { $findings.Add($finding) }
                    else { $findings.Add(@{code='Clc.RuntimeAccess';message="Inspect Config and Keys storage and verify effective access for IIS worker '$sid' at '$($layout.root)'."}) }
                }
            }
        }

        if (-not (Test-ClcIisEnvironment $manager $resources $RuntimeEnvironment -SkipApplicationConfiguration:($Recovery -or -not $sid) -InspectSiteConfiguration)) {
            $findings.Add(@{code='Clc.IisEnvironment';message='Set the expected ASP.NET Core environment on the dedicated pool. Check machine, pool defaults and site ANCM settings for conflicting overrides.'})
        }
        $iis=Get-ClcIisState $manager $resources
        $stopSeconds=[int][Math]::Clamp([Math]::Ceiling($resources.pool.ProcessModel.ShutdownTimeLimit.TotalSeconds)+5,60,605)
        $context=@{bindings=$bindings;readiness=$null;target=$target;layout=$layout;siteId=$target.siteId;runtimeSid=$sid;workerGroups=$workerGroups;dotnet=$runtime;environment=$RuntimeEnvironment;
            ignoreLiveWebConfig=[bool]$Recovery;iis=$iis;iisStopSeconds=$stopSeconds;state=$state;findings=$findings.ToArray()}
        Assert-ClcHostState $context -Recovery:$Recovery
        if ($null -eq $HeldLock -and -not $Recovery) {
            $previousFiles=@(if ($null -ne $context.previous) { $context.previous.files })
            $prospective=Get-ClcAttemptPaths $layout ([guid]::NewGuid().ToString('D'))
            Assert-ClcDeploymentPaths $layout $prospective $previousFiles @()
            Assert-ClcPublicationTemporary $prospective.work -ProspectiveAttempt $prospective -PreviousFiles $previousFiles
        }
        return $context
    } finally { $manager.Dispose() }
}
