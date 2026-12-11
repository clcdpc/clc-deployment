param([string] $RepositoryRoot, [string] $FixtureRepo, [switch] $UsePinnedSdk)
. "$RepositoryRoot/tools/Distribution.Common.ps1"
$null = [IO.Directory]::CreateDirectory((Join-Path $FixtureRepo 'src'))
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'src/Clc.Deployment') -Destination (Join-Path $FixtureRepo 'src') -Recurse
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'tools') -Destination $FixtureRepo -Recurse
Copy-Item -LiteralPath (Join-Path $RepositoryRoot 'VERSION') -Destination $FixtureRepo
# Record the final host call inside the fixture checkout.
Set-Content (Join-Path $fixtureRepo 'src/Clc.Deployment/Public/Invoke-ClcIisDeployment.ps1') -Value @'
function Invoke-ClcIisDeployment {
    param($ApplicationId,$TargetId,$ArchivePath,$ExpectedSha256,$ReleaseTag,$ExpectedSourceCommit,
        $ExpectedRepository,$RuntimeEnvironment,$ExpectedRuntimeAccount,$ToolkitRevision)
    if ($TargetId -cne 'probe-dev' -or $ExpectedRuntimeAccount -cne 'fixture-runtime' -or $ToolkitRevision -cnotmatch '^[a-f0-9]{40}$' -or
        (Get-FileHash $ArchivePath).Hash -ine $ExpectedSha256) { throw 'Unexpected deployment inputs.' }
    Add-Content $env:CLC_FIXTURE_HOST_CALLS $ExpectedSha256
    if ($env:CLC_FIXTURE_HOST_FAILURE -eq '1') { throw 'Fixture host preflight failure.' }
    return [pscustomobject]@{status='Deployed'}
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
