param([Parameter(Mandatory)][string] $DotnetPath, [Parameter(Mandatory)][string] $OutputRoot, [string] $ToolsRoot)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$verify = Join-Path $PSScriptRoot '../tools/Test-ClcDeploymentAspNetCore.ps1'
$output = [IO.Path]::GetFullPath($OutputRoot)
$params = @{ DotnetPath=$DotnetPath; OutputRoot=$output }
$development = & $verify @params

# Leave the checkout's assets pointing at a package cache that no longer exists.
$cache = Get-Item -LiteralPath (Join-Path (Split-Path $development.packageFeed -Parent) 'packages')
if ($cache.Parent.Parent.FullName -cne $output -or $cache.Parent.Name -cnotmatch '^clc-deployment-aspnetcore-[0-9a-f]{32}$') {
    throw 'Unexpected qualification cache path.'
}
Remove-Item -LiteralPath $cache.FullName -Recurse -Force
# Change a compile input while preserving its timestamp across the two stable packs.
$fixture = [IO.Directory]::CreateDirectory((Join-Path $output ([guid]::NewGuid().ToString('N'))))
$targets = Join-Path $fixture.FullName 'Marker.targets'
$marker = Join-Path $fixture.FullName 'Marker.cs'
[IO.File]::WriteAllText($targets, @'
<Project>
  <ItemGroup Condition="'$(MSBuildProjectName)' == 'Clc.Deployment.AspNetCore'">
    <Compile Include="$(MSBuildThisFileDirectory)Marker.cs" />
  </ItemGroup>
</Project>
'@)
$testedDll = Join-Path $PSScriptRoot 'Clc.Deployment.AspNetCore.Tests/bin/Release/net10.0/Clc.Deployment.AspNetCore.dll'
$original = $env:CustomAfterMicrosoftCommonTargets
try {
    $env:CustomAfterMicrosoftCommonTargets = $targets
    $attribute = '[assembly: System.Reflection.AssemblyMetadata("Marker", "first")]'
    [IO.File]::WriteAllText($marker, $attribute)
    $timestamp = [IO.File]::GetLastWriteTimeUtc($marker)
    $stable = & $verify @params -ReleaseVersion '1.2.3'
    $firstHash = (Get-FileHash -LiteralPath $testedDll).Hash
    [IO.File]::WriteAllText($marker, $attribute.Replace('first','other'))
    [IO.File]::SetLastWriteTimeUtc($marker, $timestamp)
    $repeat = & $verify @params -ReleaseVersion '1.2.3'
} finally {
    $env:CustomAfterMicrosoftCommonTargets = $original
}
if ($stable.packageSha256 -ceq $repeat.packageSha256 -or (Get-FileHash -LiteralPath $testedDll).Hash -ceq $firstHash) {
    throw 'Same-version qualification reused the first candidate.'
}
$candidate = & $verify @params -ReleaseVersion '0.1.0-beta.26'
$originalPackages=$env:NUGET_PACKAGES
try {
    & "$PSScriptRoot/Test-ConsumerMetadata.ps1" -DotnetPath $DotnetPath -Feed $candidate.packageFeed -Version $candidate.packageVersion -Work (Join-Path $output 'webhook')
    if (-not $ToolsRoot) {
        $ToolsRoot=Join-Path $output 'tools'
        & "$PSScriptRoot/../tools/Initialize-VerificationTools.ps1" -DestinationRoot $ToolsRoot -Actionlint
    }
    $substitute=Join-Path (Split-Path $repeat.packageFeed) 'packages/clc.deployment.aspnetcore/1.2.3/lib/net10.0/Clc.Deployment.AspNetCore.dll'
    & "$PSScriptRoot/Test-ExampleIntegration.ps1" -DotnetPath $DotnetPath -Feed $candidate.packageFeed -ToolsRoot $ToolsRoot -Work (Join-Path $output 'examples') -Substitute $substitute
} finally { $env:NUGET_PACKAGES=$originalPackages }
$beta = & $verify @params -ReleaseVersion '2.0.0-beta.1'
try {
    & $verify @params -ReleaseVersion $beta.packageVersion -PackagePath (Join-Path $beta.packageFeed $beta.package) -SourceCommit ('0' * 40)
} catch {
    if ($_.Exception.Message -cne 'Companion package ID, version, license, repository or source commit metadata differs.') { throw }
    Write-Host 'Packed companion version matrix and mismatched source rejection passed.'
    return
}
throw 'The candidate with a mismatched source commit passed qualification.'
