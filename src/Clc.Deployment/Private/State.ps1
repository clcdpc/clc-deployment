
function Assert-ClcDeploymentUri {
    param($Value)
    Assert-ClcText $Value 256 '^https://[^/?#@\\]+/health/ready$'
    $uri=[uri]$Value
    if (-not $uri.IsAbsoluteUri -or $uri.Scheme -cne 'https' -or $uri.HostNameType -ne 'Dns' -or
        $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -cne '/health/ready') {
        Stop-ClcError Clc.InvalidReadinessUri 'Supply an absolute HTTPS DNS hostname and /health/ready.'
    }
}
function Assert-ClcSiteName {
    param($Value)
    Assert-ClcText $Value 64 '^[A-Za-z0-9][A-Za-z0-9 ._-]{0,63}$'
    if ($Value.EndsWith(' ') -or $Value.EndsWith('.')) { Stop-ClcError Clc.InvalidContract 'Use an IIS site name without a trailing period or space.' }
}

function Assert-ClcReleaseReference {
    param($Value)
    Assert-ClcObject $Value @('attemptId','tag','archiveSha256','manifestSha256')
    Assert-ClcGuid $Value.attemptId
    $tag=Get-ClcDeploymentTag $Value.tag
    if ($tag.channel -ceq 'ArtifactOnly') { Stop-ClcError Clc.InvalidState }
    Assert-ClcHash $Value.archiveSha256
    Assert-ClcHash $Value.manifestSha256
}

function Assert-ClcHostRecord {
    param($Value,[string] $Kind)
    if ($Value -isnot [Collections.IDictionary] -or -not $Value.Contains('schemaVersion') -or
        $Value.schemaVersion -isnot [long] -or ($Value.schemaVersion -ne 1 -and ($Kind -cnotin @('host','attempt') -or $Value.schemaVersion -ne 2)) -or -not $Value.Contains('recordKind') -or
        $Value.recordKind -cne $Kind) { Stop-ClcError Clc.InvalidState 'The local deployment record is missing, unsupported or inconsistent.' }
    switch -CaseSensitive ($Kind) {
        host {
            $keys=@('schemaVersion','recordKind','applicationId','targetId','siteName','applicationPoolName','applicationRoot','siteId')
            if ($Value.schemaVersion -eq 1) { $keys+='readinessUri' }
            Assert-ClcObject $Value $keys
            Assert-ClcId $Value.applicationId
            Assert-ClcId $Value.targetId
            Assert-ClcSiteName $Value.siteName
            Assert-ClcCode $Value.applicationPoolName 64
            Assert-ClcAbsolutePath $Value.applicationRoot
            if ($Value.schemaVersion -eq 1) { Assert-ClcDeploymentUri $Value.readinessUri }
            Assert-ClcInteger $Value.siteId 1 4294967295
        }
        state {
            Assert-ClcObject $Value @('schemaVersion','recordKind','applicationId','targetId','current','highWater','pending')
            Assert-ClcId $Value.applicationId
            Assert-ClcId $Value.targetId
            if ($null -ne $Value.highWater) { Assert-ClcReleaseReference $Value.highWater }
            if ($null -ne $Value.pending) { Assert-ClcReleaseReference $Value.pending }
            if ($null -ne $Value.current) {
                Assert-ClcObject $Value.current @('release','configurationRevision','keyStoreCompatibilityId','environment','readyUtc')
                Assert-ClcReleaseReference $Value.current.release
                Assert-ClcCode $Value.current.configurationRevision 64
                Assert-ClcCode $Value.current.keyStoreCompatibilityId 128
                Assert-ClcEnum $Value.current.environment @('Staging','Production')
                Assert-ClcTimestamp $Value.current.readyUtc
            }
        }
        attempt {
            if ($Value.schemaVersion -eq 2) {
                Assert-ClcObject $Value @('schemaVersion','recordKind','phase','deployment','helper','startedUtc','reason','errorCode')
                Assert-ClcEnum $Value.phase @('PreparingRecovery')
                Assert-ClcCode $Value.reason
                if ($Value.deployment.schemaVersion -ne 1) { Stop-ClcError Clc.InvalidState }
                Assert-ClcHostRecord $Value.deployment attempt
                if ($Value.deployment.phase -cin @('Recovering','Restored')) { Stop-ClcError Clc.InvalidState }
            } else {
                Assert-ClcObject $Value @('schemaVersion','recordKind','applicationId','targetId','release','previous','phase','backupVerified','helper','startedUtc','toolkitVersion','reason','errorCode')
                Assert-ClcId $Value.applicationId
                Assert-ClcId $Value.targetId
                Assert-ClcReleaseReference $Value.release
                if ($null -ne $Value.previous) { Assert-ClcReleaseReference $Value.previous }
                Assert-ClcEnum $Value.phase @('Preparing','Stopping','Replacing','Checking','Ready','Recovering','Restored')
                Assert-ClcBoolean $Value.backupVerified
                Assert-ClcVersion $Value.toolkitVersion
                if ($null -ne $Value.reason) { Assert-ClcCode $Value.reason }
            }
            Assert-ClcTimestamp $Value.startedUtc
            if ($null -ne $Value.helper) {
                Assert-ClcObject $Value.helper @('status','processId','creationUtc')
                Assert-ClcEnum $Value.helper.status @('Intent','Started','Exited')
                if ($Value.helper.status -ceq 'Intent') {
                    if ($null -ne $Value.helper.processId -or $null -ne $Value.helper.creationUtc) { Stop-ClcError Clc.InvalidState }
                } else {
                    Assert-ClcInteger $Value.helper.processId 1 4294967295
                    Assert-ClcTimestamp $Value.helper.creationUtc -Native
                }
            }
            if ($null -ne $Value.errorCode) { Assert-ClcCode $Value.errorCode }
        }
        default { Stop-ClcError Clc.UnsupportedContract }
    }
}

