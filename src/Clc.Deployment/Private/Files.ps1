function Get-ClcTreeInventory {
    param([string] $Root,[switch] $NamesOnly,[switch] $Migration,[string] $HeldLock)
    Assert-ClcStoragePath $Root -Directory
    $files=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $directories=[Collections.Generic.List[string]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $queue=[Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($Root)
    try {
        while ($queue.Count) {
            foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($queue.Dequeue())) {
                $name='application/'+$path.Substring($Root.Length+1).Replace('\','/')
                Assert-ClcPathComponent ([IO.Path]::GetFileName($path))
                $attributes=[IO.File]::GetAttributes($path)
                if ($attributes -band [IO.FileAttributes]::ReparsePoint -or -not $seen.Add($name)) {
                    Stop-ClcError Clc.UnsafePath "Unexpected link or ambiguous application path '$path'."
                }
                if ($attributes -band [IO.FileAttributes]::Directory) {
                    $directories.Add($name)
                    $queue.Enqueue($path)
                } elseif ($Migration -and $path -ieq $HeldLock) {
                    # The migration owns this empty, single-link file exclusively.
                    continue
                } elseif ($NamesOnly) {
                    $files.Add($name,$null)
                } else {
                    $input=[IO.File]::Open($path,'Open','Read','Read')
                    try {
                        if ($Migration -and -not [Clc.Deployment.NativeStorage]::HasSingleLink($input.SafeFileHandle)) {
                            Stop-ClcError Clc.UnsafePath 'Migration requires independent files. Review hard links before proceeding.'
                        }
                        $sha=[Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($input))
                        $files.Add($name,@{path=$name;length=$input.Length;sha256=$sha})
                    } finally { $input.Dispose() }
                }
            }
        }
    } catch {
        if ($_.FullyQualifiedErrorId -like 'Clc.*') { throw }
        Stop-ClcError Clc.StorageFailed ("Could not inspect '$Root' (0x{0:X8}). Check directory and file read access and open handles." -f $_.Exception.GetBaseException().HResult)
    }
    return @{files=$files;directories=$directories.ToArray()}
}

function Get-ClcTreeHash {
    param($Tree)
    $entries=@($Tree.files.Values)
    $entries+=@(foreach ($name in $Tree.directories) { @{path=$name;length=-1L;sha256=''} })
    return Get-ClcInventoryHash $entries
}

function Assert-ClcPayloadTree {
    param([string] $Root,$Manifest)
    $tree=Get-ClcTreeInventory $Root
    $directories=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in $Manifest.files) {
        foreach ($prefix in (Get-ClcNamePrefixes $file.path | Select-Object -Skip 1)) { $null=$directories.Add($prefix) }
    }
    if ($tree.files.Count -ne $Manifest.files.Count -or -not $directories.SetEquals([string[]]$tree.directories) -or
        (Get-ClcInventoryHash @($tree.files.Values)) -cne $Manifest.inventorySha256) {
        Stop-ClcError Clc.ContentDrift "Application files in '$Root' differ from the verified release package."
    }
    return $tree
}

function Expand-ClcApplication {
    param([IO.Stream] $Archive,$Manifest,[string] $Root)
    Assert-ClcStoragePath ([IO.Path]::GetDirectoryName($Root)) -Directory
    if (Test-ClcStorageEntry $Root) { Stop-ClcError Clc.UnsafePath "Staging path '$Root' already exists." }
    $zip=[IO.Compression.ZipArchive]::new($Archive,[IO.Compression.ZipArchiveMode]::Read,$true)
    $destination=$Root
    try {
        $null=[IO.Directory]::CreateDirectory($Root)
        foreach ($file in $Manifest.files) {
            $destination=Join-Path $Root $file.path.Substring(12)
            $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($zip.GetEntry($file.path),$destination)
        }
    } catch {
        Stop-ClcError Clc.StagingFailed ("Could not stage '$destination' (0x{0:X8}). Check disk space and write access." -f $_.Exception.GetBaseException().HResult)
    } finally { $zip.Dispose() }
}

function New-ClcBackup {
    param([string] $Application,[string] $Backup)
    $tree=Get-ClcTreeInventory $Application
    Assert-ClcStoragePath ([IO.Path]::GetDirectoryName($Backup)) -Directory
    if (Test-ClcStorageEntry $Backup) { Stop-ClcError Clc.BackupInvalid "Backup path '$Backup' already exists." }
    $destination=$Backup
    try {
        $null=[IO.Directory]::CreateDirectory($Backup)
        foreach ($name in $tree.directories) {
            $destination=Join-Path $Backup $name.Substring(12)
            $null=[IO.Directory]::CreateDirectory($destination)
        }
        foreach ($name in $tree.files.Keys) {
            $destination=Join-Path $Backup $name.Substring(12)
            [IO.File]::Copy((Join-Path $Application $name.Substring(12)),$destination)
        }
    } catch {
        Stop-ClcError Clc.BackupFailed ("Could not back up application files to '$destination' (0x{0:X8}). Check disk space, write access and file sharing." -f $_.Exception.GetBaseException().HResult)
    }
    $sha=Get-ClcTreeHash $tree
    $null=Get-ClcVerifiedBackup $Backup $sha
    return $sha
}

function Get-ClcVerifiedBackup {
    param([string] $Backup,[string] $ExpectedHash)
    $tree=Get-ClcTreeInventory $Backup
    if ((Get-ClcTreeHash $tree) -cne $ExpectedHash) {
        Stop-ClcError Clc.BackupInvalid "Backup '$Backup' differs from the recorded inventory. Inspect the backup before restoring or repairing forward."
    }
    return $tree
}

function Set-ClcApplicationFiles {
    param([string] $Application,[string] $Source,$SourceTree)
    # Enumerate before deleting anything and use nonrecursive directory deletes.
    $live=Get-ClcTreeInventory $Application -NamesOnly
    $retained=[Collections.Generic.HashSet[string]]::new([string[]]$SourceTree.directories,[StringComparer]::Ordinal)
    $path=$Application
    try {
        foreach ($name in $live.files.Keys) {
            if (-not $SourceTree.files.ContainsKey($name)) {
                $path=Join-Path $Application $name.Substring(12)
                [IO.File]::Delete($path)
            }
        }
        foreach ($name in ($live.directories | Sort-Object Length -Descending)) {
            if (-not $retained.Contains($name)) {
                $path=Join-Path $Application $name.Substring(12)
                [IO.Directory]::Delete($path)
            }
        }
        foreach ($name in $SourceTree.directories) {
            $path=Join-Path $Application $name.Substring(12)
            $null=[IO.Directory]::CreateDirectory($path)
        }
        foreach ($name in $SourceTree.files.Keys) {
            $relative=$name.Substring(12)
            $path=Join-Path $Application $relative
            $retainedFile=$live.files.ContainsKey($name)
            if ($retainedFile) {
                $expected=$SourceTree.files[$name]
                $existing=[IO.File]::Open($path,'Open','Read','Read')
                try {
                    if ($existing.Length -eq $expected.length -and
                        [Clc.Deployment.NativeStorage]::HasSingleLink($existing.SafeFileHandle) -and
                        [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($existing)) -ceq $expected.sha256) { continue }
                } finally { $existing.Dispose() }
            }
            $temporary=Join-Path ([IO.Path]::GetDirectoryName($path)) ('.clc-'+[guid]::NewGuid().ToString('N')+'.tmp')
            try {
                # Create in the destination directory for its ACL. Replace preserves an existing DACL
                # and changes the directory entry without writing through any hard link to the old file.
                $input=[IO.File]::Open((Join-Path $Source $relative),'Open','Read','Read')
                try {
                    $output=[IO.File]::Open($temporary,'CreateNew','Write','None')
                    try { $input.CopyTo($output); $output.Flush($true) }
                    finally { $output.Dispose() }
                } finally { $input.Dispose() }
                if ($retainedFile) { [IO.File]::Replace($temporary,$path,[NullString]::Value) }
                else { [IO.File]::Move($temporary,$path) }
            } finally {
                try { [IO.File]::Delete($temporary) } catch { }
            }
        }
    } catch {
        Stop-ClcError Clc.ReplacementFailed ("Could not replace application entry '$path' (0x{0:X8}). Check permissions, file attributes, open handles and disk space." -f $_.Exception.GetBaseException().HResult)
    }
}
