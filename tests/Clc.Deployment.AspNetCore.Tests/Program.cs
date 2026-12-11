using System.Text.Json;
using Clc.Deployment.AspNetCore;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

var identity = ClcApplicationIdentity.ReadFromAssembly(typeof(Program).Assembly, "companion-tests");
Check(identity.IsRelease && identity.ReleaseId == "companion-tests-001" &&
    identity.SourceCommit == new string('a', 40), "compiled application identity");
Check(!ClcApplicationIdentity.ReadFromAssembly(typeof(ClcDeploymentValidator).Assembly, "companion-tests").IsRelease,
    "companion assembly cannot supply application identity");
if (args.Length == 1) { IdentityFixtures.Verify(args[0]); }

var inputs = new[] { "--validate-deployment", "--configuration-path", @"C:\private\application.json", "--environment", "Production" };
using var output = new StringWriter();
Check(!ClcDeploymentValidator.TryRun([], _ => throw new InvalidOperationException(), output, out _),
    "ordinary startup bypasses optional validation");
Check(ClcDeploymentValidator.TryRun(inputs, request =>
{
    Check(request.ConfigurationPath == inputs[2] && request.RuntimeEnvironment == "Production", "validator inputs");
    return null;
}, output, out var exitCode) && exitCode == 0, "optional validator success");
using (var result = JsonDocument.Parse(output.ToString()))
{
    Check(result.RootElement.GetProperty("valid").GetBoolean(), "validation success response");
    Check(result.RootElement.GetProperty("diagnostic").ValueKind == JsonValueKind.Null, "no diagnostic on success");
}
output.GetStringBuilder().Clear();
Check(ClcDeploymentValidator.TryRun(inputs, _ => "Portal.Diagnostics.ShowDetailsInBrowser.MustBeFalse", output, out exitCode)
    && exitCode == 1 && output.ToString().Contains("Portal.Diagnostics.ShowDetailsInBrowser.MustBeFalse"), "application diagnostic");
output.GetStringBuilder().Clear();
Check(ClcDeploymentValidator.TryRun(inputs, _ => throw new InvalidOperationException("secret=sentinel"), output, out exitCode)
    && exitCode == 1 && !output.ToString().Contains("sentinel"), "validator exception sanitization");

var lifetime = new FixtureLifetime();
using var services = new ServiceCollection().AddSingleton<IHostApplicationLifetime>(lifetime).BuildServiceProvider();
var gate = new DeploymentReadinessGate();
var app = new ApplicationBuilder(services);
app.UseClcDeploymentReadiness(identity, "Production", gate);
app.Run(context => { context.Response.StatusCode = 401; return Task.CompletedTask; });
var request = app.Build();
await VerifyReadiness(503);
lifetime.Started.Cancel();
await VerifyReadiness(503);
gate.MarkReady();
await VerifyReadiness(200);
await VerifyReadiness(401, "/regular");
gate.MarkUnavailable();
await VerifyReadiness(503);
gate.MarkReady();
lifetime.Stopping.Cancel();
await VerifyReadiness(503);
Console.WriteLine("Passed compiled identity, optional validator and readiness assertions.");

async Task VerifyReadiness(int expected, string path = "/health/ready")
{
    var context = new DefaultHttpContext { RequestServices = services };
    context.Request.Method = HttpMethods.Get;
    context.Request.Path = path;
    using var body = new MemoryStream();
    context.Response.Body = body;
    await request(context);
    Check(context.Response.StatusCode == expected, $"expected HTTP {expected} for {path}");
    if (expected != 200) { return; }
    Check(context.Response.Headers.CacheControl == "no-store", "uncached readiness response");
    body.Position = 0;
    using var result = await JsonDocument.ParseAsync(body);
    var value = result.RootElement;
    Check(value.EnumerateObject().Count() == 6 && value.GetProperty("readinessContractVersion").GetInt32() == 2 &&
        value.GetProperty("applicationId").GetString() == identity.ApplicationId &&
        value.GetProperty("releaseId").GetString() == identity.ReleaseId &&
        value.GetProperty("sourceCommit").GetString() == identity.SourceCommit &&
        value.GetProperty("runtimeEnvironment").GetString() == "Production" &&
        value.GetProperty("status").GetString() == "ready", "exact readiness version and identity");
}

static void Check(bool condition, string message)
{
    if (!condition) { throw new InvalidOperationException(message); }
}

sealed class FixtureLifetime : IHostApplicationLifetime
{
    public CancellationTokenSource Started { get; } = new();
    public CancellationTokenSource Stopping { get; } = new();
    public CancellationToken ApplicationStarted => Started.Token;
    public CancellationToken ApplicationStopping => Stopping.Token;
    public CancellationToken ApplicationStopped => default;
    public void StopApplication() => Stopping.Cancel();
}