function Read-ClcLocalRecord {
    param([string] $Path,[string] $Kind)
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        try { $file=Read-ClcHeldFile $Path $handles }
        catch {
            if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { Stop-ClcError Clc.UnsafePath "Deployment record. $($_.Exception.Message)" }
            throw
        }
        $record=Read-ClcJson $file.bytes $Kind
        if ($Kind -ceq 'host') { $record.Remove('readinessUri') }
        return ,$record
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}
function Assert-ClcRecordPublication {
    param([string] $Path,[switch] $Replace,[switch] $ObserveOnly)
    Assert-ClcPathSpelling $Path
    $parent=[IO.Path]::GetDirectoryName($Path)
    Assert-ClcStoragePath $parent -Directory
    if ($Replace) {
        $facts=Assert-ClcStoragePath $Path -PassThru
        if ($facts.Attributes -band [IO.FileAttributes]::ReadOnly) {
            Stop-ClcError Clc.InsufficientAccess "Clear the Read-only attribute on '$Path' before replacing the deployment record."
        }
        if (-not $ObserveOnly) {
            try {
                $handle=[Clc.Foundation.NativePaths]::OpenForDelete($Path)
                try { $opened=[Clc.Foundation.NativePaths]::Observe($handle) }
                finally { $handle.Dispose() }
            } catch {
                Stop-ClcError Clc.InsufficientAccess "Verify that deployment account '$(Get-ClcCallerSid)' can replace '$Path'. Check Delete on the record, Delete Child on its parent, and conflicting handles."
            }
            if ($opened.VolumeId -cne $facts.VolumeId -or $opened.FileId -cne $facts.FileId -or $opened.LinkCount -ne 1 -or
                ($opened.Attributes -band 0x410) -ne 0 -or $opened.CanonicalPath -ine $Path) {
                Stop-ClcError Clc.UnsafePath "Deployment record '$Path' changed identity during replacement preflight."
            }
        }
    } elseif (Test-ClcStorageEntry $Path) {
        Stop-ClcError Clc.ContentDrift "The deployment record '$Path' already exists. Preserve it and inspect the attempt."
    }
    if ($ObserveOnly) {
        $parentDescriptor=Get-ClcSecurityDescriptor $parent
        if ($Replace) { Assert-ClcCallerCanDelete $Path (Get-ClcSecurityDescriptor $Path) $parentDescriptor }
        Assert-ClcCallerAccess $parent 2 "create a temporary file for '$Path'" $parentDescriptor
        $inherited=[Clc.Host.Native]::InheritedDescriptor($parentDescriptor,$null,$false)
        Assert-ClcCallerAccess $Path 0x120089 'reopen an inherited temporary file for record publication' $inherited -AllowParentReadAttributes
        Assert-ClcCallerCanDelete $Path $inherited $parentDescriptor -Operation 'rename an inherited temporary file (Delete on the file or Delete Child on its parent) for record publication'
        return
    }
    Publish-ClcLocalBytes $Path ([byte[]]@(0)) -Probe
}
function Publish-ClcLocalBytes {
    param([string] $Path,[byte[]] $Bytes,[switch] $Replace,[switch] $Probe)
    $parent=[IO.Path]::GetDirectoryName($Path)
    $temp=Join-Path $parent ('.clc-'+[guid]::NewGuid().ToString('D')+'.tmp')
    $destination=if ($Probe) { Join-Path $parent ('.clc-'+[guid]::NewGuid().ToString('D')+'.tmp') } else { $Path }
    try {
        $stream=[IO.File]::Open($temp,'CreateNew','Write','None')
        try { $stream.Write($Bytes); $stream.Flush($true) }
        finally { $stream.Dispose() }
    } catch [UnauthorizedAccessException] {
        Stop-ClcError Clc.InsufficientAccess "Verify that deployment account '$(Get-ClcCallerSid)' can create and write a temporary file for '$Path'."
    }
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        try { $verified=Read-ClcHeldFile $temp $handles $Bytes.Length -NoCapture -Temporary }
        catch {
            if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafePath,Stop-ClcError') { throw }
            if ($_.FullyQualifiedErrorId -ceq 'Clc.UnsafeArchive,Stop-ClcError') {
                Stop-ClcError Clc.ContentDrift "Temporary record bytes for '$Path' changed before publication."
            }
            Stop-ClcError Clc.InsufficientAccess "Could not reopen the temporary file for '$Path'. Verify read access for deployment account '$(Get-ClcCallerSid)' and check storage."
        }
        if ($verified.stream.Length -ne $Bytes.Length -or $verified.sha256 -cne (Get-ClcBytesHash $Bytes)) {
            Stop-ClcError Clc.ContentDrift "Temporary record bytes for '$Path' changed before publication."
        }
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
    try {
        [IO.File]::Move($temp,$destination,[bool]$Replace)
        if ($Probe) { [IO.File]::Delete($destination) }
    } catch [UnauthorizedAccessException] {
        Stop-ClcError Clc.InsufficientAccess "Verify that deployment account '$(Get-ClcCallerSid)' can write and publish '$Path'. Check whether another process is holding the file."
    }
}
function Write-ClcLocalBytes {
    param([string] $Path,[byte[]] $Bytes,[switch] $Replace)
    Assert-ClcPathSpelling $Path
    Assert-ClcStoragePath ([IO.Path]::GetDirectoryName($Path)) -Directory
    if ($Replace) { Assert-ClcStoragePath $Path }
    Publish-ClcLocalBytes $Path $Bytes -Replace:$Replace
}
function Write-ClcLocalRecord {
    param([string] $Path,$Record,[switch] $Replace)
    $bytes=[Text.Encoding]::UTF8.GetBytes(($Record | ConvertTo-Json -Depth 16 -Compress))
    $null=Read-ClcJson $bytes $Record.recordKind
    Write-ClcLocalBytes $Path $bytes -Replace:$Replace
}
function Sync-ClcLocalRecordVolume {
    param([string] $Path)
    # The record writer validates the parent on a native volume with no mount-point reparses.
    [Clc.Foundation.NativePaths]::FlushVolume([IO.Path]::GetPathRoot($Path).TrimEnd('\'))
}
# Under the target lock, null means publication could not be resolved from disk.
function Write-ClcAttemptState {
    param($Context,$Reference,[ref] $Pending)
    try {
        Write-ClcLocalRecord $Context.layout.state $Context.state -Replace
        $Pending.Value=$null -ne $Context.state.pending
    } catch {
        $Pending.Value=$null
        try { $observed=Read-ClcLocalRecord $Context.layout.state state }
        catch {
            Stop-ClcError Clc.InvalidState "Could not confirm state publication for attempt $($Reference.attemptId). Preserve its records and inspect state.json and IIS before proceeding."
        }
        $Pending.Value=$null -ne $observed.pending -and (Test-ClcSameReference $observed.pending $Reference)
        throw
    }
}

function Get-ClcUtc {
    [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ',[Globalization.CultureInfo]::InvariantCulture)
}

function Enter-ClcDeploymentLock {
    param($Layout)
    Assert-ClcStoragePath $Layout.deployment -Directory
    $created=$false
    try {
        # FileShare.None is held by the mutator through the final state write.
        # Open the leaf itself, including a reparse point, to avoid following it.
        $stream=[Clc.Foundation.NativePaths]::OpenDeploymentLock($Layout.lock,[ref]$created)
    } catch {
        Stop-ClcError Clc.DeploymentLocked "Could not open '$($Layout.lock)' exclusively for reading and writing as deployment account '$(Get-ClcCallerSid)'. Check for an active runner and verify lock path access."
    }
    try {
        $facts=[Clc.Foundation.NativePaths]::Observe($stream.SafeFileHandle)
        if ($facts.CanonicalPath -ine $Layout.lock -or ($facts.Attributes -band 0x410) -ne 0 -or $facts.LinkCount -ne 1 -or $stream.Length -ne 0) {
            Stop-ClcError Clc.UnsafePath 'The deployment lock does not identify the expected regular file.'
        }
        Assert-ClcNoNamedStreams $Layout.lock
        if ($created) {
            # NTFS may grant the create handle more access than a later open of the same file.
            $descriptor=[Clc.Foundation.NativePaths]::SecurityDescriptor($stream.SafeFileHandle)
            Assert-ClcCallerAccess $Layout.lock 0x12019f 'reopen the newly created deployment lock for reading and writing' $descriptor -AllowParentReadAttributes
        }
        return $stream
    } catch { $stream.Dispose(); throw }
}

function Get-ClcAttemptPaths {
    param($Layout,[string] $AttemptId)
    Assert-ClcGuid $AttemptId
    $root=Join-Path $Layout.deployment ('attempt-'+$AttemptId)
    return @{root=$root;journal=(Join-Path $root 'attempt.json');manifest=(Join-Path $root 'manifest.json');
        stage=(Join-Path $root 'stage');backup=(Join-Path $root 'backup');work=(Join-Path $root 'replace.tmp');
        beforeRecovery=(Join-Path $root 'before-recovery.json')}
}
function Read-ClcRetainedManifest {
    param($HostContext,$Reference)
    $paths=Get-ClcAttemptPaths $HostContext.layout $Reference.attemptId
    $handles=[Collections.Generic.List[IDisposable]]::new()
    try {
        $file=Read-ClcHeldFile $paths.manifest $handles
        if ($file.sha256 -cne $Reference.manifestSha256) { Stop-ClcError Clc.ContentDrift 'The retained release manifest no longer matches the recorded digest.' }
        $manifest=Read-ClcJson $file.bytes 'release-manifest'
        $tag=Get-ClcDeploymentTag $Reference.tag
        if ($manifest.releaseId -cne $tag.releaseId -or $manifest.targetId -cne $HostContext.target.targetId -or
            $manifest.applicationId -cne $HostContext.target.applicationId) { Stop-ClcError Clc.InvalidState }
        return ,$manifest
    } finally { foreach ($handle in $handles) { $handle.Dispose() } }
}

function Test-ClcSameReference {
    param($First,$Second)
    return $First.attemptId -ceq $Second.attemptId -and $First.tag -ceq $Second.tag -and
        $First.archiveSha256 -ceq $Second.archiveSha256 -and $First.manifestSha256 -ceq $Second.manifestSha256
}
function Assert-ClcHostState {
    param($Context,[switch] $Recovery)
    $state=$Context.state; $iis=$Context.iis
    if ($state.applicationId -cne $Context.target.applicationId -or $state.targetId -cne $Context.target.targetId -or
        ($null -ne $state.pending -and ($null -eq $state.highWater -or -not (Test-ClcSameReference $state.pending $state.highWater))) -or
        ($null -ne $state.current -and ($null -eq $state.highWater -or
            (Get-ClcDeploymentTag $state.current.release.tag).releaseSequence -gt (Get-ClcDeploymentTag $state.highWater.tag).releaseSequence))) {
        Stop-ClcError Clc.InvalidState 'Local host and deployment records disagree. Preserve the state and inspect it.'
    }
    if ($null -ne $state.pending -and -not $Recovery) {
        Stop-ClcError Clc.RecoveryRequired ('Inspect retained attempt '+$state.pending.attemptId+' and use explicit recovery when the evidence permits.')
    }
    if ($null -ne $state.current) {
        if ($state.current.environment -cne $Context.environment) { Stop-ClcError Clc.TargetMismatch 'Use the runtime environment recorded by the current deployment.' }
        $Context.previous=Read-ClcRetainedManifest $Context $state.current.release
    } else { $Context.previous=$null }
    if ($Recovery) { return }
    if ($iis.siteState -cnotin @('Started','Stopped') -or $iis.poolState -cnotin @('Started','Stopped') -or
        $iis.workerCount -gt 1 -or ($iis.poolState -ceq 'Stopped' -and $iis.workerCount -ne 0)) {
        Stop-ClcError Clc.IisStateUnknown 'Wait for a stable site and pool with at most one worker before retrying.'
    }
    if ($null -eq $state.current -and ($iis.siteState -cne 'Stopped' -or $iis.poolState -cne 'Stopped' -or
        $iis.siteAutoStart -or $iis.poolAutoStart)) {
        Stop-ClcError Clc.IisSettings 'Before the first deployment, stop the site and pool and keep both automatic-start flags disabled.'
    }
    if ($null -ne $state.current -and (-not $iis.siteAutoStart -or -not $iis.poolAutoStart)) {
        Stop-ClcError Clc.IisSettings 'Verify both automatic-start flags on the commissioned site and pool.'
    }
    $files=@(if ($null -ne $Context.previous) { $Context.previous.files })
    $Context.liveDirectories=(Get-ClcTreeInventory $Context.layout.application $files -HostContext $Context).directories
}
