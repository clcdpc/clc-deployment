param([Parameter(Mandatory)][string] $DotnetPath, [Parameter(Mandatory)][string] $OutputRoot)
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
$stable = & $verify @params -ReleaseVersion '1.2.3'
$testedDll = Join-Path $PSScriptRoot 'Clc.Deployment.AspNetCore.Tests/bin/Release/net10.0/Clc.Deployment.AspNetCore.dll'
$firstHash = (Get-FileHash -LiteralPath $testedDll).Hash
$original = $env:InformationalVersion
try {
    # Change the assembly bytes while keeping the NuGet package ID and version.
    $env:InformationalVersion = '1.2.3+second-candidate'
    $repeat = & $verify @params -ReleaseVersion '1.2.3'
} finally {
    $env:InformationalVersion = $original
}
if ($stable.packageSha256 -ceq $repeat.packageSha256 -or (Get-FileHash -LiteralPath $testedDll).Hash -ceq $firstHash) {
    throw 'Same-version qualification reused the first candidate.'
}
$beta = & $verify @params -ReleaseVersion '2.0.0-beta.1'
try {
    & $verify @params -ReleaseVersion $beta.packageVersion -PackagePath (Join-Path $beta.packageFeed $beta.package) -SourceCommit ('0' * 40)
} catch {
    if ($_.Exception.Message -cne 'Companion package ID, version, license, repository or source commit metadata differs.') { throw }
    Write-Host 'Packed companion version matrix and mismatched source rejection passed.'
    return
}
throw 'The candidate with a mismatched source commit passed qualification.'
