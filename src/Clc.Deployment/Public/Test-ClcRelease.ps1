function Test-ClcRelease {
    [CmdletBinding(DefaultParameterSetName='Archive')]
    param(
        [Parameter(Mandatory,ParameterSetName='Archive',Position=0)][ValidateNotNullOrEmpty()][string] $ArchivePath,
        [Parameter(Mandatory,ParameterSetName='Tag')][ValidateNotNullOrEmpty()][string] $ReleaseTag
    )
    $stream=$null
    try {
        if ($PSCmdlet.ParameterSetName -ceq 'Tag') {
            $tag=Get-ClcDeploymentTag $ReleaseTag
            return [pscustomobject][ordered]@{tag=$tag.tag;releaseId=$tag.releaseId;channel=$tag.channel;releaseSequence=$tag.releaseSequence}
        }
        $stream=Open-ClcReadFile $ArchivePath
        Test-ClcArchiveStream $stream ([Diagnostics.Stopwatch]::StartNew())
    } catch {
        $code = 'Clc.UnsafeArchive'
        if ($_.FullyQualifiedErrorId -like 'Clc.*') { $code = $_.FullyQualifiedErrorId.Split(',')[0] }
        $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
            [IO.InvalidDataException]::new('Release inspection failed.'), $code,
            [Management.Automation.ErrorCategory]::InvalidData, $null))
    } finally { if ($null -ne $stream) { $stream.Dispose() } }
}
