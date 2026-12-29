[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SourceRoot,
    [Parameter(Mandatory)][string] $RelativePath
)
. (Join-Path $PSScriptRoot '../Distribution.Common.ps1')
. (Join-Path $PSScriptRoot 'Restore.Common.ps1')
$path=Resolve-ClcDependencyLockPath $SourceRoot $RelativePath
$stream=Open-DistEvidenceFile $path
try { (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() }
finally { $stream.Dispose() }
