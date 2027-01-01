param([string] $DotnetPath,[string] $Feed,[string] $Work,[string] $ToolsRoot,$Companion)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repository=Split-Path $PSScriptRoot
$examples=Join-Path $repository 'docs/examples'
$toolkit=$repository
$candidate=git -C $toolkit rev-parse HEAD
$revision=$Companion.sourceCommit
$version=$Companion.version
$exampleProject=[IO.File]::ReadAllText("$examples/Example.csproj").Replace('[0.1.0-beta.25]',"[$version]")
$consumer=Join-Path $Work 'consumer'
foreach ($path in '.clc','.github/workflows','src/Example/config','src/Shared Library','tests/Example.Tests','tests/Integration.Tests') {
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
[IO.File]::WriteAllText("$consumer/src/Example/Example.csproj",$exampleProject)
Install-Example Program.cs src/Example/Program.cs
$configExample=[Text.Encoding]::UTF8.GetBytes('{"Endpoint":"https://example.invalid/"}')
[IO.File]::WriteAllBytes("$consumer/src/Example/config/example.json",$configExample)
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
$project=Join-Path $consumer 'src/Example/Example.csproj'
[IO.File]::WriteAllText($project,[IO.File]::ReadAllText($project).Replace('</Project>', @'
  <ItemGroup><ProjectReference Include="../Shared Library/Library.csproj" /></ItemGroup>
</Project>
'@))
[IO.File]::WriteAllText("$consumer/src/Shared Library/Library.csproj",'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>')
$env:NUGET_PACKAGES=Join-Path $Work 'cache'
Copy-Item "$PSScriptRoot/Fixtures/Conventional/NuGet.Config" $consumer
# The isolated feed contains the verified, repository-signed package.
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
# Start with committed old pins and matching dependency locks, then change pins only.
. "$toolkit/tools/Distribution.Common.ps1"
function Get-ConsumerInputs {
    Get-ChildItem "$consumer/src","$consumer/tests" -File -Recurse |
        Where-Object FullName -NotMatch '[\\/](obj|bin)[\\/]' | Sort-Object FullName |
        ForEach-Object { "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }
}
function Update-ExamplePin {
    foreach ($file in Get-ChildItem "$consumer/.clc","$consumer/.github/workflows" -File) {
        $text=[IO.File]::ReadAllText($file.FullName)
        if (!$text.Contains($Companion.sourceCommit)) { throw "Missing old pin in $($file.Name)." }
        [IO.File]::WriteAllText($file.FullName,$text.Replace($Companion.sourceCommit,$candidate))
    }
}
$inputs=Get-ConsumerInputs
$appLock=(Get-Content "$consumer/src/Example/packages.lock.json" -Raw | ConvertFrom-Json).dependencies.'net10.0'.'Clc.Deployment.AspNetCore'
if ($appLock.type -cne 'Direct' -or $appLock.requested -cne "[$version, $version]" -or $appLock.contentHash -cne $Companion.nuGetContentHashSha512) {
    throw 'Initial exact companion lock differs from published evidence.'
}
$null=Get-DistGit $consumer @('init','--initial-branch=master')
$null=Get-DistGit $consumer @('add','.clc','.github','src','tests',':!**/obj/**',':!**/bin/**')
$null=Get-DistGit $consumer @('-c','user.name=Example','-c','user.email=example@example.invalid','-c','commit.gpgsign=false','commit','-m','Original pins and locked consumer')
Update-ExamplePin
$revision=$candidate
$null=Get-DistGit $consumer @('add','.clc','.github')
$null=Get-DistGit $consumer @('-c','user.name=Example','-c','user.email=example@example.invalid','-c','commit.gpgsign=false','commit','-m','Fixture identity')
& "$PSScriptRoot/Test-ConsumerWorkflows.ps1" -SourceRoot $consumer -ToolsRoot $ToolsRoot -Work $Work -DotnetPath $DotnetPath
$libraryLock=Join-Path $consumer 'src/Shared Library/packages.lock.json'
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
$revision=$Companion.sourceCommit
Install-Example shared-host-commissioning.yml .github/workflows/initialize-deployment.yml
Install-Example shared-verify.yml .github/workflows/verify-deployment.yml
Install-Example shared-prequalified-build.yml .github/workflows/release.yml
Install-Example shared-prequalified.json .clc/release.json
Update-ExamplePin
$revision=$candidate
$verification=Join-Path $consumer '.github/workflows/verify-deployment.yml'
$caller=[IO.File]::ReadAllText($verification)
$custom=[IO.File]::ReadAllText($release)
[IO.File]::WriteAllText($release,$custom.Replace("ref: $revision",'ref: master'))
Assert-RejectedExample 'mutable-checkout' '*workflow pin*'
try {
    $condition="github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch'"
    [IO.File]::WriteAllText($verification,$caller.Replace('  integration:',"  integration:`n    if: $condition"))
    $filtered=$custom.Replace("['v*']","['v*.*.*-dev.*']").Replace('  package:',"  package:`n    if: startsWith(github.ref, 'refs/tags/v')")
    [IO.File]::WriteAllText($release,$filtered)
    $configPath=Join-Path $consumer '.clc/release.json'
    $configured=Get-Content $configPath -Raw | ConvertFrom-Json -AsHashtable
    $configured.project='src/Example/Example.csproj'
    [IO.File]::WriteAllText($configPath,($configured | ConvertTo-Json))
    & $verify @common -OutputDirectory (Join-Path $Work 'custom-wiring')
    if ([IO.Path]::Exists((Join-Path $Work 'custom-wiring'))) { throw 'Custom wiring triggered a conventional build.' }
} finally {
    Install-Example shared-prequalified.json .clc/release.json
    [IO.File]::WriteAllText($verification,$caller)
    [IO.File]::WriteAllText($release,$custom)
}
$params=@{QualifiedPublishRoot=(Join-Path $Work 'shared-release/v1.2.3-dev.1/publish');ApplicationEntryPoint='Example.dll'
    Reference='v1.2.3-dev.1';SdkVersion=(& $DotnetPath --version)}
Assert-RejectedExample 'custom-missing-lock' '*requires the selected application dependency lock*' $params
Assert-RejectedExample 'traversal' '*canonical*' ($params+@{DependencyLockPath='src/Example/../Example/packages.lock.json'})
if (Test-Path "$Work/traversal/$($params.Reference)/qualified/release.zip") { throw 'A noncanonical lock path produced an archive.' }
$params.DependencyLockPath='src/Example/packages.lock.json'
& $verify @common @params -OutputDirectory (Join-Path $Work 'locked')
foreach ($case in 'shared-release','locked') {
    $zip=[IO.Compression.ZipFile]::OpenRead("$Work/$case/$($params.Reference)/qualified/release.zip")
    try {
        $entry=$zip.GetEntry('application/config/example.json')
        if (-not $entry -or -not [Linq.Enumerable]::SequenceEqual[byte]($configExample,(Read-DistEntry $entry))) {
            throw "$case archive omitted or changed config/example.json."
        }
    } finally { $zip.Dispose() }
}
if (Compare-Object $inputs (Get-ConsumerInputs)) { throw 'Pin-only migration changed application source, references or locks.' }
Write-Host "Pin-only $version upgrade passed with byte-identical consumer inputs and locks."
$dll=Join-Path $params.QualifiedPublishRoot 'Clc.Deployment.AspNetCore.dll'
$original=[IO.File]::ReadAllBytes($dll)
try {
    [IO.File]::Delete($dll)
    Assert-RejectedExample 'missing-companion' '*one companion DLL*' $params
    [IO.File]::Copy((Join-Path $params.QualifiedPublishRoot 'Example.dll'),$dll)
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
    throw 'Wrong toolkit revision passed verification.'
} catch { if ($_.Exception.Message -notlike '*reviewed toolkit revision*') { throw } }

# Mutate one layer of the otherwise matching real restore at a time.
$evidence.lockHash=$restore.lockHash
$archive=Join-Path $Work 'locked/v1.2.3-dev.1/qualified/release.zip'
function Assert-CompanionRejected($Message) {
    try { Assert-ClcArchiveDependencies $archive $evidence $candidate $restore }
    catch { if ($_.Exception.Message -like $Message) { return }; throw }
    throw "Unexpectedly accepted invalid companion evidence ($Message)."
}
$id='Clc.Deployment.AspNetCore'
$request=$restore.framework.requests[$id]
$exact=$request.version
foreach ($bad in '*',"$version", "[$version, )") {
    $request.version=$bad
    Assert-CompanionRejected '*exact companion*'
}
$request.version=$exact
$dependencies=$restore.framework.dependencies
$restore.framework.dependencies=@([pscustomobject]@{Id=$id;Type='Transitive'})
Assert-CompanionRejected '*exact companion*'
$restore.framework.dependencies=$dependencies
$cache=Join-Path $restore.assets.project.restore.packagesPath "clc.deployment.aspnetcore/$version"
foreach ($name in "clc.deployment.aspnetcore.$version.nupkg","lib/net10.0/$id.dll") {
    $path=Join-Path $cache $name
    $bytes=[IO.File]::ReadAllBytes($path)
    try {
        [IO.File]::WriteAllBytes($path,($bytes+[byte]1))
        Assert-CompanionRejected '*Restored companion*'
    } finally { [IO.File]::WriteAllBytes($path,$bytes) }
}
Assert-ClcArchiveDependencies $archive $evidence $candidate $restore
$depsPath=Join-Path $params.QualifiedPublishRoot 'Example.deps.json'
$depsText=[IO.File]::ReadAllText($depsPath)
try {
    [IO.File]::WriteAllText($depsPath,$depsText.Replace($Companion.nuGetContentHashSha512,'invalid'))
    Assert-RejectedExample 'published-hash' '*Published companion dependencies differ*' $params
} finally { [IO.File]::WriteAllText($depsPath,$depsText) }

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
    $broken.targets['net10.0-windows/win-x64'].Remove("Clc.Deployment.AspNetCore/$version")
    [IO.File]::WriteAllText($evidence.assets,($broken | ConvertTo-Json -Depth 64))
    Assert-RejectedExample 'no-runtime-companion' '*matching application lock*' $params
} finally {
    [IO.File]::WriteAllText($evidence.assets,$assets)
    [IO.File]::WriteAllText($evidence.lockPath,$lock)
}

# The same exact companion appears in both locks. Only the ordinary graph includes Mock.
$app=[IO.Directory]::CreateDirectory((Join-Path $consumer 'src/Selected')).FullName
$mock=[IO.Directory]::CreateDirectory((Join-Path $consumer 'src/Mock')).FullName
Copy-Item "$consumer/src/Shared Library/Library.csproj" "$mock/Mock.csproj"
$revision=$Companion.sourceCommit
Install-Example shared-host-commissioning.yml .github/workflows/initialize-deployment.yml
Install-Example shared-verify.yml .github/workflows/verify-deployment.yml
Install-Example shared-prequalified-build.yml .github/workflows/release.yml
Install-Example shared-prequalified.json .clc/release.json
Install-Example Program.cs src/Selected/Program.cs
[IO.File]::WriteAllText("$app/Directory.Packages.props",@"
<Project>
  <PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup>
  <ItemGroup><PackageVersion Include="Clc.Deployment.AspNetCore" Version="[$version]" /></ItemGroup>
</Project>
"@)
$centralProject=$exampleProject.Replace((' Version="['+$version+']"'),'')
$project=Join-Path $app 'Example.csproj'
[IO.File]::WriteAllText($project,$centralProject.Replace('</Project>',@'
  <ItemGroup Condition="'$(ClcIdentityKind)' != 'Release'">
    <ProjectReference Include="../Mock/Mock.csproj" />
  </ItemGroup>
</Project>
'@))
$build=@('-p:RuntimeIdentifier=win-x64','-p:SelfContained=false','-p:UseAppHost=false','-p:Configuration=Release')
$properties=$build+'-p:BaseIntermediateOutputPath=obj/selected/'
& $DotnetPath restore $project --use-lock-file @properties
if ($LASTEXITCODE) { throw 'Cannot generate the ordinary application lock.' }
$identity=@('-p:ClcIdentityKind=Release','-p:ClcExpectedApplicationId=example','-p:ClcReleaseId=v1-2-3-dev-1',
    "-p:ClcSourceCommit=$(git -C $consumer rev-parse HEAD)",'-p:ClcReleaseTag=v1.2.3-dev.1','-p:ClcTargetId=example-dev')
$properties+=$identity
$releaseName='release candidate.lock.json'
& $DotnetPath restore $project --use-lock-file --force-evaluate "-p:NuGetLockFilePath=$releaseName" @properties
if ($LASTEXITCODE) { throw 'Cannot generate the release application lock.' }
$ordinary=(Get-Content "$app/packages.lock.json" -Raw | ConvertFrom-Json).dependencies.'net10.0'
$selected=(Get-Content "$app/$releaseName" -Raw | ConvertFrom-Json).dependencies.'net10.0'
if ($ordinary.mock.type -cne 'Project' -or $selected.PSObject.Properties['mock'] -or
    $ordinary.'Clc.Deployment.AspNetCore'.contentHash -cne $selected.'Clc.Deployment.AspNetCore'.contentHash) {
    throw 'Expected an ordinary-only mock and the same packed companion in both graphs.'
}
$inputs=Get-ConsumerInputs
Update-ExamplePin
$revision=$candidate
$params.ProjectAssetsPath='src/Selected/obj/selected/project.assets.json'
foreach ($name in $releaseName,'packages.Example.lock.json') {
    $selection=@()
    if ($name -eq $releaseName) { $selection+="-p:NuGetLockFilePath=$name" }
    else { Copy-Item "$app/$releaseName" "$app/$name" }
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
    if ($name -ceq $releaseName -and (Compare-Object $inputs (Get-ConsumerInputs))) {
        throw 'Custom pin upgrade changed central package configuration, source or selected locks.'
    }
}

# An ordinary restore can overwrite the selected path without touching the release assets.
$support=[IO.Directory]::CreateDirectory((Join-Path $Work 'support')).FullName
[IO.File]::WriteAllText("$support/Example.Support.csproj",'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>')
foreach ($version in '1.0.0','2.0.0') {
    & $DotnetPath pack "$support/Example.Support.csproj" --output $Feed "-p:Version=$version" "-p:RestoreSources=$Feed"
    if ($LASTEXITCODE) { throw "Cannot pack Example.Support $version." }
}
$app=[IO.Directory]::CreateDirectory((Join-Path $consumer 'src/SharedLock')).FullName
Install-Example Program.cs src/SharedLock/Program.cs
$project=Join-Path $app 'Example.csproj'
[IO.File]::WriteAllText($project,$exampleProject.Replace('</ItemGroup>',@'
    <PackageReference Include="Example.Support" Version="[1.0.0]" Condition="'$(ClcIdentityKind)' != 'Release'" />
    <PackageReference Include="Example.Support" Version="[2.0.0]" Condition="'$(ClcIdentityKind)' == 'Release'" />
  </ItemGroup>
'@))
$lock=Join-Path $app 'packages.lock.json'
$params.DependencyLockPath='src/SharedLock/packages.lock.json'
$params.ProjectAssetsPath=Join-Path $app 'obj/selected/project.assets.json'
$params.QualifiedPublishRoot=Join-Path $Work 'publish-shared-lock'
& $DotnetPath restore $project --source $Feed --use-lock-file @properties
if ($LASTEXITCODE) { throw 'Cannot generate the shared release lock.' }
$digest=(Get-FileHash -LiteralPath $lock).Hash.ToLowerInvariant()
& $DotnetPath restore $project --source $Feed --locked-mode --force @properties
if ($LASTEXITCODE) { throw 'Locked release restore failed.' }
& $DotnetPath publish $project --no-restore --output $params.QualifiedPublishRoot -p:RestoreLockedMode=true @properties
if ($LASTEXITCODE) { throw 'Release publish failed.' }
function Get-ReleaseEvidence {
    $files=@($params.ProjectAssetsPath)+(Get-ChildItem -LiteralPath $params.QualifiedPublishRoot -File -Recurse).FullName
    Get-FileHash -LiteralPath $files | ForEach-Object { "$($_.Path) $($_.Hash)" }
}
$before=Get-ReleaseEvidence
$releaseLock=Get-Content -LiteralPath $lock -Raw
$qualified=($releaseLock | ConvertFrom-Json).dependencies.'net10.0'
& $verify @common @params -DependencyLockSha256 $digest -OutputDirectory (Join-Path $Work 'matching')
$zip=[IO.Compression.ZipFile]::OpenRead("$Work/matching/$($params.Reference)/qualified/release.zip")
try {
    $manifest=Read-DistJson (Read-DistEntry $zip.GetEntry('manifest.json'))
    $published=Read-DistJson (Read-DistEntry $zip.GetEntry('application/Example.deps.json'))
    if ($manifest.build.dependencyLockSha256 -cne $digest -or -not $published.libraries['Example.Support/2.0.0'] -or
        (Get-DistHash (Read-DistEntry $zip.GetEntry('application/Example.Support.dll'))) -ine
        (Get-FileHash "$($params.QualifiedPublishRoot)/Example.Support.dll").Hash) {
        throw 'Expected the release lock digest and qualified Example.Support 2.0.0 payload.'
    }
} finally { $zip.Dispose() }
& $DotnetPath restore $project --source $Feed --use-lock-file --force-evaluate @build -p:BaseIntermediateOutputPath=obj/ordinary/
if ($LASTEXITCODE) { throw 'Cannot regenerate the ordinary lock.' }
$ordinary=(Get-Content -LiteralPath $lock -Raw | ConvertFrom-Json).dependencies.'net10.0'
$assets=Get-Content -LiteralPath $params.ProjectAssetsPath -Raw | ConvertFrom-Json -AsHashtable
if ($qualified.'Example.Support'.resolved -cne '2.0.0' -or $ordinary.'Example.Support'.resolved -cne '1.0.0' -or
    $ordinary.'Clc.Deployment.AspNetCore'.contentHash -cne $qualified.'Clc.Deployment.AspNetCore'.contentHash -or
    -not $assets.targets['net10.0/win-x64']['Example.Support/2.0.0']) {
    throw 'Expected two support versions, one companion and intact release assets.'
}
Assert-RejectedExample 'rewritten' '*application lock*project.assets.json*' $params
$failure=& $DotnetPath restore $project --source $Feed --locked-mode --force @build @identity -p:BaseIntermediateOutputPath=obj/check/ 2>&1
if (-not $LASTEXITCODE -or "$failure" -notmatch 'NU1004.*Example.Support') { throw 'Expected NU1004 for the rewritten application lock.' }
[IO.File]::WriteAllText($lock,$releaseLock.Replace('[2.0.0, 2.0.0]','[1.0.0, 2.0.0]'))
Assert-RejectedExample 'changed-request' '*application lock*project.assets.json*' $params
[IO.File]::WriteAllText($lock,$releaseLock+[Environment]::NewLine)
Assert-RejectedExample 'changed-bytes' '*application lock*SHA-256*' ($params+@{DependencyLockSha256=$digest})
foreach ($case in 'rewritten','changed-request','changed-bytes') {
    if (Test-Path "$Work/$case/$($params.Reference)/qualified/release.zip") { throw "$case produced an archive." }
}
if (Compare-Object $before (Get-ReleaseEvidence)) { throw 'Release assets or published files changed.' }
[IO.File]::WriteAllText($lock,$releaseLock)
Write-Host 'Shared lock matched the release payload. Rejected the ordinary rewrite (NU1004), changed request and changed lock bytes.'
Write-Host 'Documented workflows, locks, release routes and custom and Windows packages passed.'
