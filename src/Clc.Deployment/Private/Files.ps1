function Get-ClcManagedPath {
    param([string] $Root,[string] $RelativePath)
    Assert-ClcArchiveName $RelativePath -PayloadOnly
    $path=Join-Path $Root ($RelativePath.Substring(12).Replace('/','\'))
    Assert-ClcPathSpelling $path
    return $path
}
function Assert-ClcDeploymentPaths {
    param($Layout,$Paths,[object[]] $Previous,[object[]] $Candidate)
    foreach ($file in $Candidate) {
        $null=Get-ClcManagedPath $Paths.stage $file.path
    }
    # Every attempt GUID has the same length, including the candidate's future backup.
    foreach ($file in @($Previous)+@($Candidate)) {
        $null=Get-ClcManagedPath $Layout.application $file.path
        $null=Get-ClcManagedPath $Paths.backup $file.path
    }
    foreach ($path in $Paths.Values) { Assert-ClcPathSpelling $path }
    foreach ($name in @('restore.tmp','deployment-readiness-commissioned.json','recovery-readiness-commissioned.json')) {
        Assert-ClcPathSpelling (Join-Path $Paths.root $name)
    }
}

function Get-ClcPayloadFootprint {
    param([object[]] $Files,[long] $AllocationUnit)
    $directories=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $bytes=0D
    $largest=0D
    foreach ($file in $Files) {
        $clusters=[Math]::Ceiling([decimal]$file.length / $AllocationUnit)
        $size=$clusters*$AllocationUnit+4096L
        $bytes+=$size
        $largest=[Math]::Max($largest,$size)
        foreach ($prefix in Get-ClcNamePrefixes $file.path) { $null=$directories.Add($prefix) }
    }
    return @{bytes=$bytes+[decimal][Math]::Max(4096L,$AllocationUnit)*$directories.Count;largest=$largest}
}

function Get-ClcVolumeCapacity {
    param([string] $Path)
    # Validated host paths are on native drive letters and exclude mount-point reparses.
    $drive=[IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path))
    return @{id=[Clc.Foundation.NativePaths]::DriveTarget($Path.Substring(0,2));available=$drive.AvailableFreeSpace;
        root=$drive.Name;allocationUnit=[Clc.Foundation.NativePaths]::AllocationUnitSize($drive.Name)}
}

function Assert-ClcFreeSpace {
    param($Volume,[decimal] $Bytes)
    $required=$Bytes+16MB
    if ([decimal]$Volume.available -lt $required) {
        Stop-ClcError Clc.InsufficientStorage "Volume $($Volume.root) requires $required available bytes and reports $($Volume.available)."
    }
}

function Assert-ClcReplacementCapacity {
    param($Layout,[object[]] $Previous,[object[]] $Candidate=@(),[switch] $Recovery)
    $work=Get-ClcVolumeCapacity $Layout.deployment
    if ($Recovery -and $Previous.Count -eq 0) {
        # Empty or intact application: only recovery records need new storage.
        Assert-ClcFreeSpace $work 0
        return
    }
    $live=Get-ClcVolumeCapacity $Layout.application
    # A failed replacement temp may survive alongside the later recovery temp.
    $previousSize=Get-ClcPayloadFootprint $Previous $work.allocationUnit
    $candidateSize=Get-ClcPayloadFootprint $Candidate $work.allocationUnit
    $workBytes=$candidateSize.largest+$previousSize.largest
    if (-not $Recovery) { $workBytes+=$previousSize.bytes }
    if ($work.allocationUnit -ne $live.allocationUnit) {
        $previousSize=Get-ClcPayloadFootprint $Previous $live.allocationUnit
        $candidateSize=Get-ClcPayloadFootprint $Candidate $live.allocationUnit
    }
    $liveBytes=$candidateSize.bytes+$previousSize.bytes
    if ($work.id -ceq $live.id) {
        $live.available=[Math]::Min($work.available,$live.available)
        Assert-ClcFreeSpace $live ($workBytes+$liveBytes)
    } else {
        Assert-ClcFreeSpace $work $workBytes
        Assert-ClcFreeSpace $live $liveBytes
    }
}

function Get-ClcTreeInventory {
    param([string] $Root,[object[]] $ExpectedFiles,[switch] $Partial,[object[]] $OtherFiles=@(),
        [Diagnostics.Stopwatch] $DeadlineClock=$null,[int] $DeadlineSeconds=300,$HostContext=$null)
    if ($null -eq $ExpectedFiles) { $ExpectedFiles=@() }
    if ($null -eq $DeadlineClock) { $DeadlineClock=[Diagnostics.Stopwatch]::StartNew() }
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $rootFacts=Get-ClcPathObservation $Root $handles -Directory

        $checkWorker=$null -ne $HostContext -and $HostContext.runtimeSid
        $aclCache=[Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
        if ($checkWorker) {
            Assert-ClcRuntimeAccess $Root $HostContext.runtimeSid Read $HostContext.workerGroups $aclCache
        }
        $allowed=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $directories=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($file in @($ExpectedFiles)+@($OtherFiles)) {
            if ($null -eq $file) { continue }
            if (-not $allowed.ContainsKey($file.path)) { $allowed.Add($file.path,[Collections.Generic.List[object]]::new()) }
            $allowed[$file.path].Add($file)
            foreach ($prefix in Get-ClcNamePrefixes $file.path) { $null=$directories.Add($prefix) }
        }
        $entryLimit=$script:ClcLimits.Entries
        $byteLimit=$script:ClcLimits.Expanded
        if ($Partial) {
            $null=$directories.Remove('application') # The walk excludes its root.
            $entryLimit=[long]$allowed.Count+$directories.Count
            # Both manifests are verified and individually bounded to 1 GiB.
            $byteLimit=0L
            foreach ($versions in $allowed.Values) {
                $largest=0L
                foreach ($version in $versions) { $largest=[Math]::Max($largest,$version.length) }
                $byteLimit+=$largest
            }
        }
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $pathFacts=[Collections.Generic.Dictionary[string,Clc.Foundation.PathFacts]]::new([StringComparer]::Ordinal)
        $pathFacts.Add('application',$rootFacts)
        $actualDirectories=[Collections.Generic.List[string]]::new()
        $queue=[Collections.Generic.Queue[object]]::new(); $queue.Enqueue(@{path=$Root;facts=$rootFacts})
        $files=[Collections.Generic.List[object]]::new(); $total=0L; $count=0
        while ($queue.Count) {
            $parent=$queue.Dequeue()
            foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($parent.path)) {
                Assert-ClcDeadline $DeadlineClock $DeadlineSeconds
                $count++; if ($count -gt $entryLimit) { Stop-ClcError Clc.ContentDrift }
                $relative='application/'+$entry.Substring($Root.Length+1).Replace('\','/')
                Assert-ClcArchiveName $relative -PayloadOnly
                if (-not $seen.Add($relative)) { Stop-ClcError Clc.ContentDrift }
                $directory=([IO.File]::GetAttributes($entry) -band [IO.FileAttributes]::Directory) -ne 0
                $facts=Get-ClcChildPathObservation $entry $parent.facts $handles -Directory:$directory
                $pathFacts.Add($relative,$facts)
                if ($checkWorker) {
                    Assert-ClcRuntimeAccess $entry $HostContext.runtimeSid Read $HostContext.workerGroups $aclCache
                }
                if ($directory) {
                    if (-not $directories.Contains($relative)) { Stop-ClcError Clc.ContentDrift }
                    $actualDirectories.Add($relative)
                    $queue.Enqueue(@{path=$entry;facts=$facts}); continue
                }
                if (-not $allowed.ContainsKey($relative)) { Stop-ClcError Clc.ContentDrift }
                $stream=Open-ClcReadFile $entry $facts $handles
                $digest=Read-ClcStream $stream $script:ClcLimits.File $DeadlineClock -Seconds $DeadlineSeconds
                if (@($allowed[$relative] | Where-Object { $_.length -eq $digest.length -and $_.sha256 -ceq $digest.sha256 }).Count -eq 0) { Stop-ClcError Clc.ContentDrift }
                $total+=$digest.length; if ($total -gt $byteLimit) { Stop-ClcError Clc.ContentDrift }
                $files.Add(@{path=$relative;length=$digest.length;sha256=$digest.sha256})
            }
        }
        $digest=Get-ClcInventoryHash $files.ToArray()
        if (-not $Partial -and ($files.Count -ne $ExpectedFiles.Count -or $digest -cne (Get-ClcInventoryHash $ExpectedFiles))) { Stop-ClcError Clc.ContentDrift }
        Assert-ClcDeadline $DeadlineClock $DeadlineSeconds
        return @{files=$files.ToArray();inventorySha256=$digest;directories=$actualDirectories.ToArray();pathFacts=$pathFacts}
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}

function Get-ClcApplicationDirectories {
    param([object[]] $Files)
    $directories=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in $Files) {
        foreach ($directory in Get-ClcNamePrefixes $file.path) { $null=$directories.Add($directory) }
    }
    return ,$directories
}

function Assert-ClcApplicationEntryWritable {
    param([string] $Path,[uint32] $Attributes)
    if ($Attributes -band [IO.FileAttributes]::ReadOnly) {
        Stop-ClcError Clc.InsufficientAccess "Clear the Read-only attribute on '$Path' before replacing or removing this entry."
    }
}

function Assert-ClcApplicationPublication {
    param($Context,$Live,[object[]] $Files,[switch] $CheckRollback,[switch] $Restoring,[string[]] $RetiringDirectories=@(),
        [switch] $CheckSharing,[switch] $KeepUnspecifiedDirectories)
    # Candidate removals are checked while projecting publication of the candidate.
    $projectedLive=$PSBoundParameters.ContainsKey('RetiringDirectories')
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $root=$Context.layout.application
    $existingDirectories=[Collections.Generic.HashSet[string]]::new([string[]]@($Live.directories),[StringComparer]::Ordinal)
    $retiring=[Collections.Generic.HashSet[string]]::new($RetiringDirectories,[StringComparer]::Ordinal)
    $existingFiles=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in $Live.files) { $null=$existingFiles.Add($file.path) }
    $directoryDescriptors=[Collections.Generic.Dictionary[string,Collections.Generic.List[byte[]]]]::new([StringComparer]::Ordinal)
    $inheritedFiles=[Collections.Generic.Dictionary[string,Collections.Generic.List[byte[]]]]::new([StringComparer]::Ordinal)
    $accessCache=[Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
    $sid=$Context.runtimeSid
    $groups=$Context.workerGroups
    $path=$root
    try {
        $rootDescriptors=[Collections.Generic.List[byte[]]]::new()
        $rootDescriptors.Add((Get-ClcSecurityDescriptor $root))
        $directoryDescriptors.Add('application',$rootDescriptors)
        foreach ($file in $Files) {
            Assert-ClcDeadline $clock
            $parent='application'
            foreach ($directory in Get-ClcNamePrefixes $file.path) {
                if (-not $directoryDescriptors.ContainsKey($directory)) {
                    $path=Get-ClcManagedPath $root $directory
                    $descriptors=[Collections.Generic.List[byte[]]]::new()
                    $exists=$existingDirectories.Contains($directory)
                    if ($exists -or $retiring.Contains($directory)) {
                        Assert-ClcStoragePath $path -Directory
                        $descriptor=Get-ClcSecurityDescriptor $path
                        Assert-ClcRuntimeAccess $path $sid Read $groups $accessCache -Descriptor $descriptor
                        $descriptors.Add($descriptor)
                    }
                    if (-not $exists) {
                        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                        if ($descriptors.Count) { $null=$seen.Add((Get-ClcBytesHash $descriptors[0])) }
                        foreach ($parentDescriptor in $directoryDescriptors[$parent]) {
                            Assert-ClcCallerAccess ([IO.Path]::GetDirectoryName($path)) 4 "create '$path'" $parentDescriptor $accessCache
                            $descriptor=[Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$true)
                            if ($seen.Add((Get-ClcBytesHash $descriptor))) {
                                Assert-ClcRuntimeAccess $path $sid Read $groups $accessCache -Descriptor $descriptor -ParentDescriptor $parentDescriptor
                                # NTFS supplies Read Attributes through the listable parent.
                                Assert-ClcCallerAccess $path 0x120001 'enumerate and inspect the application directory' $descriptor $accessCache
                                if ($CheckRollback) { Assert-ClcCallerCanDelete $path $descriptor $parentDescriptor $accessCache }
                                $descriptors.Add($descriptor)
                            }
                        }
                    }
                    $directoryDescriptors.Add($directory,$descriptors)
                }
                $parent=$directory
            }
            $path=Get-ClcManagedPath $root $file.path
            if (-not $inheritedFiles.ContainsKey($parent)) {
                $creators=[Collections.Generic.List[byte[]]]::new()
                $parentPath=[IO.Path]::GetDirectoryName($path)
                foreach ($parentDescriptor in $directoryDescriptors[$parent]) {
                    Assert-ClcCallerAccess $parentPath 2 'publish application files (Add File)' $parentDescriptor $accessCache
                    $creators.Add([Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$false))
                }
                # FileRenameInfo opens the destination directory for Add File.
                if ($CheckSharing -and -not $projectedLive -and $Live.pathFacts.ContainsKey($parent)) {
                    Assert-ClcExistingEntrySharing $parentPath $Live.pathFacts[$parent] PublishFiles
                }
                $inheritedFiles.Add($parent,$creators)
            }
            $existing=if ($existingFiles.Remove($file.path)) { Get-ClcSecurityDescriptor $path }
            $parentDescriptor=$directoryDescriptors[$parent][0]
            if ($null -ne $existing -and -not $projectedLive) {
                Assert-ClcApplicationEntryWritable $path ([IO.File]::GetAttributes($path))
                Assert-ClcCallerCanDelete $path $existing $parentDescriptor $accessCache
                if ($CheckSharing) { Assert-ClcExistingEntrySharing $path $Live.pathFacts[$file.path] Replace }
            }
            $creators=$inheritedFiles[$parent]
            for ($i=0;$i -lt $creators.Count;$i++) {
                Assert-ClcDeadline $clock
                $parentDescriptor=$directoryDescriptors[$parent][$i]
                $descriptor=Get-ClcFilePublicationDescriptor $creators[$i] $existing
                Assert-ClcRuntimeAccess $path $sid Read $groups $accessCache -Descriptor $descriptor -ParentDescriptor $parentDescriptor
                Assert-ClcCallerAccess $path 0x120009 'read and hash the application file' $descriptor $accessCache
                if ($CheckRollback) { Assert-ClcCallerCanDelete $path $descriptor $parentDescriptor $accessCache }
            }
        }
        if (-not $projectedLive) {
            $removedDirectories=@(if (-not $KeepUnspecifiedDirectories) {
                $Live.directories | Where-Object { -not $directoryDescriptors.ContainsKey($_) }
            })
            foreach ($relative in @($existingFiles)+$removedDirectories) {
                Assert-ClcDeadline $clock
                $path=Get-ClcManagedPath $root $relative
                Assert-ClcApplicationEntryWritable $path ([IO.File]::GetAttributes($path))
                $parentDescriptor=Get-ClcSecurityDescriptor ([IO.Path]::GetDirectoryName($path))
                Assert-ClcCallerCanDelete $path (Get-ClcSecurityDescriptor $path) $parentDescriptor $accessCache
                if ($CheckSharing) { Assert-ClcExistingEntrySharing $path $Live.pathFacts[$relative] Remove }
            }
        }
    } catch {
        $finding=Get-ClcSafeFinding $_
        if ($finding.code -ceq 'Clc.OperationFailed') {
            $finding=@{code='Clc.HostPreflightFailed';message="Could not verify publication access at '$path'. Check Windows permissions and inheritance."}
        }
        if ($Restoring -and $Files.Count -and $finding.code -cin @('Clc.InsufficientRuntimeAccess','Clc.InsufficientAccess')) {
            $finding.message="The previous release must be restorable. $($finding.message)"
        }
        Stop-ClcError $finding.code $finding.message
    }
    Assert-ClcDeadline $clock
}

function Assert-ClcInheritedPayloadAccess {
    param([string] $Root,[byte[]] $AttemptDescriptor,[object[]] $Files,[switch] $Backup)
    $directoryKind,$fileKind=if ($Backup) { 'backup','backup' } else { 'staging','staged' }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $accessCache=[Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
    $directories=[Collections.Generic.Dictionary[string,byte[]]]::new([StringComparer]::Ordinal)
    $fileParents=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    Assert-ClcCallerAccess ([IO.Path]::GetDirectoryName($Root)) 4 "create the $directoryKind directory '$Root'" $AttemptDescriptor $accessCache
    $rootDescriptor=[Clc.Host.Native]::InheritedDescriptor($AttemptDescriptor,$null,$true)
    $directories.Add($Root,$rootDescriptor)
    $inspect="enumerate and inspect the $directoryKind directory"
    Assert-ClcCallerAccess $Root 0x120081 $inspect $rootDescriptor $accessCache -AllowParentReadAttributes -ParentDescriptor $AttemptDescriptor
    foreach ($file in $Files) {
        Assert-ClcDeadline $clock
        $parent=$Root
        foreach ($prefix in Get-ClcNamePrefixes $file.path) {
            if ($prefix -ceq 'application') { continue }
            $directory=Get-ClcManagedPath $Root $prefix
            if (-not $directories.ContainsKey($directory)) {
                $parentDescriptor=$directories[$parent]
                Assert-ClcCallerAccess $parent 4 "create the $directoryKind directory '$directory'" $parentDescriptor $accessCache
                $child=[Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$true)
                Assert-ClcCallerAccess $directory 0x120081 $inspect $child $accessCache -AllowParentReadAttributes -ParentDescriptor $parentDescriptor
                $directories.Add($directory,$child)
            }
            $parent=$directory
        }
        if ($fileParents.Add($parent)) {
            $parentDescriptor=$directories[$parent]
            Assert-ClcCallerAccess $parent 2 "create $fileKind files" $parentDescriptor $accessCache
            $child=[Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$false)
            $path=Get-ClcManagedPath $Root $file.path
            Assert-ClcCallerAccess $path 0x120089 "reopen and verify $fileKind files" $child $accessCache -AllowParentReadAttributes -ParentDescriptor $parentDescriptor
        }
    }
}

function Assert-ClcPublicationTemporary {
    # Without a candidate, the required root web.config supplies the staging layout.
    param([string] $Path,$ProspectiveAttempt,[object[]] $CandidateFiles=@(@{path='application/web.config'}),
        [object[]] $PreviousFiles=@())
    $parent=[IO.Path]::GetDirectoryName($Path)
    $existing=if ($ProspectiveAttempt) { [IO.Path]::GetDirectoryName($parent) } else { $parent }
    Assert-ClcStoragePath $existing -Directory
    if (-not $ProspectiveAttempt -and (Test-ClcStorageEntry $Path)) {
        Stop-ClcError Clc.ContentDrift "The application publication temporary file '$Path' already exists. Preserve it and inspect the attempt."
    }
    try {
        $parentDescriptor=Get-ClcSecurityDescriptor $existing
        if ($ProspectiveAttempt) { $parentDescriptor=[Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$true) }
        $descriptor=[Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$false)
    } catch {
        Stop-ClcError Clc.HostPreflightFailed "Could not verify inherited publication access at '$Path'. Check Windows permissions on '$existing'."
    }
    Assert-ClcCallerAccess $parent 2 "create '$Path'" $parentDescriptor
    Assert-ClcCallerAccess $Path 0x40000 'change permissions for file publication' $descriptor
    Assert-ClcCallerCanDelete $Path $descriptor $parentDescriptor
    if ($ProspectiveAttempt) {
        Assert-ClcCallerAccess $parent 0x20080 'inspect the attempt directory' $parentDescriptor -AllowParentReadAttributes
        # The initial journal and retained manifest reopen files with the same inherited descriptor.
        Assert-ClcRecordReadbackAccess (Join-Path $parent 'attempt.json') $descriptor $parentDescriptor
        Assert-ClcInheritedPayloadAccess $ProspectiveAttempt.stage $parentDescriptor $CandidateFiles
        Assert-ClcInheritedPayloadAccess $ProspectiveAttempt.backup $parentDescriptor $PreviousFiles -Backup
    }
}

function New-ClcDeploymentDirectory {
    param([string] $Path)
    if (Test-ClcStorageEntry $Path) { Stop-ClcError Clc.ContentDrift "Deployment directory '$Path' already exists." }
    try { $null=[IO.Directory]::CreateDirectory($Path) }
    catch [UnauthorizedAccessException] {
        Stop-ClcError Clc.InsufficientAccess "Grant deployment account '$(Get-ClcCallerSid)' permission to create '$Path'."
    }
    Assert-ClcStoragePath $Path -Directory
}

function New-ClcPayloadParent {
    param([string] $Root,[string] $FilePath)
    $parent=[IO.Path]::GetDirectoryName($FilePath)
    if ($parent -ieq $Root) { return }
    $current=$Root
    foreach ($part in $parent.Substring($Root.Length+1).Split('\')) {
        Assert-ClcStoragePath $current -Directory
        $current=Join-Path $current $part
        if (-not (Test-ClcStorageEntry $current)) {
            $null=[IO.Directory]::CreateDirectory($current)
        }
        Assert-ClcStoragePath $current -Directory
    }
}

function Write-ClcPayload {
    param([IO.Stream] $Source,[string] $Destination,$File,[Diagnostics.Stopwatch] $Clock)
    $output=[IO.File]::Open($Destination,'CreateNew','Write','None')
    try {
        $digest=Read-ClcStream $Source $File.length $Clock -Destination $output
        if ($digest.length -ne $File.length -or $digest.sha256 -cne $File.sha256) {
            Stop-ClcError Clc.ContentDrift 'Application content changed during copy. Preserve the attempt and inspect the retained files.'
        }
        $output.Flush($true)
    } finally { $output.Dispose() }
}

function Expand-ClcApplication {
    param([IO.Stream] $Archive,$Manifest,[string] $Stage)
    New-ClcDeploymentDirectory $Stage
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $Archive.Position=0
    $zip=[IO.Compression.ZipArchive]::new($Archive,'Read',$true)
    try {
        foreach ($file in $Manifest.files) {
            Assert-ClcDeadline $clock
            $destination=Get-ClcManagedPath $Stage $file.path
            New-ClcPayloadParent $Stage $destination
            $source=$zip.GetEntry($file.path).Open()
            try { Write-ClcPayload $source $destination $file $clock }
            finally { $source.Dispose() }
        }
    } finally { $zip.Dispose() }
    $null=Get-ClcTreeInventory $Stage $Manifest.files -DeadlineClock $clock
}

function Copy-ClcVerifiedPayload {
    param([string] $Source,[string] $Destination,$File,[Diagnostics.Stopwatch] $Clock)
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $facts=Get-ClcPathObservation $Source $handles
        $stream=Open-ClcReadFile $Source $facts $handles
        Write-ClcPayload $stream $Destination $File $Clock
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}

function Initialize-ClcBackup {
    param([string] $Backup,[object[]] $Files)
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $parents=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $cache=[Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
    $path=$Backup
    try {
        New-ClcDeploymentDirectory $Backup
        foreach ($file in $Files) {
            Assert-ClcDeadline $clock
            $path=Get-ClcManagedPath $Backup $file.path
            $parent=[IO.Path]::GetDirectoryName($path)
            if (-not $parents.Add($parent)) { continue }
            New-ClcPayloadParent $Backup $path
            $descriptor=Get-ClcSecurityDescriptor $parent
            # NTFS grants write access on the create handle. Verification reopens the file.
            Assert-ClcCallerAccess $parent 2 'create and write backup files' $descriptor $cache
            $inherited=[Clc.Host.Native]::InheritedDescriptor($descriptor,$null,$false)
            Assert-ClcCallerAccess $path 0x120009 'read and verify the backup file' $inherited $cache
        }
        # Listing each prepared directory also supplies Read Attributes for its files.
        $path=$Backup
        $prepared=Get-ClcTreeInventory $Backup $Files -Partial -DeadlineClock $clock
        if ($prepared.files.Count) { Stop-ClcError Clc.ContentDrift "Prepared backup '$Backup' already contains files." }
    } catch [UnauthorizedAccessException] {
        Stop-ClcError Clc.InsufficientAccess "Verify that deployment account '$(Get-ClcCallerSid)' can create and enumerate the backup directories for '$path'."
    } catch {
        if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') {
            Stop-ClcError Clc.UnsafePath "Backup preparation at '$path'. $($_.Exception.Message)"
        }
        throw
    }
}

function New-ClcBackup {
    param($Context,[string] $Backup,[object[]] $Files)
    Assert-ClcReplacementSafe $Context
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $root=$Context.layout.application
    $null=Get-ClcTreeInventory $root $Files -DeadlineClock $clock -HostContext $Context
    foreach ($file in $Files) {
        Assert-ClcDeadline $clock
        $destination=Get-ClcManagedPath $Backup $file.path
        Assert-ClcStoragePath ([IO.Path]::GetDirectoryName($destination)) -Directory
        Copy-ClcVerifiedPayload (Get-ClcManagedPath $root $file.path) $destination $file $clock
    }
    $null=Get-ClcTreeInventory $Backup $Files -DeadlineClock $clock
}

function Assert-ClcCompatibleLayout {
    param([object[]] $OldFiles,[object[]] $NewFiles)
    $paths=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    $files=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in @($OldFiles)+@($NewFiles)) {
        $null=$files.Add($file.path)
        foreach ($part in @($file.path)+@(Get-ClcNamePrefixes $file.path)) {
            if ($paths.ContainsKey($part) -and $paths[$part] -cne $part) {
                Stop-ClcError Clc.ContentDrift 'A release changes only the case of an existing application path.'
            }
            $paths[$part]=$part
        }
    }
    foreach ($name in $files) {
        foreach ($prefix in Get-ClcNamePrefixes $name) {
            if ($files.Contains($prefix)) { Stop-ClcError Clc.ContentDrift 'A release changes an existing application file into a directory or vice versa.' }
        }
    }
}

function Get-ClcFilePublicationDescriptor {
    param([byte[]] $Created,[byte[]] $Existing)
    if ($null -eq $Existing) { return ,$Created }
    $descriptor=[Security.AccessControl.RawSecurityDescriptor]::new($Existing,0)
    $creator=[Security.AccessControl.RawSecurityDescriptor]::new($Created,0)
    $descriptor.Owner=$creator.Owner
    $descriptor.Group=$creator.Group
    $bytes=[byte[]]::new($descriptor.BinaryLength)
    $descriptor.GetBinaryForm($bytes,0)
    return ,$bytes
}

function Publish-ClcApplicationFile {
    param($Context,[string] $Temporary,[string] $Destination,[bool] $Replace,$Cache)
    # Same-volume publication retains the temporary file's ACL. Use the existing file's DACL
    # or the destination parent's inheritance, since the temporary file was created under Deployment.
    try {
        $parent=[IO.Path]::GetDirectoryName(($Replace ? $Temporary : $Destination))
        $created=[Clc.Host.Native]::InheritedDescriptor((Get-ClcSecurityDescriptor $parent),$null,$false)
        if ($Replace) {
            $descriptor=Get-ClcFilePublicationDescriptor $created (Get-ClcSecurityDescriptor $Destination)
        } else { $descriptor=$created }
    } catch {
        Stop-ClcError Clc.InsufficientRuntimeAccess "Could not determine the ACL for IIS worker '$($Context.runtimeSid)' to read and execute '$Destination'. Check the destination ACL and inheritance."
    }
    Assert-ClcRuntimeAccess $Destination $Context.runtimeSid Read $Context.workerGroups $Cache -Descriptor $descriptor
    try { [Clc.Foundation.NativePaths]::PublishFile($Temporary,$Destination,$descriptor,$Replace) }
    catch {
        $cause=$_.Exception.GetBaseException()
        if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 5) {
            Stop-ClcError Clc.InsufficientAccess "Verify that deployment account '$(Get-ClcCallerSid)' can set access on '$Temporary' and rename it to '$Destination'."
        }
        Stop-ClcError Clc.OperationFailed "Could not publish '$Destination'. Check the temporary file and destination for conflicting access or storage errors."
    }
}

function Set-ClcApplicationFiles {
    param($Context,[string] $Source,[object[]] $Selected,[object[]] $Previous,[string] $Temporary,
        [object[]] $Candidate=@(),[switch] $Partial)
    $root=$Context.layout.application
    $clock=[Diagnostics.Stopwatch]::StartNew()
    Assert-ClcReplacementSafe $Context
    $null=Get-ClcTreeInventory $Source $Selected -DeadlineClock $clock
    $workerContext=if (-not $Partial) { $Context }
    $live=Get-ClcTreeInventory $root $Previous -OtherFiles $Candidate -Partial:$Partial -DeadlineClock $clock -HostContext $workerContext
    Assert-ClcApplicationPublication $Context $live $Selected -Restoring:$Partial -CheckSharing
    $old=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($file in $live.files) { $old.Add($file.path,$file) }
    $needed=Get-ClcApplicationDirectories $Selected
    $accessCache=[Collections.Generic.Dictionary[string,long]]::new([StringComparer]::Ordinal)
    foreach ($file in @($Selected | Sort-Object @{Expression={if ($_.path -ceq 'application/web.config') {0} else {1}}},path)) {
        Assert-ClcDeadline $clock
        $destination=Get-ClcManagedPath $root $file.path
        New-ClcPayloadParent $root $destination
        Copy-ClcVerifiedPayload (Get-ClcManagedPath $Source $file.path) $Temporary $file $clock
        Assert-ClcQuiescent $Context
        $replace=$old.ContainsKey($file.path)
        if ($replace) {
            Assert-ClcPayloadUnchanged $destination $old[$file.path] $clock
            $null=$old.Remove($file.path)
        }
        Publish-ClcApplicationFile $Context $Temporary $destination $replace $accessCache
    }
    foreach ($file in @($old.Values | Sort-Object @{Expression={if ($_.path -ceq 'application/web.config') {1} else {0}}},path)) {
        Assert-ClcDeadline $clock
        $destination=Get-ClcManagedPath $root $file.path
        Assert-ClcQuiescent $Context
        Assert-ClcPayloadUnchanged $destination $file $clock
        [IO.File]::Delete($destination)
    }
    foreach ($directory in @($live.directories | Sort-Object Length -Descending)) {
        if ($needed.Contains($directory)) { continue }
        Assert-ClcDeadline $clock
        Assert-ClcQuiescent $Context
        $destination=Get-ClcManagedPath $root $directory
        $facts=Assert-ClcStoragePath $destination -Directory -PassThru
        Assert-ClcApplicationEntryWritable $destination $facts.Attributes
        [IO.Directory]::Delete($destination,$false)
    }
    $null=Get-ClcTreeInventory $root $Selected -DeadlineClock $clock -HostContext $Context
    Assert-ClcReplacementSafe $Context
}
function Assert-ClcPayloadUnchanged {
    param([string] $Path,$File,[Diagnostics.Stopwatch] $Clock)
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $observed=Read-ClcHeldFile $Path $handles $File.length -NoCapture -Clock $Clock
        if ($observed.sha256 -cne $File.sha256 -or $observed.stream.Length -ne $File.length) { Stop-ClcError Clc.ContentDrift }
        Assert-ClcApplicationEntryWritable $Path $observed.facts.Attributes
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}
