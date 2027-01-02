param([string] $DotnetPath,[string] $Feed,[string] $Work,[string] $Version)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../tools/release/Workflow.Common.ps1"
$env:NUGET_PACKAGES=Join-Path $Work 'packages'
$project=Join-Path $Work 'App/App.csproj'
$null=[IO.Directory]::CreateDirectory((Split-Path $project))
$null=[IO.Directory]::CreateDirectory((Join-Path $Work 'Lib'))
[IO.File]::WriteAllText((Join-Path $Work 'Lib/Lib.csproj'),'<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>')
[IO.File]::WriteAllText($project, @'
<Project Sdk="Microsoft.NET.Sdk.Web">
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <ClcApplicationId>webhook</ClcApplicationId>
    <ClcBindReleaseTarget>true</ClcBindReleaseTarget>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="../Lib/Lib.csproj" />
    <PackageReference Include="Clc.Deployment.AspNetCore" Version="[VERSION]" />
  </ItemGroup>
</Project>
'@.Replace('VERSION',$Version))
[IO.File]::WriteAllText((Join-Path $Work 'App/Program.cs'), @'
using Clc.Deployment.AspNetCore;
if (ClcDeploymentValidator.TryRun(args, request =>
{
    var data = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData);
    if (!Path.IsPathFullyQualified(data) || Environment.GetEnvironmentVariable("ProgramData") is null)
    {
        return "ProgramData.Unavailable";
    }
    var expected = Path.Combine(data, "clc-apps", "webhook", "Config", "application.json");
    if (!expected.Equals(request.ConfigurationPath, StringComparison.OrdinalIgnoreCase)) { return "Configuration.WrongPath"; }
    var windows = Path.GetDirectoryName(Environment.SystemDirectory);
    if (Environment.GetEnvironmentVariable("ProgramData") != data ||
        Environment.GetEnvironmentVariable("SystemRoot") != windows || Environment.GetEnvironmentVariable("WINDIR") != windows ||
        Environment.GetEnvironmentVariables().Count != 3) { return "Environment.Unexpected"; }
    // The machine-root probe never opens a real application file.
    if (request.RuntimeEnvironment == "Staging") { return null; }
    using var config = System.Text.Json.JsonDocument.Parse(File.ReadAllBytes(request.ConfigurationPath));
    return config.RootElement.GetProperty("allowed").GetBoolean() ? null : "Configuration.Disabled";
}, Console.Out, out var exitCode))
{
    Environment.ExitCode = exitCode;
    return;
}
var builder = WebApplication.CreateBuilder(args);
builder.Services.AddClcDeployment();
var app = builder.Build();
app.UseClcDeploymentReadiness();
app.MapPost("/webhook", () => Results.Accepted());
app.MarkClcDeploymentReady();
Console.WriteLine("target=" + app.Services.GetRequiredService<ClcApplicationIdentity>().TargetId);
'@)
$publish=Join-Path $Work 'out'
function Publish-Fixture([string[]] $Properties,[switch] $Invalid) {
    $log=& $DotnetPath publish $project -c Release --no-restore -o $publish @Properties 2>&1
    if ($Invalid) {
        if ($LASTEXITCODE -eq 0 -or ($log -join ' ') -notmatch 'error .*CLC') { throw "Expected a CLC build error for $Properties. $log" }
    } elseif ($LASTEXITCODE) { throw "Consumer publish failed. $log" }
}
& $DotnetPath restore $project --source $Feed --use-lock-file
if ($LASTEXITCODE) { throw 'Isolated restore failed.' }
Publish-Fixture
$entry=Join-Path $publish 'App.dll'
& "$PSScriptRoot/Test-ValidationEnvironment.ps1" -DotnetPath $DotnetPath -Stage $publish -Work $Work
$local=Get-ClcEmbeddedMetadata $entry
if ($local['Clc.IdentityKind'] -cne 'Synthetic' -or $local['Clc.ApplicationId'] -cne 'webhook') { throw 'Ordinary Release build acquired deployment identity.' }
$release=@('-p:ClcIdentityKind=Release','-p:ClcExpectedApplicationId=webhook')
foreach ($case in @(
    @{tag='v2.0.0-dev.2';target='webhook-dev';letter='a'}
    @{tag='v2.0.0';target='webhook-production';letter='b'}
    @{tag='v2.0.0-beta.1';target='';letter='c'}
    @{tag='v2.0.0-rc.1';target='';letter='d'}
)) {
    $identity=Get-ClcApplicationTag $case.tag
    $commit=$case.letter*40
    $props=$release+@("-p:ClcReleaseId=$($identity.releaseId)","-p:ClcReleaseTag=$($case.tag)","-p:ClcSourceCommit=$commit","-p:ClcTargetId=$($case.target)")
    Publish-Fixture $props
    $metadata=Get-ClcEmbeddedMetadata $entry
    Assert-ClcCompiledApplicationIdentity $metadata webhook $identity.releaseId $commit
    if ((Get-ClcEmbeddedMetadata (Join-Path $publish 'Lib.dll')).Count) { throw 'Library acquired application metadata.' }
    if ($metadata['Clc.ReleaseTag'] -cne $case.tag -or $metadata['Clc.TargetId'] -cne $case.target) { throw 'Missing compiled binding.' }
    $output=& $DotnetPath $entry --environment Production 2>&1
    if ($case.target) {
        if ($LASTEXITCODE -or $output -cnotcontains "target=$($case.target)") { throw "Wrong compiled target. $output" }
    } elseif ($LASTEXITCODE -eq 0 -or ($output -join ' ') -notmatch 'artifact-only') { throw 'Artifact-only app selected a target.' }
}
# With strict binding off, qualified inputs must still activate automatic validation.
$unbound=$props+'-p:ClcBindReleaseTarget=false'
Publish-Fixture $unbound
$ordinary=Get-ClcEmbeddedMetadata $entry
Assert-ClcCompiledApplicationIdentity $ordinary webhook $identity.releaseId $commit
if ($ordinary.Count -ne 4) { throw 'Unbound release acquired a target.' }
Publish-Fixture ($unbound+'-p:ClcApplicationId=') -Invalid
$source=Join-Path $Work 'App/Manual.cs'
foreach ($attribute in @(
    '[assembly: System.Reflection.AssemblyMetadata("Clc.ApplicationId", "other")]'
    'using M = System.Reflection.AssemblyMetadataAttribute; [assembly: M("Clc.ApplicationId", "webhook")]'
    '[assembly: System.Reflection.AssemblyMetadata("Clc.TargetId", "webhook-production")]'
)) {
    [IO.File]::WriteAllText($source,$attribute)
    Publish-Fixture $unbound -Invalid
}
[IO.File]::WriteAllText($source,'[assembly: System.Reflection.AssemblyMetadata("Consumer.Feature", "enabled")]')
Publish-Fixture $unbound
$automatic=[IO.File]::ReadAllText($project)
[IO.File]::WriteAllText($project,$automatic.Replace('<ItemGroup>', @'
  <ItemGroup>
    <AssemblyAttribute Include="System.Reflection.AssemblyMetadataAttribute">
      <_Parameter1>Clc.IdentityKind</_Parameter1>
      <_Parameter2>Synthetic</_Parameter2>
    </AssemblyAttribute>
'@))
Publish-Fixture $unbound -Invalid
[IO.File]::WriteAllText($project,$automatic)
foreach ($bad in @('-p:ClcApplicationId=other','-p:ClcExpectedApplicationId=other','-p:ClcIdentityKind=release',
    '-p:ClcReleaseTag=v2.0.0-rc.9999','-p:ClcReleaseId=v1-0-0','-p:ClcTargetId=webhook-dev',
    '-p:ClcReleaseTag=','-p:ClcSourceCommit=invalid',('-p:ClcSourceCommit='+('0'*40)))) {
    Publish-Fixture ($props+$bad) -Invalid
}
Publish-Fixture $release -Invalid
Publish-Fixture @('-p:ClcReleaseId=v1-0-0') -Invalid
Publish-Fixture
if ((Get-ClcEmbeddedMetadata $entry)['Clc.IdentityKind'] -cne 'Synthetic') { throw 'Release metadata persisted in a local build.' }
[IO.File]::WriteAllText($project,[IO.File]::ReadAllText($project).Replace('<ItemGroup>','<ItemGroup><AssemblyMetadata Include="Clc.ApplicationId" Value="webhook" />'))
Publish-Fixture @() -Invalid
# A beta.20 consumer can keep its own four attributes on the new package.
$manual=[IO.File]::ReadAllText($project).Replace('<ClcBindReleaseTarget>true</ClcBindReleaseTarget>', '<ClcGenerateAssemblyMetadata>false</ClcGenerateAssemblyMetadata>')
[IO.File]::WriteAllText($project,$manual.Replace('</ItemGroup>', @'
    <AssemblyMetadata Include="Clc.IdentityKind" Value="Release" />
    <AssemblyMetadata Include="Clc.ReleaseId" Value="$(ClcReleaseId)" />
    <AssemblyMetadata Include="Clc.SourceCommit" Value="$(ClcSourceCommit)" />
  </ItemGroup>
'@))
Publish-Fixture @('-p:ClcApplicationId=webhook','-p:ClcReleaseId=v1-0-0',"-p:ClcSourceCommit=$commit")
$manualIdentity=Get-ClcEmbeddedMetadata $entry
Assert-ClcCompiledApplicationIdentity $manualIdentity webhook v1-0-0 $commit
if ($manualIdentity.Count -ne 4) { throw 'Automatic metadata changed the manual consumer.' }
Write-Host 'Packed local, repeated strict releases, manual consumer, library isolation and conflicting identity tests passed.'
