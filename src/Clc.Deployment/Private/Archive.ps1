function Test-ClcArchiveStream {
    param([IO.Stream] $Stream,[Diagnostics.Stopwatch] $Clock,[string] $ExpectedSha256,[switch] $IncludeManifest)
    $Stream.Position=0
    $archiveDigest=Read-ClcStream $Stream $script:ClcLimits.Compressed $Clock
    if ($ExpectedSha256 -and $archiveDigest.sha256 -cne $ExpectedSha256) {
        Stop-ClcError Clc.HashMismatch 'Artifact SHA-256 differs from the trusted workflow value.'
    }
    $Stream.Position=0
    $zip=$null
    try {
        $zip=[IO.Compression.ZipArchive]::new($Stream,[IO.Compression.ZipArchiveMode]::Read,$true)
        if ($zip.Entries.Count -lt 2 -or $zip.Entries.Count -gt $script:ClcLimits.Entries) { Stop-ClcError Clc.UnsafeArchive }
        $files=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $zip.Entries) {
            $name=$entry.FullName
            $mode=($entry.ExternalAttributes -shr 16) -band 0xf000
            if (-not $seen.Add($name) -or $entry.ExternalAttributes -band 0x410 -or $mode -notin @(0,0x8000)) {
                Stop-ClcError Clc.UnsafeArchive 'Archive contains a duplicate path, directory entry or link.'
            }
            if ($name -cne 'manifest.json') { Assert-ClcArchiveName $name -PayloadOnly; Assert-ClcPublishName $name.Substring(12) }
            $files.Add($name,$entry)
        }
        if (-not $files.ContainsKey('manifest.json')) { Stop-ClcError Clc.UnsafeArchive }
        $manifestBytes=(Read-ClcArchiveEntry $files['manifest.json'] $script:ClcLimits.Json $Clock -Capture).bytes
        $manifest=Read-ClcJson $manifestBytes 'release-manifest'
        if ($files.Count -ne $manifest.files.Count+1) { Stop-ClcError Clc.HashMismatch }
        $runtimeName='application/'+[IO.Path]::GetFileNameWithoutExtension($manifest.entryPoint)+'.runtimeconfig.json'
        if (-not $files.ContainsKey('application/web.config') -or -not $files.ContainsKey($runtimeName)) {
            Stop-ClcError Clc.UnsafeArchive 'Package is missing web.config or the application runtime configuration.'
        }
        $total=0L
        foreach ($file in $manifest.files) {
            if (-not $files.ContainsKey($file.path)) { Stop-ClcError Clc.HashMismatch }
            $capture=$file.path -cin @('application/web.config',$runtimeName)
            $limit=if ($capture) { [Math]::Min($file.length,$script:ClcLimits.Json) } else { $file.length }
            $digest=Read-ClcArchiveEntry $files[$file.path] $limit $Clock -Capture:$capture
            if ($digest.length -ne $file.length -or $digest.sha256 -cne $file.sha256) { Stop-ClcError Clc.HashMismatch }
            if ($file.path -ceq 'application/web.config') { Assert-ClcWebConfig $digest.bytes }
            if ($file.path -ceq $runtimeName) { Assert-ClcRuntimeConfig $digest.bytes $manifest.runtime.framework }
            $total+=$digest.length
        }
        $result=[ordered]@{
            contractFamily='clc-iis-release'; packageContractVersion=$manifest.schemaVersion; integrityVerified=$true
            applicationId=$manifest.applicationId; targetId=$manifest.targetId; releaseId=$manifest.releaseId; sourceCommit=$manifest.source.commit
            archiveSha256=$archiveDigest.sha256; manifestSha256=(Get-ClcBytesHash $manifestBytes); inventorySha256=$manifest.inventorySha256
            fileCount=$manifest.files.Count; totalBytes=$total; builderVersion=$manifest.builder.version
        }
        if ($IncludeManifest) { $result.manifest=$manifest }
        return [pscustomobject]$result
    } catch {
        if ($_.FullyQualifiedErrorId -like 'Clc.*') { throw }
        Stop-ClcError Clc.UnsafeArchive 'The release ZIP could not be read. Verify the archive and try downloading it again.'
    } finally { if ($null -ne $zip) { $zip.Dispose() } }
}

function Read-ClcArchiveEntry {
    param($Entry,[long] $Limit,[Diagnostics.Stopwatch] $Clock,[switch] $Capture)
    if ($Entry.Length -gt $Limit) { Stop-ClcError Clc.UnsafeArchive 'A ZIP entry exceeds the allowed size.' }
    $input=$Entry.Open()
    try {
        $digest=Read-ClcStream $input $Limit $Clock -Capture:$Capture
        if ($digest.length -ne $Entry.Length) { Stop-ClcError Clc.UnsafeArchive 'A ZIP entry did not have its declared length.' }
        return $digest
    } finally { $input.Dispose() }
}
