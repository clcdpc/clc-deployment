[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SourceRoot,
    [Parameter(Mandatory)][string] $RelativePath
)
. (Join-Path $PSScriptRoot '../Distribution.Common.ps1')
Assert-DistName $RelativePath
$path=[IO.Path]::Combine($SourceRoot,$RelativePath.Replace('/','\'))
$stream=Open-DistEvidenceFile $path
try { (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() }
finally { $stream.Dispose() }
