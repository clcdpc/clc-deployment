param([Parameter(Mandatory)][string] $DotnetPath, [Parameter(Mandatory)][string] $Work)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = Split-Path $PSScriptRoot -Parent
if ((& $DotnetPath --version) -cne '10.0.403') { throw 'Expected the pinned SDK.' }
if (Test-Path -LiteralPath $Work) { throw 'Select a new qualification directory.' }
$env:CLC_PINNED_DOTNET = $DotnetPath
$env:GH_TOKEN = 'fixture-token'
$env:GITHUB_OUTPUT = Join-Path $Work 'outputs.txt'
$toolkit = Join-Path $Work 'toolkit'
$revision = & "$PSScriptRoot/Fixtures/New-ReleaseTestCheckout.ps1" $repository $toolkit -UsePinnedSdk
. "$PSScriptRoot/Fixtures/ReleaseHttp.ps1"
$global:ClcReleaseFixtureHttp = [ClcReleaseTests.RecordingHandler]::new()

$source = Join-Path $Work 'consumer'
$fixture = Join-Path $PSScriptRoot 'Fixtures/Conventional'
foreach ($project in @('App','Tests')) {
    $directory = [IO.Directory]::CreateDirectory((Join-Path $source $project))
    Get-ChildItem -LiteralPath (Join-Path $fixture $project) -File | Copy-Item -Destination $directory.FullName
}
Copy-Item -LiteralPath (Join-Path $fixture 'NuGet.Config') -Destination $source
$config = @{
    contractVersion=3; requiredToolkitContractVersion=3; applicationId='probe'; repository='example/portal'
    integrationBranch='master'; devRuntimeEnvironment='Production'; orchestration=@{sharedRevision=$revision}
    producer=@{workflowPath='.github/workflows/release.yml'; job='package'}
    project='App/Probe.csproj'; testProject='Tests/Probe.Tests.csproj'
}
$configPath = Join-Path $source 'release.json'
$sourceCommit = 'a' * 40
function Invoke-FixturePackage([string] $Name) {
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json))
    foreach ($body in @(@{protected=$true;commit=@{sha=('b'*40)}}, @{object=@{type='commit';sha=$sourceCommit}})) {
        $global:ClcReleaseFixtureHttp.Enqueue(200, $null, [Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json)))
    }
    $global:ClcReleaseFixtureHttp.Enqueue(404, $null, [byte[]]::new(0))
    & "$toolkit/tools/release/New-ClcApplicationPackage.ps1" -ConfigurationPath $configPath -SourceRoot $source `
        -Reference 'v1.2.3-dev.1' -SourceCommit $sourceCommit -SharedSourceCommit $revision -RunId 123 -RunAttempt 1 `
        -OutputDirectory (Join-Path $Work $Name) | Out-Host
}
function Assert-FixtureFailure([string] $Name, [string] $Message) {
    try { Invoke-FixturePackage $Name } catch {
        if ($_.Exception.Message -cne $Message) { throw }
        if (Test-Path -LiteralPath (Join-Path $Work "$Name/qualified/release.zip")) { throw 'A failed build produced a package.' }
        return
    }
    throw "Packaging should have failed at $Name."
}

