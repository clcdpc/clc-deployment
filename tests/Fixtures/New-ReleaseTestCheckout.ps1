param([string] $RepositoryRoot, [string] $FixtureRepo, [switch] $UsePinnedSdk)
. "$RepositoryRoot/tools/Distribution.Common.ps1"
$null = [IO.Directory]::CreateDirectory((Join-Path $FixtureRepo 'src'))
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'src/Clc.Deployment') -Destination (Join-Path $FixtureRepo 'src') -Recurse
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'tools') -Destination $FixtureRepo -Recurse
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'VERSION') -Destination $FixtureRepo
[IO.File]::WriteAllText((Join-Path $FixtureRepo 'tools/release-plan.json'),'{"component":"toolkit","version":"1.2.3"}')
# Record the final host call inside the fixture checkout.
Set-Content (Join-Path $fixtureRepo 'src/Clc.Deployment/Public/Invoke-ClcIisDeployment.ps1') -Value @'
function Invoke-ClcIisDeployment {
    param($ApplicationId,$TargetId,$ArchivePath,$ExpectedSha256,$ReleaseTag,$ExpectedSourceCommit,
        $ExpectedRepository,$RuntimeEnvironment,$ExpectedRuntimeAccount,$ToolkitRevision,$Hostname)
    if ([string]$Hostname -cne [string]$env:CLC_FIXTURE_EXPECTED_HOSTNAME) { throw 'Wrong environment hostname.' }
    if ($TargetId -cne 'probe-dev' -or $ExpectedRuntimeAccount -cne 'fixture-runtime' -or $ToolkitRevision -cnotmatch '^[a-f0-9]{40}$' -or
        (Get-FileHash $ArchivePath).Hash -ine $ExpectedSha256) { throw 'Unexpected deployment inputs.' }
    Add-Content $env:CLC_FIXTURE_HOST_CALLS $ExpectedSha256
    if ($env:CLC_FIXTURE_HOST_FAILURE -eq '1') { throw 'Fixture host preflight failure.' }
    return [pscustomobject]@{status='Deployed';https=@{mode='Hostname';action='Preserve';hostname=$Hostname;expectedHostname=$Hostname;
        port=443;address='*';sni=$true;validation='Passed';certificateStore='My';certificateThumbprint='A'*40
        expiresUtc='2030-01-01';readinessUrl="https://$Hostname/health/ready"}}
}
'@
# Use queued HTTP responses with the real release entry points and package checks.
Add-Content -LiteralPath (Join-Path $FixtureRepo 'tools/SharedReleasePublisher.Common.ps1') -Value @'

function New-SharedReleaseHttpClient {
    [Net.Http.HttpClient]::new($global:ClcReleaseFixtureHttp, $false)
}
'@
if ($UsePinnedSdk) {
    # Reuse the verified SDK provisioned for this test process.
    [IO.File]::WriteAllText((Join-Path $FixtureRepo 'tools/Initialize-PinnedSdk.ps1'), @'
param([string] $DestinationRoot)
[pscustomobject]@{ dotnetPath=$env:CLC_PINNED_DOTNET; sdkVersion=(& $env:CLC_PINNED_DOTNET --version).Trim() }
'@)
}
$null = Get-DistGit $FixtureRepo @('init','--initial-branch=master')
$null = Get-DistGit $FixtureRepo @('config','user.name','CLC Release Fixture')
$null = Get-DistGit $FixtureRepo @('config','user.email','release@example.invalid')
$null = Get-DistGit $FixtureRepo @('config','core.autocrlf','false')
$null = Get-DistGit $FixtureRepo @('add','.')
$null = Get-DistGit $FixtureRepo @('-c','commit.gpgsign=false','commit','-m','Commit offline release fixture')
Get-DistGit $FixtureRepo @('rev-parse','HEAD')
