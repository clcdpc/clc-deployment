[CmdletBinding()]
param([Parameter(Mandatory)][string] $DestinationRoot)
Set-StrictMode -Version Latest; $ErrorActionPreference='Stop'
. "$PSScriptRoot/Distribution.Common.ps1"
Assert-DistLocalPath $DestinationRoot
if ([IO.Directory]::Exists($DestinationRoot) -or [IO.File]::Exists($DestinationRoot)) { throw 'Provision SDK into a new test dependency directory.' }
. "$PSScriptRoot/Sdk.Common.ps1"
$pin=Get-ClcSdkPin
$null=[IO.Directory]::CreateDirectory($DestinationRoot); $archive=Join-Path $DestinationRoot 'sdk.zip'
Invoke-WebRequest -Uri $pin.url -OutFile $archive -TimeoutSec 180
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA512).Hash.ToLowerInvariant() -cne $pin.sha512) { throw 'Official SDK distribution digest differs.' }
$root=Join-Path $DestinationRoot 'sdk'; [IO.Compression.ZipFile]::ExtractToDirectory($archive,$root)
$dotnet=Join-Path $root 'dotnet.exe'
Push-Location $root
try { Assert-ClcSdkVersion (& $dotnet --version) $LASTEXITCODE } finally { Pop-Location }
[pscustomobject]@{dotnetPath=$dotnet;sdkVersion=$pin.version;archiveSha512=$pin.sha512;installation='Test dependency only; no system installation or trust-store change requested'}
