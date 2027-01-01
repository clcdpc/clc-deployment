# Run locally from an immutable checkout during exclusive maintenance. See docs/programdata-migration.md.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Preview','Apply')][string] $Operation,
    [Parameter(Mandatory)][string] $ApplicationId,
    [Parameter(Mandatory)][string] $TargetId,
    [Parameter(Mandatory)][string] $ExpectedRuntimeAccount,
    [Parameter(Mandatory)][string] $BackupRoot,
    [switch] $Rollback,
    [switch] $MaintenanceConfirmed
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$module=Import-Module "$PSScriptRoot/../src/Clc.Deployment/Clc.Deployment.psd1" -PassThru
& $module {
    param($Options)

    function Assert-MigrationPrivateDirectory {
        param($Path,$Sid)
        Assert-ClcStoragePath $Path -Directory
        $acl=[IO.FileSystemAclExtensions]::GetAccessControl([IO.DirectoryInfo]::new($Path))
        foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and
                $rule.IdentityReference.Value -in $Sid,'S-1-1-0','S-1-5-11','S-1-5-32-545','S-1-5-32-568') {
                Stop-ClcError Clc.InsufficientAccess 'Review runtime or broad access to backup, Deployment or Inbox before migration.'
            }
        }
    }

    function Assert-MigrationIis {
        param($Manager,$Plan,[string[]] $Allowed)
        $target=$Plan.target
        $resources=Get-ClcIisResources $Manager $target
        if ($null -eq $resources.site -or $resources.site.Id -ne $target.siteId -or $null -eq $resources.pool) {
            Stop-ClcError Clc.IisConflict 'Verify the recorded site, site ID and pool.'
        }
        $directory=$resources.site.Applications['/'].VirtualDirectories['/']
        $current=Resolve-ClcIisContentPath $directory.PhysicalPath
        if ($current -notin $Allowed) { Stop-ClcError Clc.IisConflict 'IIS does not point at the expected managed Application directory.' }
        $target.applicationRoot=$current
        Assert-ClcIisOwnership $Manager $target $resources
        foreach ($root in $Plan.flat.root,$Plan.standard.root) {
            # No other IIS content may overlap any part of either tree, including persistent storage.
            Assert-ClcIisPhysicalIsolation $Manager @{applicationRoot=$root;siteName=$target.siteName;applicationPoolName=$target.applicationPoolName}
        }
        Assert-ClcMaintenanceState $Manager $resources 'Layout migration'
        $model=$resources.pool.ProcessModel
        if ($model.IdentityType.ToString() -eq 'SpecificUser') {
            if ((Resolve-ClcRuntimeSid $model.UserName) -ne $Plan.sid) { Stop-ClcError Clc.RuntimeIdentity 'Check the expected pool account.' }
        } elseif ($model.IdentityType.ToString() -ne 'ApplicationPoolIdentity' -or $Plan.deployed) {
            Stop-ClcError Clc.RuntimeIdentity 'Verify the dedicated SpecificUser or the unprovisioned initial pool identity.'
        }
        return $directory
    }

    function Assert-MigrationTree {
        param($Layout,$Plan,$RecordName)
        $tree=Get-ClcTreeInventory $Layout.root -Migration -HeldLock $Layout.lock
        $name="application/Deployment/$RecordName"
        if ($RecordName -ceq 'host.json' -and
            (-not $tree.files.ContainsKey($name) -or $tree.files[$name].sha256 -cne (Get-ClcBytesHash (Get-MigrationHostBytes $Plan $Layout)))) {
            Stop-ClcError Clc.TargetMismatch 'The live host record differs from the verified migration pair.'
        }
        if (-not $tree.files.Remove($name) -or (Get-ClcTreeHash $tree) -cne $Plan.hash) {
            Stop-ClcError Clc.BackupInvalid 'The protected backup and live tree differ. Preserve both and reconcile the evidence before retrying.'
        }
    }

    function Get-MigrationHostBytes {
        param($Plan,$Layout)
        if ($Layout.root -ceq $Plan.flat.root) { return ,$Plan.original }
        $Plan.target.applicationRoot=$Plan.standard.application
        return ,([Text.Encoding]::UTF8.GetBytes(($Plan.target | ConvertTo-Json -Compress)))
    }

    $mutex=$null; $held=$false; $lock=$null
    try {
        Assert-ClcPlatform
        Assert-ClcId $Options.TargetId
        $apply=$Options.Operation -eq 'Apply'
        if ($apply -and -not $Options['MaintenanceConfirmed']) {
            Stop-ClcError Clc.InvalidContract 'Confirm exclusive maintenance, stopped writers and a protected restorable backup with -MaintenanceConfirmed.'
        }
        $mutex=[Threading.Mutex]::new($false,'Global\Clc.Deployment.Initialize')
        try { $held=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held=$true }
        if (-not $held) { Stop-ClcError Clc.DeploymentLocked 'Another commissioning or migration is active.' }

        $flat=Get-ClcHostLayout $Options.ApplicationId -Flat
        $standard=Get-ClcHostLayout $Options.ApplicationId
        Assert-ClcNamespaceDirectory $standard.parent
        if (Test-ClcStorageEntry $standard.parent) { Assert-ClcNamespaceDirectory $standard.root }
        Assert-ClcNamespaceDirectory $flat.root
        $hasFlat=Test-ClcStorageEntry $flat.root
        if ($hasFlat -eq (Test-ClcStorageEntry $standard.root)) {
            Stop-ClcError Clc.ExistingResources 'Expected exactly one managed tree. Preserve conflicting or missing storage for operator review.'
        }
        $source=if ($hasFlat) { $flat } else { $standard }
        $destination=if ($Options['Rollback']) { $flat } else { $standard }
        $backup=$Options.BackupRoot
        Assert-ClcStoragePath $backup -Directory
        $physical=[Clc.Deployment.NativeStorage]::PhysicalPath($backup)
        $machine=[Clc.Deployment.NativeStorage]::PhysicalPath($standard.programData)
        if ((Test-ClcPathAncestry $machine $physical) -or (Test-ClcPathAncestry $physical $machine)) {
            Stop-ClcError Clc.UnsafePath 'Supply a separate protected backup outside machine ProgramData.'
        }
        $sid=Resolve-ClcRuntimeSid $Options.ExpectedRuntimeAccount
        Assert-MigrationPrivateDirectory $backup $sid
        Assert-MigrationPrivateDirectory $source.deployment $sid
        if (Test-ClcStorageEntry $source.inbox) { Assert-MigrationPrivateDirectory $source.inbox $sid }
        Assert-ClcStoragePath $source.application -Directory
        Set-ClcTraversal $standard.parent $sid -Shared -Preview
        Set-ClcTraversal $source.root $sid -Preview

        $copy=Get-ClcTreeInventory $backup -Migration
        $lockName='application/Deployment/deployment.lock'
        if ($copy.files.ContainsKey($lockName) -and $copy.files[$lockName].length) {
            Stop-ClcError Clc.BackupInvalid 'Unexpected backup lock contents.'
        }
        $null=$copy.files.Remove($lockName)
        $marker='layout-'+(Get-ClcTreeHash $copy)+'.pending'
        if (-not $copy.files.Remove('application/Deployment/host.json') -or $copy.files.ContainsKey("application/Deployment/$marker")) {
            Stop-ClcError Clc.BackupInvalid 'Expected the original flat host backup.'
        }
        $savedHost=Join-Path $backup 'Deployment\host.json'
        if ([IO.FileInfo]::new($savedHost).Length -gt $script:ClcLimits.Json) { Stop-ClcError Clc.BackupInvalid }
        $original=[IO.File]::ReadAllBytes($savedHost)
        $target=Read-ClcJson $original host
        if ($target.applicationId -cne $Options.ApplicationId -or $target.targetId -cne $Options.TargetId -or
            $target.applicationRoot -cne $flat.application) {
            Stop-ClcError Clc.TargetMismatch 'Supply the flat backup for this exact application and target.'
        }
        $plan=@{flat=$flat;standard=$standard;sid=$sid;target=$target;original=$original;hash=(Get-ClcTreeHash $copy)}
        $pending=Join-Path $source.deployment $marker
        $interrupted=Test-ClcStorageEntry $pending
        if ($interrupted -eq (Test-ClcStorageEntry $source.hostRecord)) {
            Stop-ClcError Clc.InvalidState 'Expected either a managed host or its parked record for this backup. Preserve all migration evidence.'
        }

        # A preview never creates a lock. For an undeployed host without one, validate first, then
        # create it on Apply and recheck the entire tree before parking the ownership record.
        if ($apply -and (Test-ClcStorageEntry $source.lock)) { $lock=Open-ClcDeploymentLock $source }
        else { Open-ClcDeploymentLock $source -Probe }
        $state=Read-ClcLocalRecord $source.state state
        if ($state.applicationId -cne $Options.ApplicationId -or $state.targetId -cne $Options.TargetId -or $null -ne $state.pending) {
            Stop-ClcError Clc.InvalidState 'Verify state ownership and resolve all pending deployment attempts on the original layout first.'
        }
        $plan.deployed=$null -ne $state.current
        $allowed=@($source.application)
        $recordName='host.json'
        if ($interrupted) {
            $recordName=$marker
            $allowed=@($flat.application,$standard.application)
        }
        Assert-MigrationTree $source $plan $recordName
        # The parked record must be writable in place. Check before changing the directory or IIS.
        try {
            $probe=[IO.File]::Open((Join-Path $source.deployment $recordName),'Open','ReadWrite','ReadWrite, Delete')
            $probe.Dispose()
        } catch {
            Stop-ClcError Clc.InsufficientAccess 'Verify write access, attributes and sharing on the host record before migration.'
        }
        $manager=Open-ClcIis
        try { $null=Assert-MigrationIis $manager $plan $allowed }
        finally { $manager.Dispose() }
        $result=[ordered]@{applicationId=$target.applicationId;targetId=$target.targetId;site=$target.siteName;pool=$target.applicationPoolName
            deployed=$plan.deployed;source=$source.root;destination=$destination.root;interrupted=$interrupted;status='Preview'}
        if (-not $apply) { return [pscustomobject]$result }
        if (-not $interrupted -and $source.root -ceq $destination.root) {
            $result.status='AlreadyComplete'
            return [pscustomobject]$result
        }
        if (-not $lock) {
            $lock=Open-ClcDeploymentLock $source
            Assert-MigrationTree $source $plan $recordName
        }
        if (-not $interrupted) {
            [IO.File]::Move($source.hostRecord,$pending)
            Sync-ClcLocalRecordVolume $pending
        }
        if (-not $Options['Rollback']) {
            Set-ClcTraversal $standard.parent $sid -Shared
            Set-ClcTraversal $source.root $sid
        }
        if ($source.root -cne $destination.root) {
            # NTFS refuses a directory rename with an open descendant. Neither toolkit can open
            # this target without host.json. Keep the commissioning mutex throughout the rename.
            $lock.Dispose(); $lock=$null
            [IO.Directory]::Move($source.root,$destination.root)
            $lock=Open-ClcDeploymentLock $destination
            $pending=Join-Path $destination.deployment $marker
            Sync-ClcLocalRecordVolume $pending
        }
        Assert-MigrationTree $destination $plan $marker
        $manager=Open-ClcIis
        try {
            $directory=Assert-MigrationIis $manager $plan $allowed
            if ($target.applicationRoot -ine $destination.application) {
                $directory.PhysicalPath=$destination.application
                $manager.CommitChanges()
            }
        } finally { $manager.Dispose() }
        $manager=Open-ClcIis
        try { $null=Assert-MigrationIis $manager $plan @($destination.application) }
        finally { $manager.Dispose() }

        # Update only the parked file, preserving its owner and DACL. A torn write remains
        # offline and can be reconstructed from the exact backup identified by its name.
        $bytes=Get-MigrationHostBytes $plan $destination
        $file=[IO.File]::Open($pending,'Open','ReadWrite','None')
        try {
            if (-not [Clc.Deployment.NativeStorage]::HasSingleLink($file.SafeFileHandle)) { Stop-ClcError Clc.UnsafePath }
            $file.Write($bytes)
            $file.SetLength($bytes.Length)
            $file.Flush($true)
        } finally { $file.Dispose() }
        $verified=Read-ClcLocalRecord $pending host
        if ($verified.applicationRoot -cne $destination.application -or
            (Get-ClcBytesHash ([IO.File]::ReadAllBytes($pending))) -cne (Get-ClcBytesHash $bytes)) { Stop-ClcError Clc.InvalidState }
        [IO.File]::Move($pending,$destination.hostRecord)
        Sync-ClcLocalRecordVolume $destination.hostRecord
        $result.status=if ($Options['Rollback']) { 'RolledBack' } else { 'Migrated' }
        return [pscustomobject]$result
    } catch {
        if ($_.FullyQualifiedErrorId -like 'Clc.*') { throw }
        Stop-ClcError Clc.MigrationFailed ('Migration could not be verified (0x{0:X8}). Keep writers stopped, preserve both paths and repeat Preview with the original backup.' -f $_.Exception.GetBaseException().HResult)
    } finally {
        if ($lock) { $lock.Dispose() }
        if ($held) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
    }
} $PSBoundParameters
