function Assert-ClcSiteName {
    param($Value)
    Assert-ClcText $Value 64 '^[A-Za-z0-9][A-Za-z0-9 ._-]*[A-Za-z0-9_-]$|^[A-Za-z0-9]$'
}

function Assert-ClcReleaseReference {
    param($Value)
    Assert-ClcObject $Value @('tag','repository','sourceCommit','archiveSha256')
    if ((Get-ClcDeploymentTag $Value.tag).channel -ceq 'ArtifactOnly') { Stop-ClcError Clc.InvalidState }
    Assert-ClcRepository $Value.repository
    Assert-ClcCommit $Value.sourceCommit
    Assert-ClcHash $Value.archiveSha256
}

function Assert-ClcHostRecord {
    param($Value,[string] $Kind)
    if ($Kind -ceq 'host') {
        Assert-ClcObject $Value @('schemaVersion','recordKind','applicationId','targetId','siteName','applicationPoolName','applicationRoot','siteId')
        Assert-ClcInteger $Value.schemaVersion 3 3
        Assert-ClcSiteName $Value.siteName
        Assert-ClcCode $Value.applicationPoolName 64
        Assert-ClcAbsolutePath $Value.applicationRoot
        Assert-ClcInteger $Value.siteId 1 4294967295
    } elseif ($Kind -ceq 'state') {
        Assert-ClcObject $Value @('schemaVersion','recordKind','applicationId','targetId','current','pending')
        Assert-ClcInteger $Value.schemaVersion 2 2
        if ($null -ne $Value.current) {
            $current=$Value.current
            Assert-ClcObject $current @('release','attemptId','environment','readyUtc','workflow','backupAttemptId','toolkit')
            Assert-ClcReleaseReference $current.release
            Assert-ClcGuid $current.attemptId
            Assert-ClcGuid $current.backupAttemptId
            Assert-ClcEnum $current.environment @('Staging','Production')
            Assert-ClcTimestamp $current.readyUtc
            Assert-ClcText $current.toolkit 120 '^[A-Za-z0-9.-]+$'
            Assert-ClcObject $current.workflow @('path','runId','runAttempt')
            Assert-ClcWorkflow $current.workflow.path
            Assert-ClcInteger $current.workflow.runId 1
            Assert-ClcInteger $current.workflow.runAttempt 1
        }
        if ($null -ne $Value.pending) {
            $pending=$Value.pending
            Assert-ClcObject $pending @('attemptId','release','startedUtc','previousIis','backupSha256')
            Assert-ClcGuid $pending.attemptId
            Assert-ClcReleaseReference $pending.release
            Assert-ClcTimestamp $pending.startedUtc
            Assert-ClcObject $pending.previousIis @('siteState','poolState','siteAutoStart','poolAutoStart')
            foreach ($name in @('siteState','poolState')) { Assert-ClcEnum $pending.previousIis[$name] @('Started','Stopped') }
            Assert-ClcBoolean $pending.previousIis.siteAutoStart
            Assert-ClcBoolean $pending.previousIis.poolAutoStart
            if ($null -ne $pending.backupSha256) { Assert-ClcHash $pending.backupSha256 }
        }
    } else {
        Stop-ClcError Clc.UnsupportedContract
    }
    Assert-ClcEnum $Value.recordKind @($Kind)
    Assert-ClcId $Value.applicationId
    Assert-ClcId $Value.targetId
}

function Read-ClcLocalRecord {
    param([string] $Path,[string] $Kind)
    try {
        $stream=Open-ClcReadFile $Path 'Read, Delete'
        try {
            $result=Read-ClcStream $stream $script:ClcLimits.Json ([Diagnostics.Stopwatch]::StartNew()) -Capture
            return Read-ClcJson $result.bytes $Kind
        } finally { $stream.Dispose() }
    } catch {
        Stop-ClcError Clc.InvalidState "Could not read a compatible $Kind record at '$Path'. Preserve the records and verify the target or follow the existing-host adoption procedure."
    }
}

