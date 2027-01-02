
$script:ClcStorageParent = 'clc-apps'
$script:ClcHostDirectories = @('Application','Config','Keys','Logs','Inbox','Deployment')

$script:ClcTraversal = [Security.AccessControl.FileSystemRights]'Traverse, ReadAttributes'

function Get-ClcHostLayout {
    param([string] $ApplicationId,[switch] $Flat)
    Assert-ClcId $ApplicationId
    $programData=Get-ClcProgramDataRoot
    $parent=[IO.Path]::Combine($programData,$script:ClcStorageParent)
    $legacy=[IO.Path]::Combine($programData,'clc-'+$ApplicationId)
    if ($Flat -and $legacy -ieq $parent) {
        Stop-ClcError Clc.ExistingResources 'The flat apps root is the shared parent. Plan a separate cutover instead of moving it into itself.'
    }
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

function Assert-ClcStandardNamespace {
    param($Layout)
    Assert-ClcNamespaceDirectory $Layout.parent
    if (-not (Test-ClcStorageEntry $Layout.parent)) { return }

    # A flat installation of ID apps owns the parent itself. A nested ID
    # deployment keeps its records one level deeper, under deployment\Deployment.
    $records=[IO.Path]::Combine($Layout.parent,'Deployment')
    if (Test-ClcStorageEntry $records) {
        Assert-ClcStoragePath $records -Directory
        # A partly provisioned flat scaffold can predate both records.
        if ([IO.Path]::GetFileName([Clc.Deployment.NativeStorage]::PhysicalPath($records)) -ceq 'Deployment' -and
            (Test-ClcStorageEntry ([IO.Path]::Combine($Layout.parent,'Application')))) {
            Stop-ClcError Clc.ExistingResources 'Possible flat apps scaffold at the shared parent. Preserve it and plan a separate cutover.'
        }
        foreach ($name in 'host.json','state.json','deployment.lock') {
            if (Test-ClcStorageEntry ([IO.Path]::Combine($records,$name))) {
                Stop-ClcError Clc.ExistingResources 'Possible flat apps installation at the shared parent. Preserve the records and plan a separate cutover.'
            }
        }
    }
    Assert-ClcNamespaceDirectory $Layout.root
}

function Assert-ClcStandardLayout {
    param($Layout)
    if ($Layout.legacy -ine $Layout.parent -and (Test-ClcStorageEntry $Layout.legacy)) {
        Stop-ClcError Clc.ExistingResources 'Flat storage exists for this ID. Keep the matching old toolkit pin or complete the explicit ProgramData migration. Never initialize over it.'
    }
    Assert-ClcStandardNamespace $Layout
}

function Set-ClcTraversal {
    param([string] $Path,[string] $RuntimeSid)
    if (-not (Test-ClcStorageEntry $Path)) {
        New-ClcHostDirectory $Path $RuntimeSid $script:ClcTraversal
        return
    }
    Assert-ClcStoragePath $Path -Directory
    if (-not $RuntimeSid) { return }
    try {
        [Clc.Deployment.NativeStorage]::AddDirectoryAccess($Path,
            [Security.Principal.SecurityIdentifier]::new($RuntimeSid),[int]$script:ClcTraversal)
    } catch {
        Stop-ClcError Clc.InsufficientAccess "Could not add directory-only traversal on '$Path'. Check the commissioning account's access to read and update permissions."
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
            if (Test-ClcPathAncestry ([IO.Path]::Combine([IO.Path]::GetDirectoryName($shared),'clc')) $path) {
                Stop-ClcError Clc.UnsafePath 'Persistent storage must not redirect into the previous CLC parent.'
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
