
$script:ClcHostDirectories = @('Application','Config','Keys','Logs','Inbox','Deployment')

$script:ClcTraversal = [Security.AccessControl.FileSystemRights]'Traverse, ReadAttributes'

function Get-ClcHostLayout {
    param([string] $ApplicationId,[switch] $Flat)
    Assert-ClcId $ApplicationId
    $programData=Get-ClcProgramDataRoot
    $parent=[IO.Path]::Combine($programData,'clc')
    $legacy=[IO.Path]::Combine($programData,'clc-'+$ApplicationId)
    $root=if ($Flat) { $legacy } else { [IO.Path]::Combine($parent,$ApplicationId) }
    Assert-ClcPathSpelling $root
    $deployment=[IO.Path]::Combine($root,'Deployment')
    return @{root=$root;parent=$parent;legacy=$legacy;programData=$programData;deployment=$deployment;application=([IO.Path]::Combine($root,'Application'));
        config=([IO.Path]::Combine($root,'Config\application.json'));keys=([IO.Path]::Combine($root,'Keys'));logs=([IO.Path]::Combine($root,'Logs'));
        inbox=([IO.Path]::Combine($root,'Inbox'));hostRecord=([IO.Path]::Combine($deployment,'host.json'));state=([IO.Path]::Combine($deployment,'state.json'));
        lock=([IO.Path]::Combine($deployment,'deployment.lock'))}
}

function Assert-ClcNamespaceDirectory {
    param([string] $Path)
    Assert-ClcStoragePath $Path -Directory -AllowMissing
    if ((Test-ClcStorageEntry $Path) -and
        [IO.Path]::GetFileName([Clc.Deployment.NativeStorage]::PhysicalPath($Path)) -cne [IO.Path]::GetFileName($Path)) {
        Stop-ClcError Clc.UnsafePath "Use the exact lowercase directory name at '$Path'."
    }
}

function Assert-ClcStandardLayout {
    param($Layout)
    if (Test-ClcStorageEntry $Layout.legacy) {
        Stop-ClcError Clc.ExistingResources 'Flat storage exists for this ID. Keep the matching old toolkit pin or complete the explicit ProgramData migration. Never initialize over it.'
    }
    Assert-ClcNamespaceDirectory $Layout.parent
    if (Test-ClcStorageEntry $Layout.parent) {
        Set-ClcTraversal $Layout.parent -Shared -Preview
        Assert-ClcNamespaceDirectory $Layout.root
    }
}

function Set-ClcTraversal {
    param([string] $Path,[string] $RuntimeSid,[switch] $Shared,[switch] $Preview)
    if (-not (Test-ClcStorageEntry $Path)) {
        if (-not $Preview) { New-ClcHostDirectory $Path $RuntimeSid $script:ClcTraversal }
        return
    }
    Assert-ClcStoragePath $Path -Directory
    $directory=[IO.DirectoryInfo]::new($Path)
    $acl=[IO.FileSystemAclExtensions]::GetAccessControl($directory)
    $remaining=[int]$script:ClcTraversal
    $unsafe=[Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    $sidType=[Security.Principal.SecurityIdentifier]
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    try { $trusted=@('S-1-5-18','S-1-5-32-544',$identity.User.Value) }
    finally { $identity.Dispose() }
    if ($Shared -and $acl.GetOwner($sidType).Value -notin $trusted) {
        Stop-ClcError Clc.InsufficientAccess 'Review the shared parent owner. Use SYSTEM, Administrators or the commissioning administrator. Ownership will not be changed.'
    }
    foreach ($rule in $acl.GetAccessRules($true,$true,$sidType)) {
        $id=$rule.IdentityReference.Value
        $worker=$id -eq $RuntimeSid
        $broad=$id -in 'S-1-1-0','S-1-5-11','S-1-5-32-545','S-1-5-32-568'
        if ($rule.AccessControlType -eq 'Allow') {
            if ((($worker -or $broad) -and (($rule.FileSystemRights -band $unsafe) -or
                ($Shared -and $rule.InheritanceFlags -ne 'None'))) -or
                ($Shared -and $id -notin $trusted -and ($rule.FileSystemRights -band $unsafe))) {
                Stop-ClcError Clc.InsufficientAccess "Review unsafe write or inheritable runtime access on '$Path'. No existing grants will be removed."
            }
            if ($worker -and -not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) {
                $remaining=$remaining -band (-bnot [int]$rule.FileSystemRights)
            }
        } elseif (($worker -or $broad) -and ($rule.FileSystemRights -band $script:ClcTraversal) -and
            -not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) {
            Stop-ClcError Clc.InsufficientAccess "Review the existing traversal or metadata deny on '$Path'."
        }
    }
    if ($RuntimeSid -and $remaining -and -not $Preview) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($RuntimeSid),$remaining,'None','None','Allow'))
        [Clc.Deployment.NativeStorage]::SetDirectoryDacl($Path,$acl.GetSecurityDescriptorBinaryForm())
    }
}

