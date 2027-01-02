# Integrate an ASP.NET Core application

Use a .NET 10 Web SDK project with a direct, exact package reference supported by your [pinned toolkit](shared-release-orchestration.md#upgrade-a-pin). The beta.28 toolkit candidate accepts published `[0.1.0-beta.25]` and `[0.1.0-beta.26]`. Its workflow SHA can differ from the package source commit. With central package management put the bracketed version in `PackageVersion` and keep the direct `PackageReference` in the web project. [Caller files and locks](shared-release-orchestration.md)

## Minimal integration

In the web project, add the application ID and a direct reference. [Complete project](examples/Example.csproj)

```xml
<PropertyGroup>
  <ClcApplicationId>example</ClcApplicationId>
</PropertyGroup>
<ItemGroup>
  <PackageReference Include="Clc.Deployment.AspNetCore" Version="[0.1.0-beta.25]" />
</ItemGroup>
```

Call the extension methods in the application startup assembly. Register readiness before HTTPS redirection, authentication and other middleware that might challenge or set cookies. When using authentication, place the explicit authentication and authorization middleware after readiness. [Complete webhook](examples/Program.cs)

```csharp
using Clc.Deployment.AspNetCore;

var builder = WebApplication.CreateBuilder(args);
builder.Services.AddClcDeployment();
var app = builder.Build();
app.UseClcDeploymentReadiness();
// Configure the application and complete its startup checks.
app.MarkClcDeploymentReady();
app.Run();
```

If a shared startup library registers the services, pass the application assembly to `AddClcDeployment(typeof(Program).Assembly)`. Resolve `DeploymentReadinessGate` for asynchronous startup or to call `MarkUnavailable()` later. The application decides when its checks succeed. The host must also have started, and stopping cancels readiness.

Anonymous `GET /health/ready` returns HTTP 200 for a ready release, otherwise 503, with `Cache-Control: no-store`. The [version 2 response](../schemas/readiness.schema.json) reports the application, release, commit and actual host environment. DEV can use Production or Staging. Stable deployment requires Production. Keep public access for this diagnostic under the site's network policy.

## Build identity

The package supplies SDK assembly metadata through direct NuGet build assets. Set `ClcApplicationId` in the web project. Leave it off the command line. A local Visual Studio build or `dotnet build -c Release` is Synthetic, as are ordinary local publishes. Synthetic identities cannot report ready.

| Metadata | Qualified input |
| --- | --- |
| Clc.ApplicationId | Project value checked against ClcExpectedApplicationId |
| Clc.IdentityKind | Explicit ClcIdentityKind=Release |
| Clc.ReleaseId | Canonical ClcReleaseId from the tag, e.g. v1-2-3-dev-1 |
| Clc.SourceCommit | ClcSourceCommit, the full lowercase nonzero Git SHA |

The conventional producer supplies these properties to restore, build, test and publish. The package checks identity on compilation and uses the SDK assembly info cache for incremental builds. Keep the same properties throughout a custom build. A qualified automatic build rejects a missing application ID, including an empty global override. During compilation the package checks assembly attributes from C# source, generated source and MSBuild `AssemblyAttribute` items. Diagnostic `CLC001` identifies a duplicate deployment field or a manually added binding. Keep compiler analysis enabled for automatic builds.

### Optional strict binding

Set `<ClcBindReleaseTarget>true</ClcBindReleaseTarget>` beside the application ID. For qualified builds, supply the exact tag and derived target as `ClcReleaseTag` and `ClcTargetId`. The conventional builder already does so. A custom producer can use `Get-ClcApplicationTag` and `Get-ClcDeploymentRoute` as in the [custom caller](examples/shared-prequalified-build.yml).

The compiled `Clc.ReleaseTag` and `Clc.TargetId` must agree with the release ID and application. DEV binds to the DEV target, even with the Production runtime. Stable binds to Production. Beta and RC compile with an empty target and registration rejects operational startup. For an operational release, read `app.Services.GetRequiredService<ClcApplicationIdentity>().TargetId`. Never select that target from configuration or hosting environment. Unbound and local identities have no operational target.

### Existing manual metadata

Existing beta.20 pins keep their behavior. To upgrade while retaining manual attributes, set `<ClcGenerateAssemblyMetadata>false</ClcGenerateAssemblyMetadata>`, keep the four fields and the lower-level APIs, and refresh the locks. Preserve the compiled tag and target together if already used. Alternatively remove the manual attributes and their synthetic defaults in the same change that enables automatic metadata. Defining a deployment field twice fails the automatic build even when both values agree. The existing `ReadFromAssembly`, explicit identity/environment/gate middleware overload and validator callback remain available.

## Optional read-only validator

Set `"validateConfiguration": true` only for an application implementing this command. Omission disables it. Publication checks the package Boolean against the protected configuration. Put this code before constructing a builder, logger, configuration bootstrap, key store or any hosted services. In a top-level program returning an exit code, add `return 0;` after `app.Run();`.

```csharp
if (ClcDeploymentValidator.TryRun(args, request =>
{
    if (!File.Exists(request.ConfigurationPath)) { return "ConfigurationFile.Missing"; }
    // Read the file and check application settings for request.RuntimeEnvironment.
    return null;
}, Console.Out, out var exitCode))
{
    return exitCode;
}
```

The runner invokes the verified application DLL with `--validate-deployment --configuration-path <absolute path> --environment <Production|Staging>`. Malformed validator switches exit unsuccessfully before the callback. Return null or a fixed, nonsecret diagnostic code such as `Diagnostics.BrowserDetails.MustBeFalse`. Write nothing else to standard output. [Validation contract 2](../schemas/application-validation.schema.json)

The validator runs elevated before IIS shutdown. The toolkit supplies only `ProgramData`, `SystemRoot` and `WINDIR`. It inherits no runner credentials, search path, application settings or environment selectors. Use `request.RuntimeEnvironment` and the explicit `request.ConfigurationPath`. Bound all reads and keep the callback free of side effects. The runner limits execution and captured output and ends the helper process tree. IIS startup uses the worker's own identity and environment. Verify runtime access, keys, databases and logging there.

Use a published Clc.Configuration version whose `ClcApplication.Standard(applicationId)` resolves `clc-apps` for standard startup. Beta.8 resolves the previous `clc` parent. Provision configuration and keys at the effective path before startup. The legacy string overload retains its flat semantics. Pass resolved application paths to Clc.Logging and configure a separate `Worker` subdirectory for a second conventional writer. Coordinate any application-side override with the [migration runbook](programdata-migration.md). The toolkit ignores overrides for elevated filesystem operations.

For conventional `Clc.Configuration` lookups, `Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData)` should resolve to the same machine directory used for `clc-apps\<application-id>\Config\application.json`. If it is empty or relative, check the toolkit pin first. Beta.23 omitted `ProgramData` during validation. For `Clc.UnsafePath` during ProgramData resolution, check the Windows ProfileList setting and local NTFS storage. Changing the runner's environment cannot override this location.
