# ASP.NET Core companion

Use the published `Clc.Deployment.AspNetCore` package version that matches the toolkit pin. Applications supply compiled release identity and an anonymous local HTTPS readiness response. Application-specific predeployment configuration validation is optional.

## Compiled identity and readiness

Set these assembly metadata values during the qualified build.

| Metadata | Value |
| --- | --- |
| `Clc.ApplicationId` | The configured application ID |
| `Clc.ReleaseId` | The toolkit's canonical release ID derived from the tag |
| `Clc.SourceCommit` | The exact Git commit |
| `Clc.IdentityKind` | `Release` for qualified release builds |

Register the readiness middleware before authentication and redirection. Mark the gate ready after the application's required startup checks succeed.

```csharp
var identity = ClcApplicationIdentity.ReadFromAssembly(typeof(Program).Assembly, "example");
var readiness = new DeploymentReadinessGate();
app.UseClcDeploymentReadiness(identity, app.Environment.EnvironmentName, readiness);
// Complete the application's required startup checks before marking it ready.
readiness.MarkReady();
```

`GET /health/ready` uses `Cache-Control: no-store` and returns the exact application ID, release ID, source commit and runtime environment with `readinessContractVersion: 2`. The companion returns HTTP 200 only for a valid release after the host starts and the gate is ready. It returns 503 while unavailable. Follow the [response schema](../schemas/readiness.schema.json) when implementing the endpoint independently.

## Optional read-only validator

Opt in with `"validateConfiguration": true` in `.clc/release.json`. Before constructing the application host, handle the deployment command and return its exit code.

```csharp
if (ClcDeploymentValidator.TryRun(args, ValidateDeployment, Console.Out, out var exitCode))
{
    return exitCode;
}
```

The callback receives the conventional external configuration path and the requested runtime environment. Return `null` on success or a fixed, nonsecret diagnostic code naming the failed setting or prerequisite, such as `Portal.Diagnostics.ShowDetailsInBrowser.MustBeFalse`. The contract is one small JSON response and a successful exit for valid configuration. The runner bounds execution and captured output. [Validator response schema](../schemas/application-validation.schema.json)

The validator runs elevated from the verified staged DLL. The runner uses a Windows job object to end the helper and its ordinary descendants before deployment continues. Keep the validator read-only and independent of normal application startup. Read and validate the settings needed to report actionable errors. Application startup and the runtime identity own persistent keys, logging, and access to external dependencies.
