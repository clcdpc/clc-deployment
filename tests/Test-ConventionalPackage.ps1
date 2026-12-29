param([Parameter(Mandatory)][string] $DotnetPath, [Parameter(Mandatory)][string] $Work)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = Split-Path $PSScriptRoot -Parent
. "$repository/tools/Sdk.Common.ps1"
Assert-ClcSdkVersion (& $DotnetPath --version) $LASTEXITCODE
if (Test-Path -LiteralPath $Work) { throw 'Select a new qualification directory.' }
$env:CLC_PINNED_DOTNET = $DotnetPath
$env:GH_TOKEN = 'fixture-token'
$env:GITHUB_OUTPUT = Join-Path $Work 'outputs.txt'
$toolkit = Join-Path $Work 'toolkit'
$revision = & "$PSScriptRoot/Fixtures/New-ReleaseTestCheckout.ps1" $repository $toolkit -UsePinnedSdk
. "$PSScriptRoot/Fixtures/ReleaseHttp.ps1"
. "$toolkit/tools/Distribution.Common.ps1"
$global:ClcReleaseFixtureHttp = [ClcReleaseTests.RecordingHandler]::new()

$source = Join-Path $Work 'consumer'
$fixture = Join-Path $PSScriptRoot 'Fixtures/Conventional'
foreach ($project in @('App','Tests')) {
    $directory = [IO.Directory]::CreateDirectory((Join-Path $source $project))
    Get-ChildItem -LiteralPath (Join-Path $fixture $project) -File | Copy-Item -Destination $directory.FullName
}
Copy-Item -LiteralPath (Join-Path $fixture 'NuGet.Config') -Destination $source
$config = @{
    contractVersion=4; requiredToolkitContractVersion=4; applicationId='probe'; repository='example/portal'
    integrationBranch='master'; devRuntimeEnvironment='Production'; orchestration=@{sharedRevision=$revision}
    producer=@{workflowPath='.github/workflows/release.yml'; job='package'}
    project='App/Probe.csproj'; testProject='Tests/Probe.Tests.csproj'
}
$configPath = Join-Path $source 'release.json'
$sourceCommit = 'a' * 40
function Invoke-FixturePackage([string] $Name, [hashtable] $QualifiedInputs=@{}) {
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json))
    $privateFixture=$Name -in 'selected-locks','prequalified-custom'
    $env:GITHUB_REPOSITORY=$config.repository
    $env:GITHUB_REPOSITORY_ID='12345'
    $env:CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID=if ($privateFixture) { '12345' }
    $responses=@(
        @{protected=(-not $privateFixture);commit=@{sha=('b'*40)}}
        if ($privateFixture) { @{id=12345;full_name=$config.repository;private=$true;visibility='private'} }
        @{object=@{type='commit';sha=$sourceCommit}}
    )
    foreach ($body in $responses) {
        $global:ClcReleaseFixtureHttp.Enqueue(200, $null, [Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json)))
    }
    $global:ClcReleaseFixtureHttp.Enqueue(404, $null, [byte[]]::new(0))
    & "$toolkit/tools/release/New-ClcApplicationPackage.ps1" -ConfigurationPath $configPath -SourceRoot $source `
        -Reference 'v1.2.3-dev.1' -SourceCommit $sourceCommit -SharedSourceCommit $revision -RunId 123 -RunAttempt 1 `
        -OutputDirectory (Join-Path $Work $Name) @QualifiedInputs | Out-Host
}
function Assert-FixtureFailure([string] $Name, [string] $Message, [hashtable] $QualifiedInputs=@{}) {
    try { Invoke-FixturePackage $Name $QualifiedInputs } catch {
        if ($_.Exception.Message -cne $Message) { throw }
        if (Test-Path -LiteralPath (Join-Path $Work "$Name/qualified/release.zip")) { throw 'A failed build produced a package.' }
        return
    }
    throw "Packaging should have failed at $Name."
}
function Assert-FixtureLock([string] $Name, $ExpectedHash) {
    $metadata = Get-Content -LiteralPath (Join-Path $Work "$Name/metadata.json") -Raw | ConvertFrom-Json
    $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $Work "$Name/qualified/release.zip"))
    try { $manifest = Read-DistJson (Read-DistEntry $zip.GetEntry('manifest.json')) }
    finally { $zip.Dispose() }
    if ($metadata.build.dependencyLockSha256 -cne $ExpectedHash -or $manifest.build.dependencyLockSha256 -cne $ExpectedHash) {
        throw "Incorrect application lock evidence in $Name."
    }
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
    <NuGetLockFilePath>Dependency Locks/release.lock.json</NuGetLockFilePath>
  </PropertyGroup>
