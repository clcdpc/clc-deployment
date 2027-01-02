using System;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;

var metadata = Assembly.GetExecutingAssembly().GetCustomAttributes<AssemblyMetadataAttribute>()
    .ToDictionary(attribute => attribute.Key, attribute => attribute.Value, StringComparer.Ordinal);
var applicationId = metadata["Clc.ApplicationId"];
var configurationPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
    "clc-apps", applicationId, "Config", "application.json");

if (args is ["--validate-deployment", "--configuration-path", var path, "--environment", var environment])
{
    var diagnostic = Path.IsPathFullyQualified(configurationPath) && configurationPath.Equals(path, StringComparison.OrdinalIgnoreCase)
        ? Validate(path, environment)
        : "Configuration.WrongPath";
    Console.WriteLine(JsonSerializer.Serialize(new { validationContractVersion = 2, valid = diagnostic is null, diagnostic }));
    return diagnostic is null ? 0 : 1;
}

var app = WebApplication.CreateBuilder(args).Build();
if (applicationId.StartsWith("clc-probe-", StringComparison.Ordinal) &&
    Validate(configurationPath, app.Environment.EnvironmentName) is { } startupError)
{
    throw new InvalidOperationException(startupError);
}
app.MapGet("/", Probe.Greeting);
app.MapGet("/health/ready", (HttpContext context) =>
{
    context.Response.Headers.CacheControl = "no-store";
    return Results.Json(new
    {
        readinessContractVersion = 2,
        status = "ready",
        applicationId,
        releaseId = metadata["Clc.ReleaseId"],
        sourceCommit = metadata["Clc.SourceCommit"],
        runtimeEnvironment = app.Environment.EnvironmentName
    });
});
app.Run();
return 0;

static string Validate(string path, string environment)
{
    using var config = JsonDocument.Parse(File.ReadAllBytes(path));
    return environment == "Production" &&
        config.RootElement.GetProperty("Portal").GetProperty("Diagnostics").GetProperty("ShowDetailsInBrowser").GetBoolean()
        ? "Portal.Diagnostics.ShowDetailsInBrowser.MustBeFalse"
        : null;
}

public static class Probe
{
    public static string Greeting() => "Hello from the packaged app";
}