function Assert-ClcPlatform {
    $version=$PSVersionTable.PSVersion
    if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64' -or
        $version.Major -ne 7 -or $version.PreReleaseLabel -or $version -lt [semver]'7.6.6') {
        Stop-ClcError Clc.PlatformUnsupported 'Use stable x64 PowerShell 7.6.6 or later within 7.x on the supported Windows Server 2022 host.'
    }
    if (-not (Test-ClcAdministratorToken)) {
        Stop-ClcError Clc.InsufficientAccess 'Run under an enabled elevated local Administrators token.'
    }
}

function Get-ClcHostingRuntime {
    param($Manager)
    $programFiles=[Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    $dotnet=Join-Path $programFiles 'dotnet\dotnet.exe'
    try {
        $modules=$Manager.GetApplicationHostConfiguration().GetSection('system.webServer/globalModules').GetCollection()
        $module=$modules | Where-Object { $_['name'] -ieq 'AspNetCoreModuleV2' } | Select-Object -First 1
        if ($null -eq $module -or -not [IO.File]::Exists([Environment]::ExpandEnvironmentVariables($module['image']))) {
            throw 'Missing ANCM registration.'
        }
        $runtime=[Clc.Lifecycle.V2.NativeProcess]::Run($dotnet,[string[]]@('--list-runtimes'),65536,10000)
        if ($runtime.ExitCode -ne 0 -or $runtime.Overflow) { throw 'Cannot list runtimes.' }
        $list=[Text.Encoding]::UTF8.GetString($runtime.Bytes)
    } catch {
        Stop-ClcError Clc.HostingUnavailable 'Verify that IIS registers AspNetCoreModuleV2 and the native x64 .NET 10 Hosting Bundle is installed.'
    }
    foreach ($framework in @('Microsoft.NETCore.App','Microsoft.AspNetCore.App')) {
        if ($list -cnotmatch ('(?m)^'+[regex]::Escape($framework)+' 10\.0\.[0-9]+ \[')) {
            Stop-ClcError Clc.HostingUnavailable "Install the x64 $framework 10.0 runtime."
        }
    }
    return $dotnet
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
    param([string] $Account)
    try { return [Clc.Host.Account]::ResolveUserSid($Account) }
    catch {
        Stop-ClcError Clc.RuntimeIdentity 'Specify a resolvable local or domain Windows user account for the IIS SpecificUser identity. Verify the account name and directory availability.'
    }
}

function Assert-ClcPersistentIsolation {
    param($Layout)
    $managed=@($Layout.application,$Layout.deployment)
    $managedPhysical=$null
    $pending=[Collections.Generic.Stack[IO.FileSystemInfo]]::new()
    $visited=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in @('Config','Keys','Logs')) {
        $path=Join-Path $Layout.root $name
        if (Test-ClcStorageEntry $path) { $pending.Push([IO.DirectoryInfo]::new($path)) }
    }
    while ($pending.Count) {
        $entry=$pending.Pop()
        $path=$entry.FullName
        $attributes=$entry.Attributes
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            try { $path=[Clc.Deployment.NativeStorage]::PhysicalPath($path) }
            catch { Stop-ClcError Clc.UnsafePath "Could not resolve redirected persistent storage '$($entry.FullName)'. Verify that it is separate from Application and Deployment." }
            if ($null -eq $managedPhysical) {
                $managedPhysical=@(foreach ($root in $managed) { Get-ClcIisPhysicalRoot $root })
            }
            for ($i=0; $i -lt $managed.Count; $i++) {
                $physical=$managedPhysical[$i]
                if ((Test-ClcPathAncestry $path $physical) -or (Test-ClcPathAncestry $physical $path)) {
                    Stop-ClcError Clc.UnsafePath "Persistent storage '$($entry.FullName)' overlaps managed content at '$($managed[$i])'."
                }
            }
            $shared=Get-ClcIisPhysicalRoot $Layout.parent
            if ((Test-ClcPathAncestry $shared $path) -and -not (Test-ClcPathAncestry (Get-ClcIisPhysicalRoot $Layout.root) $path)) {
                Stop-ClcError Clc.UnsafePath 'Persistent storage must not redirect into another application namespace.'
            }
            if (-not $visited.Add($path)) { continue }
        }
        if ($attributes -band [IO.FileAttributes]::Directory) {
            try {
                foreach ($child in [IO.DirectoryInfo]::new($path).EnumerateFileSystemInfos()) {
                    if ($child.Attributes -band [IO.FileAttributes]'Directory, ReparsePoint') { $pending.Push($child) }
                }
            } catch [IO.DirectoryNotFoundException] {
                # A regular directory can disappear during log rotation.
            } catch {
                Stop-ClcError Clc.UnsafePath "Could not inspect persistent storage under '$($entry.FullName)'. Check access to its directories and redirects."
            }
        }
    }
}