function Write-ClcLocalBytes {
    param([string] $Path,[byte[]] $Bytes,[switch] $Replace)
    $parent=[IO.Path]::GetDirectoryName($Path)
    Assert-ClcStoragePath $parent -Directory
    Assert-ClcStoragePath $Path -AllowMissing
    $temporary=Join-Path $parent ('.clc-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        $stream=[IO.File]::Open($temporary,'CreateNew','Write','None')
        try { $stream.Write($Bytes); $stream.Flush($true) }
        finally { $stream.Dispose() }
        if ($Replace) { [IO.File]::Replace($temporary,$Path,[NullString]::Value) }
        else { [IO.File]::Move($temporary,$Path) }
    } catch {
        Stop-ClcError Clc.RecordWriteFailed ("Could not publish '$Path' (0x{0:X8}). Check directory write access, disk space and open file handles." -f $_.Exception.GetBaseException().HResult)
    } finally {
        try { [IO.File]::Delete($temporary) } catch { }
    }
}

function Write-ClcLocalRecord {
    param([string] $Path,$Record,[switch] $Replace)
    $bytes=[Text.Encoding]::UTF8.GetBytes(($Record | ConvertTo-Json -Depth 8 -Compress))
    $null=Read-ClcJson $bytes $Record.recordKind
    Write-ClcLocalBytes $Path $bytes -Replace:$Replace
}

function Sync-ClcLocalRecordVolume {
    param([string] $Path)
    [Clc.Deployment.NativeStorage]::FlushVolume([IO.Path]::GetPathRoot($Path).TrimEnd('\'))
}

function Save-ClcDeploymentState {
    param($Context)
    Write-ClcLocalRecord $Context.layout.state $Context.state -Replace
    try { Sync-ClcLocalRecordVolume $Context.layout.state }
    catch {
        Stop-ClcError Clc.RecordWriteFailed "Could not flush '$($Context.layout.state)' to disk. Check the deployment volume before retrying."
    }
}

function Get-ClcUtc {
    [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ',[Globalization.CultureInfo]::InvariantCulture)
}

function Open-ClcDeploymentLock {
    param($Layout,[switch] $Probe)
    $path=$Layout.lock
    $stream=$null
    try {
        Assert-ClcStoragePath $path -AllowMissing
        $attributes=Get-ClcPathAttributes $path
        if ($Probe -and $null -eq $attributes) { return }
        if ($attributes -band [IO.FileAttributes]::ReadOnly) {
            Stop-ClcError Clc.InsufficientAccess "Clear the Read-only attribute on '$path' so the deployment lock can be opened for writing."
        }
        $mode=if ($Probe) { 'Open' } else { 'OpenOrCreate' }
        $share=if ($Probe) { 'ReadWrite, Delete' } else { 'None' }
        $stream=[IO.File]::Open($path,$mode,'ReadWrite',$share)
        if (-not [Clc.Deployment.NativeStorage]::HasSingleLink($stream.SafeFileHandle)) {
            Stop-ClcError Clc.UnsafePath 'The deployment lock must not be a hard link.'
        }
        if ($stream.Length -ne 0) { Stop-ClcError Clc.UnsafePath "Expected an empty lock file at '$path'. Preserve the unexpected file." }
        if (-not $Probe) {
            $held=$stream
            $stream=$null
            return $held
        }
    } catch [UnauthorizedAccessException] {
        Stop-ClcError Clc.InsufficientAccess "Could not open deployment lock '$path' for writing. Check access for the deployment account."
    } catch [IO.IOException] {
        $cause=$_.Exception.GetBaseException()
        if ($Probe -and $cause -is [IO.FileNotFoundException]) { return }
        if (($cause.HResult -band 0xffff) -in 32,33) {
            Stop-ClcError Clc.DeploymentLocked "Deployment lock '$path' is busy. Wait for the active deployment or close the conflicting file handle."
        }
        Stop-ClcError Clc.StorageFailed "Could not open deployment lock '$path'. Check the path and local storage."
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

function Get-ClcAttemptPaths {
    param($Layout,[string] $AttemptId)
    Assert-ClcGuid $AttemptId
    $root=Join-Path $Layout.deployment ('attempt-'+$AttemptId)
    return @{root=$root;stage=(Join-Path $root 'stage');backup=(Join-Path $root 'backup')}
}