try {
    foreach ($project in @('App','Tests')) {
        $lock = Join-Path $source "$project/packages.lock.json"
        [IO.File]::Delete($lock)
        $message = if ($project -ceq 'App') { 'Application dependency lock is required.' } else { 'Test project dependency lock is required.' }
        Assert-FixtureFailure "missing-lock-$project" $message
        if ([IO.File]::Exists($lock) -or (Test-Path -LiteralPath (Join-Path $source 'App/obj/project.assets.json'))) {
            throw 'Restore ran before both dependency locks were checked.'
        }
        Copy-Item -LiteralPath (Join-Path $fixture "$project/packages.lock.json") -Destination $lock
    }

    $props = Join-Path $source 'Directory.Build.props'
    [IO.File]::WriteAllText($props, @'
<Project>
  <PropertyGroup Condition="'$(Configuration)|$(RuntimeIdentifier)|$(RestoreLockedMode)' == 'Release|win-x64|true'">
    <NuGetLockFilePath>release.lock.json</NuGetLockFilePath>
  </PropertyGroup>
</Project>
'@)
    foreach ($project in @('App','Tests')) {
        $selected = Join-Path $source "$project/release.lock.json"
        $message = if ($project -ceq 'App') { 'Application dependency lock is required.' } else { 'Test project dependency lock is required.' }
        Assert-FixtureFailure "missing-selected-lock-$project" $message
        if ([IO.File]::Exists($selected) -or (Test-Path -LiteralPath (Join-Path $source 'App/obj/project.assets.json'))) {
            throw 'A missing project-selected lock must stop qualification before restore.'
        }
        $default = Join-Path $fixture "$project/packages.lock.json"
        [IO.File]::WriteAllText($selected, [IO.File]::ReadAllText($default) + [Environment]::NewLine)
    }
    $selectedHash = (Get-FileHash -LiteralPath (Join-Path $source 'App/release.lock.json')).Hash.ToLowerInvariant()
    Invoke-FixturePackage 'selected-locks'
    $metadata = Get-Content -LiteralPath (Join-Path $Work 'selected-locks/metadata.json') -Raw | ConvertFrom-Json
    if ($metadata.build.dependencyLockSha256 -cne $selectedHash) { throw 'Expected the selected application lock digest.' }
    [IO.File]::Delete($props)

    Invoke-FixturePackage 'passing'
    if (-not (Test-Path -LiteralPath (Join-Path $Work 'passing/qualified/release.zip'))) { throw 'Missing qualified release.' }
    foreach ($project in @('App','Tests')) {
        $lock = "$project/packages.lock.json"
        if ((Get-FileHash (Join-Path $source $lock)).Hash -cne (Get-FileHash (Join-Path $fixture $lock)).Hash) {
            throw "Qualification changed $lock."
        }
    }

    $test = Join-Path $source 'Tests/ProbeTests.cs'
    [IO.File]::WriteAllText($test, [IO.File]::ReadAllText($test).Replace('v1-2-3-dev-1','wrong-release'))
    Assert-FixtureFailure 'failing-test' 'Application qualification failed.'

    $originalTest = [IO.File]::ReadAllText((Join-Path $fixture 'Tests/ProbeTests.cs'))
    foreach ($attribute in @('', '[Fact(Skip = "fixture")]')) {
        [IO.File]::WriteAllText($test, $originalTest.Replace('[Fact]', $attribute))
        $name = if ($attribute) { 'all-skipped' } else { 'no-tests' }
        Assert-FixtureFailure $name 'No application tests passed.'
    }
    [IO.File]::WriteAllText($test, $originalTest)
    $lock = Join-Path $source 'Tests/packages.lock.json'
    [IO.File]::WriteAllText($lock, [IO.File]::ReadAllText($lock).Replace('net10.0/win-x64','net10.0/linux-x64'))
    Assert-FixtureFailure 'invalid-lock' 'Locked test restore failed.'

    $config.Remove('testProject')
    $namedLock = Join-Path $source 'App/packages.Probe.lock.json'
    Copy-Item -LiteralPath (Join-Path $source 'App/release.lock.json') -Destination $namedLock
    Invoke-FixturePackage 'app-only'
    if (-not (Test-Path -LiteralPath (Join-Path $Work 'app-only/qualified/release.zip'))) { throw 'Missing app-only release.' }
    $metadata = Get-Content -LiteralPath (Join-Path $Work 'app-only/metadata.json') -Raw | ConvertFrom-Json
    if ($metadata.build.dependencyLockSha256 -cne $selectedHash) { throw 'Expected the project-named application lock digest.' }
} finally {
    $global:ClcReleaseFixtureHttp.Dispose()
}