</Project>
'@)
    foreach ($project in @('App','Tests')) {
        $directory = [IO.Directory]::CreateDirectory((Join-Path $source "$project/Dependency Locks"))
        $selected = Join-Path $directory.FullName 'release.lock.json'
        $message = if ($project -ceq 'App') { 'Application dependency lock is required.' } else { 'Test project dependency lock is required.' }
        Assert-FixtureFailure "missing-selected-lock-$project" $message
        if ([IO.File]::Exists($selected) -or (Test-Path -LiteralPath (Join-Path $source 'App/obj/project.assets.json'))) {
            throw 'A missing project-selected lock must stop qualification before restore.'
        }
        $default = Join-Path $fixture "$project/packages.lock.json"
        [IO.File]::WriteAllText($selected, [IO.File]::ReadAllText($default) + [Environment]::NewLine)
    }
    $captureLock = Join-Path $toolkit 'tools/release/Get-ClcDependencyLockSha256.ps1'
    $defaultHash = & $captureLock -SourceRoot $source -RelativePath 'App/packages.lock.json'
    $selectedLock = Join-Path $source 'App/Dependency Locks/release.lock.json'
    $selectedHash = (Get-FileHash -LiteralPath $selectedLock).Hash.ToLowerInvariant()
    if ($defaultHash -ceq $selectedHash) { throw 'The custom and default lock fixtures must have different bytes.' }
    Invoke-FixturePackage 'selected-locks'
    Assert-FixtureLock 'selected-locks' $selectedHash
    $qualified = @{QualifiedPublishRoot=(Join-Path $Work 'selected-locks/publish'); SdkVersion=(Get-ClcSdkPin).version}
    Invoke-FixturePackage 'prequalified-custom' ($qualified + @{DependencyLockSha256=$selectedHash})
    Assert-FixtureLock 'prequalified-custom' $selectedHash
    [IO.File]::Delete($props)

    Invoke-FixturePackage 'passing'
    Assert-FixtureLock 'passing' $defaultHash
    $qualified.QualifiedPublishRoot = Join-Path $Work 'passing/publish'
    Invoke-FixturePackage 'prequalified-default' ($qualified + @{DependencyLockSha256=$defaultHash})
    Assert-FixtureLock 'prequalified-default' $defaultHash
    Invoke-FixturePackage 'prequalified-no-evidence' $qualified
    Assert-FixtureLock 'prequalified-no-evidence' $null
    Assert-FixtureFailure 'invalid-evidence' 'Input rejected by the deployment contract.' ($qualified + @{DependencyLockSha256='App/packages.lock.json'})
    foreach ($project in @('App','Tests')) {
        $lock = "$project/packages.lock.json"
        if ((Get-FileHash (Join-Path $source $lock)).Hash -cne (Get-FileHash (Join-Path $fixture $lock)).Hash) {
            throw "Qualification changed $lock."
        }
    }

    # Keep a passing project first. Its TRX must never mask the second project.
    $second=[IO.Directory]::CreateDirectory((Join-Path $source 'Second'))
    Get-ChildItem -LiteralPath "$fixture/Tests" -File | Copy-Item -Destination $second.FullName
    $config.Remove('testProject')
    $config.testProjects=@('Tests/Probe.Tests.csproj','Second/Probe.Tests.csproj')
    Invoke-FixturePackage 'multiple'
    Assert-FixtureLock 'multiple' $defaultHash
    $test = Join-Path $source 'Second/ProbeTests.cs'
    [IO.File]::WriteAllText($test, [IO.File]::ReadAllText($test).Replace('v1-2-3-dev-1','wrong-release'))
    Assert-FixtureFailure 'failing-test' 'Application qualification failed.'

    $originalTest = [IO.File]::ReadAllText((Join-Path $fixture 'Tests/ProbeTests.cs'))
    foreach ($attribute in @('', '[Fact(Skip = "fixture")]')) {
        [IO.File]::WriteAllText($test, $originalTest.Replace('[Fact]', $attribute))
        $name = if ($attribute) { 'all-skipped' } else { 'no-tests' }
        Assert-FixtureFailure $name 'No application tests passed.'
    }
    [IO.File]::WriteAllText($test, $originalTest)
    $lock = Join-Path $source 'Second/packages.lock.json'
    [IO.File]::WriteAllText($lock, [IO.File]::ReadAllText($lock).Replace('net10.0/win-x64','net10.0/linux-x64'))
    Assert-FixtureFailure 'invalid-lock' 'Locked test restore failed.'

    $config.Remove('testProjects')
    [IO.File]::WriteAllText((Join-Path $source 'Directory.Build.targets'), @'
<Project>
  <Target Name="ChangeLock" AfterTargets="Publish">
    <WriteLinesToFile File="$(MSBuildProjectDirectory)/packages.lock.json" Lines="changed" />
  </Target>
</Project>
'@)
    Assert-FixtureFailure 'modified-lock' 'Qualification changed a selected dependency lock.'
    [IO.File]::Delete((Join-Path $source 'Directory.Build.targets'))
    Copy-Item -LiteralPath "$fixture/App/packages.lock.json" -Destination "$source/App/packages.lock.json" -Force
    $namedLock = Join-Path $source 'App/packages.Probe.lock.json'
    Copy-Item -LiteralPath $selectedLock -Destination $namedLock
    $namedHash = & $captureLock -SourceRoot $source -RelativePath 'App/packages.Probe.lock.json'
    $projectPath=Join-Path $source 'App/Probe.csproj'
    [IO.File]::WriteAllText($projectPath,[IO.File]::ReadAllText($projectPath).Replace('</PropertyGroup>', @'
    <AssemblyName Condition="'$(ClcIdentityKind)' == 'Release'">$(MSBuildProjectName).Web</AssemblyName>
  </PropertyGroup>
'@))
    Invoke-FixturePackage 'app-only'
    if (-not [IO.File]::Exists((Join-Path $Work 'app-only/publish/Probe.Web.dll'))) { throw 'Expected the evaluated assembly name.' }
    Assert-FixtureLock 'app-only' $namedHash
    $qualified.QualifiedPublishRoot = Join-Path $Work 'app-only/publish'
    $qualified.ApplicationEntryPoint = 'Probe.Web.dll'
    # Packaging can run after the producer's restore inputs are gone.
    foreach ($name in @('packages.lock.json','packages.Probe.lock.json','Dependency Locks/release.lock.json')) {
        [IO.File]::Delete((Join-Path $source "App/$name"))
    }
    Invoke-FixturePackage 'prequalified-retained' ($qualified + @{DependencyLockSha256=$namedHash})
    Assert-FixtureLock 'prequalified-retained' $namedHash
    Invoke-FixturePackage 'prequalified-no-lock' $qualified
    Assert-FixtureLock 'prequalified-no-lock' $null

    $example = Join-Path $Work 'example'
    $app = [IO.Directory]::CreateDirectory((Join-Path $example 'src/Example')).FullName
    $library = [IO.Directory]::CreateDirectory((Join-Path $example 'src/Library')).FullName
    $exampleTools = [IO.Directory]::CreateDirectory((Join-Path $example 'machinery/tools')).FullName
    Copy-Item -LiteralPath "$toolkit/tools/release" -Destination $exampleTools -Recurse
    Copy-Item -LiteralPath "$toolkit/tools/Distribution.Common.ps1" -Destination $exampleTools
    Copy-Item -LiteralPath "$fixture/NuGet.Config" -Destination $example
    $appProject = [IO.File]::ReadAllText((Join-Path $fixture 'App/Probe.csproj'))
    $appProject = $appProject.Replace('</PropertyGroup>', '<NuGetLockFilePath>qualified.lock.json</NuGetLockFilePath></PropertyGroup>')
    $appProject = $appProject.Replace('</Project>', '<ItemGroup><ProjectReference Include="../Library/Library.csproj" /></ItemGroup></Project>')
    [IO.File]::WriteAllText((Join-Path $app 'Example.csproj'), $appProject)
    [IO.File]::WriteAllText((Join-Path $library 'Library.csproj'), @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup>
  <ItemGroup><PackageReference Include="xunit" Version="2.9.3" /></ItemGroup>
</Project>
'@)
    $workflow = Get-Content -LiteralPath "$repository/docs/examples/shared-prequalified-build.yml" -Raw
    $step = [regex]::Match($workflow, '(?m)^        id: restore\r?\n        shell: pwsh\r?\n        run: \|\r?\n((?: {10}[^\r\n]+\r?\n)+)')
    if (-not $step.Success) { throw 'The example restore step is missing.' }
    $env:CLC_HOSTED_SCRATCH = $Work
    $env:GITHUB_OUTPUT = Join-Path $Work 'example-outputs.txt'
    $env:Path = (Split-Path $DotnetPath) + ';' + $env:Path
    Push-Location $example
    try {
        & $DotnetPath restore src/Example/Example.csproj --use-lock-file --runtime win-x64 -p:Configuration=Release -p:SelfContained=false
        if ($LASTEXITCODE -ne 0) { throw 'Could not generate the example project locks.' }
        $applicationLock = Join-Path $app 'qualified.lock.json'
        $libraryLock = Join-Path $library 'packages.lock.json'
        $applicationHash = (Get-FileHash -LiteralPath $applicationLock).Hash.ToLowerInvariant()
        $libraryHash = (Get-FileHash -LiteralPath $libraryLock).Hash.ToLowerInvariant()
        [IO.File]::WriteAllText((Join-Path $app 'release.lock.json'), [IO.File]::ReadAllText($applicationLock) + [Environment]::NewLine)
        & ([scriptblock]::Create($step.Groups[1].Value))
        $outputs=@(Get-Content -LiteralPath $env:GITHUB_OUTPUT)
        $assets=Join-Path $app 'obj/project.assets.json'
        if ($outputs.Count -ne 3 -or $outputs -cnotcontains "lock_sha256=$applicationHash" -or
            $outputs -cnotcontains 'lock=src/Example/qualified.lock.json' -or
            $outputs -cnotcontains "assets=$assets" -or -not [IO.File]::Exists($assets) -or
            $applicationHash -ceq $libraryHash -or (Get-FileHash -LiteralPath $libraryLock).Hash.ToLowerInvariant() -cne $libraryHash) {
            throw 'The example must record the selected application lock, digest and assets and preserve the referenced project lock.'
        }
        Write-Host 'Prequalified example restored the application and its referenced project with distinct locks.'
    } finally { Pop-Location }
} finally {
    $global:ClcReleaseFixtureHttp.Dispose()
}