function Read-ClcTarget {
    param($Layout,[string] $ApplicationId,[string] $TargetId)
    Assert-ClcStandardLayout $Layout
    if (-not (Test-ClcStorageEntry $Layout.root)) {
        Stop-ClcError Clc.NotInitialized "Initialize the deployment target at '$($Layout.root)'."
    }
    $target=Read-ClcLocalRecord $Layout.hostRecord host
    if ($target.applicationId -cne $ApplicationId -or $target.targetId -cne $TargetId -or $target.applicationRoot -ine $Layout.application) {
        Stop-ClcError Clc.TargetMismatch 'Select the application and target recorded by initialization.'
    }
    return $target
}

function Open-ClcHostContext {
    param([string] $ApplicationId,[string] $TargetId,[string] $ExpectedRuntimeAccount,[string] $RuntimeEnvironment,
        [switch] $ObserveEnvironment,[string] $Hostname)
    Assert-ClcId $TargetId
    $layout=Get-ClcHostLayout $ApplicationId
    $target=Read-ClcTarget $layout $ApplicationId $TargetId
    Assert-ClcStoragePath $layout.application -Directory
    Assert-ClcStoragePath $layout.deployment -Directory
    Assert-ClcPersistentIsolation $layout
    $state=Read-ClcLocalRecord $layout.state state
    if ($state.applicationId -cne $ApplicationId -or $state.targetId -cne $TargetId) { Stop-ClcError Clc.TargetMismatch 'Local host and state records name different targets.' }
    $manager=Open-ClcIis
    try {
        $resources=Get-ClcIisResources $manager $target
        Assert-ClcIisOwnership $manager $target $resources
        Assert-ClcIisPhysicalIsolation $manager $target
        if ($resources.site.Id -ne $target.siteId -or -not (Test-ClcIisPoolSettings $resources.pool)) {
            Stop-ClcError Clc.IisSettings 'Verify the recorded IIS site and its dedicated x64 Integrated pool with one worker.'
        }
        $dotnet=Get-ClcHostingRuntime $manager
        $bindings=Get-ClcIisBindingSnapshot $manager $resources.site -Hostname (Resolve-ClcHostname $Hostname)
        $findings=@($bindings.findings)
        try {
            if ($resources.pool.ProcessModel.IdentityType.ToString() -cne 'SpecificUser' -or
                (Resolve-ClcRuntimeSid $resources.pool.ProcessModel.UserName) -cne (Resolve-ClcRuntimeSid $ExpectedRuntimeAccount)) {
                throw 'Unexpected pool identity.'
            }
        } catch {
            $findings+=@{code='Clc.RuntimeIdentity';message="Configure the expected SpecificUser account for '$($target.applicationPoolName)' in IIS Manager."}
        }
        # Keep the missing-hostname finding when an unbound site has no runtime object.
        $unbound=$Hostname -and $resources.site.Bindings.Count -eq 0
        $iis=Get-ClcIisState $manager $resources -UnboundInitialization:$unbound
        $stopSeconds=[int][Math]::Clamp([Math]::Ceiling($resources.pool.ProcessModel.ShutdownTimeLimit.TotalSeconds)+5,60,605)
        $warning=if ($ObserveEnvironment) { Get-ClcIisEnvironmentMismatch $manager $resources $RuntimeEnvironment }
        return @{bindings=$bindings;target=$target;layout=$layout;siteId=$target.siteId;dotnet=$dotnet;environment=$RuntimeEnvironment;
            iis=$iis;iisStopSeconds=$stopSeconds;state=$state;findings=$findings;environmentWarning=$warning;readiness=$null}
    } finally { $manager.Dispose() }
}
