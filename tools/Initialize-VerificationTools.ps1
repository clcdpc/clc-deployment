[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $DestinationRoot,
    [switch] $Pester,
    [switch] $Actionlint,
    [switch] $Sdk
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/Distribution.Common.ps1"
Assert-DistLocalPath $DestinationRoot
if ([IO.Path]::Exists($DestinationRoot)) { throw 'Choose a new directory for verification tools.' }
$null=[IO.Directory]::CreateDirectory($DestinationRoot)
$lock=Get-Content "$PSScriptRoot/dependencies.lock.json" -Raw | ConvertFrom-Json -AsHashtable
$tools=@('powershell')
if ($Pester) { $tools+='pester' }
if ($Actionlint) {
    $tools+=@('actionlint','yaml')
    $lock.actionlint=Get-Content "$PSScriptRoot/github-setup-check/tests/actionlint.lock.json" -Raw | ConvertFrom-Json -AsHashtable
}
foreach ($name in $tools) {
    $archive=Join-Path $DestinationRoot "$name.zip"
    Invoke-WebRequest -Uri $lock[$name].url -OutFile $archive -TimeoutSec 120
    if ((Get-FileHash -LiteralPath $archive).Hash.ToLowerInvariant() -cne $lock[$name].sha256) {
        throw "Distribution digest mismatch for $name."
    }
    if ($name -ceq 'pester' -and [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData([IO.File]::ReadAllBytes($archive))) -cne $lock.pester.sha512Base64) {
        throw 'Pester official feed digest mismatch.'
    }
    [IO.Compression.ZipFile]::ExtractToDirectory($archive,(Join-Path $DestinationRoot $name))
}
if ($Sdk) {
    $env:DOTNET_GENERATE_ASPNET_CERTIFICATE='false'
    $env:DOTNET_CLI_TELEMETRY_OPTOUT='1'
    $env:DOTNET_NOLOGO='1'
    & "$PSScriptRoot/Initialize-PinnedSdk.ps1" -DestinationRoot (Join-Path $DestinationRoot 'sdk')
}
