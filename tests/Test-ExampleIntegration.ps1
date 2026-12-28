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
Install-Example shared-prequalified-build.yml .github/workflows/release.yml
Install-Example shared-prequalified.json .clc/release.json
$custom=[IO.File]::ReadAllText($release)
[IO.File]::WriteAllText($release,$custom.Replace("ref: $revision",'ref: master'))
Assert-RejectedExample 'mutable-checkout' '*workflow pin*'
[IO.File]::WriteAllText($release,$custom)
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
try {
    Assert-ClcArchiveDependencies (Join-Path $Work 'locked/v1.2.3-dev.1/qualified/release.zip') $evidence ('b'*40) $DotnetPath
    throw 'Companion from another commit passed verification.'
} catch { if ($_.Exception.Message -notlike '*reviewed toolkit revision*') { throw } }
[IO.File]::WriteAllText((Join-Path $params.QualifiedPublishRoot 'application.json'),'{}')
try { & $verify @common @params -OutputDirectory (Join-Path $Work 'leak') } catch {
    if ($_.Exception.Message -notlike '*operational configuration*') { throw }
    Write-Host 'Documented consumer workflows, locks, release routes and custom package passed.'
    return
}
throw 'Operational configuration reached the package.'
