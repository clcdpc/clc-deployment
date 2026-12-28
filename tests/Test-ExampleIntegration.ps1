param([string] $DotnetPath,[string] $Feed,[string] $Work,[string] $ToolsRoot,[string] $Substitute)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repository=Split-Path $PSScriptRoot
$examples=Join-Path $repository 'docs/examples'
$toolkit=$repository
$revision=git -C $toolkit rev-parse HEAD
$consumer=Join-Path $Work 'consumer'
foreach ($path in '.clc','.github/workflows','src/Example','src/Library','tests/Example.Tests','tests/Integration.Tests') {
    $null=[IO.Directory]::CreateDirectory((Join-Path $consumer $path))
}
function Install-Example($Name,$Destination) {
    $text=[IO.File]::ReadAllText((Join-Path $examples $Name)).Replace(('a'*40),$revision)
    [IO.File]::WriteAllText((Join-Path $consumer $Destination),$text)
}
Install-Example shared-host-commissioning.yml .github/workflows/initialize-deployment.yml
Install-Example shared-verify.yml .github/workflows/verify-deployment.yml
Install-Example shared-conventional-build.yml .github/workflows/release.yml
Install-Example shared-release.json .clc/release.json
& "$PSScriptRoot/Test-ConsumerWorkflows.ps1" -SourceRoot $consumer -ToolsRoot $ToolsRoot -Work $Work
Install-Example Example.csproj src/Example/Example.csproj
Install-Example Program.cs src/Example/Program.cs
$verify="$toolkit/tools/release/Test-ClcApplicationIntegration.ps1"
$common=@{Repository='example-org/example';SourceRoot=$consumer;DotnetPath=$DotnetPath;ToolsRoot=$ToolsRoot}
function Assert-RejectedExample($Name,$Message,$Options=@{}) {
    try { & $verify @common @Options -OutputDirectory (Join-Path $Work $Name) } catch {
        if ($_.Exception.Message -notlike $Message) { throw }
        return
    }
    throw "Consumer verification accepted $Name."
}
$release=Join-Path $consumer '.github/workflows/release.yml'
$correct=[IO.File]::ReadAllText($release)
$project=Join-Path $consumer 'src/Example/Example.csproj'
[IO.File]::WriteAllText($project,[IO.File]::ReadAllText($project).Replace('</Project>', @'
  <ItemGroup><ProjectReference Include="../Library/Library.csproj" /></ItemGroup>
</Project>
'@))
[IO.File]::WriteAllText("$consumer/src/Library/Library.csproj",'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>')
$env:NUGET_PACKAGES=Join-Path $Work 'cache'
Copy-Item "$PSScriptRoot/Fixtures/Conventional/NuGet.Config" $consumer
# Keep the candidate source available during the real locked restores.
& $DotnetPath nuget add source $Feed --name candidate --configfile "$consumer/NuGet.Config"
if ($LASTEXITCODE) { throw 'Cannot configure the isolated feed.' }
foreach ($name in 'Example.Tests','Integration.Tests') {
    $path=Join-Path $consumer "tests/$name/$name.csproj"
    $csproj=[IO.File]::ReadAllText("$PSScriptRoot/Fixtures/Conventional/Tests/Probe.Tests.csproj")
    [IO.File]::WriteAllText($path,$csproj.Replace('../App/Probe.csproj','../../src/Example/Example.csproj'))
    [IO.File]::WriteAllText((Join-Path $consumer "tests/$name/Check.cs"), @'
using System.Reflection;
using Xunit;
public class Integration
{
    [Fact]
    public void IsolatedRelease()
    {
        Assert.DoesNotContain(typeof(Integration).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>(), a => a.Key.StartsWith("Clc."));
        Assert.Contains(typeof(Webhook).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>(), a => a.Key == "Clc.IdentityKind" && a.Value == "Release");
    }
}
'@)
    & $DotnetPath restore $path --use-lock-file --runtime win-x64 --configfile "$consumer/NuGet.Config" -p:Configuration=Release -p:SelfContained=false -p:ClcIdentityKind=Release
    if ($LASTEXITCODE) { throw 'Cannot generate example locks.' }
}
. "$toolkit/tools/Distribution.Common.ps1"
$null=Get-DistGit $consumer @('init','--initial-branch=master')
$null=Get-DistGit $consumer @('add','.clc','.github')
$null=Get-DistGit $consumer @('-c','user.name=Example','-c','user.email=example@example.invalid','-c','commit.gpgsign=false','commit','-m','Fixture identity')
$verification=Join-Path $consumer '.github/workflows/verify-deployment.yml'
$caller=[IO.File]::ReadAllText($verification)
try {
    [IO.File]::WriteAllText($verification,$caller.Replace('  integration:',"  integration:`n    if: github.event_name == 'pull_request'"))
    Assert-RejectedExample 'pr-only-job' "*'if'*workflow_dispatch*" @{Full=$true}
    [IO.File]::WriteAllText($verification,$caller.Replace('[master]','[other]'))
    Assert-RejectedExample 'excluded-master' '*pull_request*master*'
    foreach ($case in 'pr-only-job','excluded-master') {
        if ([IO.Path]::Exists((Join-Path $Work $case))) { throw "Qualification started for $case." }
    }
} finally { [IO.File]::WriteAllText($verification,$caller) }
[IO.File]::WriteAllText($release,$correct.Replace("build.yml@$revision",('build.yml@'+('b'*40))))
Assert-RejectedExample 'wrong-revision' '*workflow pin*'
[IO.File]::WriteAllText($release,$correct.Replace('  package:',"  package:`n    name: Renamed"))
Assert-RejectedExample 'wrong-name' '*producer*'
[IO.File]::WriteAllText($release,$correct.Replace('contents: write','contents: read'))
Assert-RejectedExample 'no-publication' '*permission*'
[IO.File]::WriteAllText($release,$correct)
$libraryLock=Join-Path $consumer 'src/Library/packages.lock.json'
$bytes=[IO.File]::ReadAllBytes($libraryLock)
[IO.File]::Delete($libraryLock)
Assert-RejectedExample 'missing-library' 'Referenced project dependency lock is required.'
[IO.File]::WriteAllBytes($libraryLock,$bytes)
foreach ($example in 'shared-release','shared-multiple','shared-no-tests') {
    Install-Example "$example.json" .clc/release.json
    & $verify @common -OutputDirectory (Join-Path $Work $example) -Full:($example -ceq 'shared-no-tests')
}
foreach ($tag in 'v1.2.3-dev.1','v1.2.3','v1.2.3-beta.1','v1.2.3-rc.1') {
    if (-not [IO.File]::Exists("$Work/shared-no-tests/$tag/qualified/release.zip")) { throw "Full qualification omitted $tag." }
}
Install-Example shared-prequalified-build.yml .github/workflows/release.yml
Install-Example shared-prequalified.json .clc/release.json
$custom=[IO.File]::ReadAllText($release)
[IO.File]::WriteAllText($release,$custom.Replace("ref: $revision",'ref: master'))
Assert-RejectedExample 'mutable-checkout' '*workflow pin*'
try {
    $condition="github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch'"
    [IO.File]::WriteAllText($verification,$caller.Replace('  integration:',"  integration:`n    if: $condition"))
    [IO.File]::WriteAllText($release,$custom.Replace("['v*']","['v*.*.*-dev.*']"))
    & $verify @common -OutputDirectory (Join-Path $Work 'custom-wiring')
    if ([IO.Path]::Exists((Join-Path $Work 'custom-wiring'))) { throw 'Custom wiring triggered a conventional build.' }
} finally {
    [IO.File]::WriteAllText($verification,$caller)
    [IO.File]::WriteAllText($release,$custom)
}
$params=@{QualifiedPublishRoot=(Join-Path $Work 'shared-release/v1.2.3-dev.1/publish');ApplicationEntryPoint='Example.dll'
    Reference='v1.2.3-dev.1';SdkVersion=(& $DotnetPath --version)}
$withoutLock=& $verify @common @params -OutputDirectory (Join-Path $Work 'custom') 6>&1
if (($withoutLock -join ' ') -notlike '*NOT RUN*lock*DLL*revision*') { throw 'Missing custom evidence was not reported.' }
$params.DependencyLockPath='src/Example/packages.lock.json'
& $verify @common @params -OutputDirectory (Join-Path $Work 'locked')
$dll=Join-Path $params.QualifiedPublishRoot 'Clc.Deployment.AspNetCore.dll'
$original=[IO.File]::ReadAllBytes($dll)
try {
    [IO.File]::Copy($Substitute,$dll,$true)
    Assert-RejectedExample 'substitution' '*companion differs*' $params
} finally { [IO.File]::WriteAllBytes($dll,$original) }
$params.ProjectAssetsPath=Join-Path $consumer 'src/Example/obj/project.assets.json'
$evidence=@{entryPoint='Example.dll';lockPath=(Join-Path $consumer $params.DependencyLockPath)
    assets=$params.ProjectAssetsPath;sdkVersion=$params.SdkVersion}
. "$toolkit/tools/release/CompanionVerification.ps1"
. "$toolkit/tools/release/Restore.Common.ps1"
$restore=Read-ClcApplicationRestore $evidence $DotnetPath
try {
    Assert-ClcArchiveDependencies (Join-Path $Work 'locked/v1.2.3-dev.1/qualified/release.zip') $evidence ('b'*40) $restore
    throw 'Companion from another commit passed verification.'
} catch { if ($_.Exception.Message -notlike '*reviewed toolkit revision*') { throw } }
[IO.File]::WriteAllText((Join-Path $params.QualifiedPublishRoot 'application.json'),'{}')
Assert-RejectedExample 'leak' '*operational configuration*' $params

# NuGet uses the project alias in the runtime graph and a normalized framework in the lock.
Install-Example shared-conventional-build.yml .github/workflows/release.yml
Install-Example shared-no-tests.json .clc/release.json
[IO.File]::WriteAllText($project,[IO.File]::ReadAllText($project).Replace('net10.0','net10.0-windows'))
& $DotnetPath restore $project --use-lock-file --force-evaluate --runtime win-x64 -p:Configuration=Release -p:SelfContained=false -p:ClcIdentityKind=Release
if ($LASTEXITCODE) { throw 'Cannot generate the Windows application lock.' }
& $verify @common -OutputDirectory (Join-Path $Work 'windows')
Install-Example shared-prequalified-build.yml .github/workflows/release.yml
Install-Example shared-prequalified.json .clc/release.json
$params.QualifiedPublishRoot=Join-Path $Work 'windows/v1.2.3-dev.1/publish'
& $verify @common @params -OutputDirectory (Join-Path $Work 'windows-custom')
$params.ProjectAssetsPath=Join-Path $Work 'missing.assets.json'
Assert-RejectedExample 'no-assets' '*restore evidence*' $params
$params.ProjectAssetsPath=$evidence.assets
$lock=[IO.File]::ReadAllText($evidence.lockPath)
$assets=[IO.File]::ReadAllText($evidence.assets)
try {
    [IO.File]::WriteAllText($evidence.lockPath,$lock.Replace('net10.0-windows7.0','net10.0'))
    Assert-RejectedExample 'no-framework' '*lock framework*' $params
    [IO.File]::WriteAllText($evidence.lockPath,$lock)
    $broken=$assets | ConvertFrom-Json -AsHashtable
    $broken.project.frameworks['net10.0-windows'].framework='net10.0'
    [IO.File]::WriteAllText($evidence.assets,($broken | ConvertTo-Json -Depth 64))
    Assert-RejectedExample 'different-framework' '*restore framework*' $params
    $broken=$assets | ConvertFrom-Json -AsHashtable
    $broken.targets['net10.0-windows/win-x64'].Remove('Clc.Deployment.AspNetCore/0.1.0-beta.21')
    [IO.File]::WriteAllText($evidence.assets,($broken | ConvertTo-Json -Depth 64))
    Assert-RejectedExample 'no-runtime-companion' '*matching application lock*' $params
} finally {
    [IO.File]::WriteAllText($evidence.assets,$assets)
    [IO.File]::WriteAllText($evidence.lockPath,$lock)
}

# The same exact companion appears in both locks. Only the ordinary graph includes Mock.
$app=[IO.Directory]::CreateDirectory((Join-Path $consumer 'src/Selected')).FullName
$mock=[IO.Directory]::CreateDirectory((Join-Path $consumer 'src/Mock')).FullName
Copy-Item "$consumer/src/Library/Library.csproj" "$mock/Mock.csproj"
Install-Example Program.cs src/Selected/Program.cs
$project=Join-Path $app 'Example.csproj'
[IO.File]::WriteAllText($project,[IO.File]::ReadAllText("$examples/Example.csproj").Replace('</Project>',@'
  <ItemGroup Condition="'$(ClcIdentityKind)' != 'Release'">
    <ProjectReference Include="../Mock/Mock.csproj" />
  </ItemGroup>
</Project>
'@))
$properties=@('-p:RuntimeIdentifier=win-x64','-p:SelfContained=false','-p:UseAppHost=false',
    '-p:Configuration=Release','-p:BaseIntermediateOutputPath=obj/selected/')
& $DotnetPath restore $project --use-lock-file @properties
if ($LASTEXITCODE) { throw 'Cannot generate the ordinary application lock.' }
$properties+=@('-p:ClcIdentityKind=Release','-p:ClcExpectedApplicationId=example','-p:ClcReleaseId=v1-2-3-dev-1',
    "-p:ClcSourceCommit=$(git -C $consumer rev-parse HEAD)",'-p:ClcReleaseTag=v1.2.3-dev.1','-p:ClcTargetId=example-dev')
& $DotnetPath restore $project --use-lock-file --force-evaluate -p:NuGetLockFilePath=release.lock.json @properties
if ($LASTEXITCODE) { throw 'Cannot generate the release application lock.' }
$ordinary=(Get-Content "$app/packages.lock.json" -Raw | ConvertFrom-Json).dependencies.'net10.0'
$selected=(Get-Content "$app/release.lock.json" -Raw | ConvertFrom-Json).dependencies.'net10.0'
if ($ordinary.mock.type -cne 'Project' -or $selected.PSObject.Properties['mock'] -or
    $ordinary.'Clc.Deployment.AspNetCore'.contentHash -cne $selected.'Clc.Deployment.AspNetCore'.contentHash) {
    throw 'Expected an ordinary-only mock and the same packed companion in both graphs.'
}
$params.ProjectAssetsPath='src/Selected/obj/selected/project.assets.json'
foreach ($name in 'release.lock.json','packages.Example.lock.json') {
    $selection=@()
    if ($name -eq 'release.lock.json') { $selection+='-p:NuGetLockFilePath=release.lock.json' }
    else { Copy-Item "$app/release.lock.json" "$app/$name" }
    $digest=(Get-FileHash -LiteralPath "$app/$name").Hash.ToLowerInvariant()
    & $DotnetPath restore $project --locked-mode --force @properties @selection
    if ($LASTEXITCODE) { throw "Locked restore failed for $name." }
    $params.QualifiedPublishRoot=Join-Path $Work "publish-$name"
    & $DotnetPath publish $project --no-restore --output $params.QualifiedPublishRoot -p:RestoreLockedMode=true @properties @selection
    if ($LASTEXITCODE) { throw "Release publish failed for $name." }
    $params.DependencyLockPath='src/Selected/packages.lock.json'
    Assert-RejectedExample "wrong-$name" "*selected application lock*'$name'*" $params
    if (Test-Path "$Work/wrong-$name/$($params.Reference)/qualified/release.zip") { throw 'Contradictory evidence produced an archive.' }
    $params.DependencyLockPath="src/Selected/$name"
    & $verify @common @params -OutputDirectory (Join-Path $Work "selected-$name")
    $zip=[IO.Compression.ZipFile]::OpenRead("$Work/selected-$name/$($params.Reference)/qualified/release.zip")
    try { $manifest=Read-DistJson (Read-DistEntry $zip.GetEntry('manifest.json')) }
    finally { $zip.Dispose() }
    if ($manifest.build.dependencyLockSha256 -cne $digest) { throw "Manifest did not record the selected $name." }
}
Write-Host 'Documented workflows, locks, release routes and custom and Windows packages passed.'
