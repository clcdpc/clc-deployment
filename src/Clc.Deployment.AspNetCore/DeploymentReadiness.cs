using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

namespace Clc.Deployment.AspNetCore;

/// <summary>The application-controlled startup readiness decision.</summary>
public sealed class DeploymentReadinessGate
{
    private int ready;

    public void MarkReady() => Volatile.Write(ref ready, 1);
    public void MarkUnavailable() => Volatile.Write(ref ready, 0);

    internal bool IsReady => Volatile.Read(ref ready) == 1;
}

public static class DeploymentReadinessApplicationBuilderExtensions
{
    /// <summary>Call from the application startup assembly, or pass it explicitly from a helper.</summary>
    [MethodImpl(MethodImplOptions.NoInlining)]
    public static IServiceCollection AddClcDeployment(this IServiceCollection services, Assembly? applicationAssembly = null)
    {
        var identity = ClcApplicationIdentity.ReadApplication(applicationAssembly ?? Assembly.GetCallingAssembly());
        return services.AddSingleton(identity).AddSingleton<DeploymentReadinessGate>();
    }

    public static IApplicationBuilder UseClcDeploymentReadiness(this IApplicationBuilder app)
    {
        var services = app.ApplicationServices;
        return app.UseClcDeploymentReadiness(services.GetRequiredService<ClcApplicationIdentity>(),
            services.GetRequiredService<IHostEnvironment>().EnvironmentName, services.GetRequiredService<DeploymentReadinessGate>());
    }

    public static void MarkClcDeploymentReady(this IApplicationBuilder app) =>
        app.ApplicationServices.GetRequiredService<DeploymentReadinessGate>().MarkReady();

    private sealed record ReadinessResponse(
        [property: JsonPropertyName("readinessContractVersion")] int ReadinessContractVersion,
        [property: JsonPropertyName("status")] string Status,
        [property: JsonPropertyName("applicationId")] string ApplicationId,
        [property: JsonPropertyName("releaseId")] string ReleaseId,
        [property: JsonPropertyName("sourceCommit")] string SourceCommit,
        [property: JsonPropertyName("runtimeEnvironment")] string RuntimeEnvironment);

    /// <summary>Register before authentication. Mark the gate ready after application startup checks.</summary>
    public static IApplicationBuilder UseClcDeploymentReadiness(this IApplicationBuilder app,
        ClcApplicationIdentity identity, string runtimeEnvironment, DeploymentReadinessGate gate)
    {
        ArgumentNullException.ThrowIfNull(identity);
        ArgumentNullException.ThrowIfNull(runtimeEnvironment);
        ArgumentNullException.ThrowIfNull(gate);

        return app.Use(next => async context =>
        {
            if (!HttpMethods.IsGet(context.Request.Method) || context.Request.Path != "/health/ready")
            {
                await next(context);
                return;
            }

            context.Response.Headers.CacheControl = "no-store";
            var lifetime = context.RequestServices.GetRequiredService<IHostApplicationLifetime>();
            var ready = gate.IsReady && identity.IsRelease &&
                runtimeEnvironment is "Production" or "Staging" &&
                (identity.TargetId != identity.ApplicationId + "-production" || runtimeEnvironment == "Production") &&
                lifetime.ApplicationStarted.IsCancellationRequested &&
                !lifetime.ApplicationStopping.IsCancellationRequested;
            var response = new ReadinessResponse(2, ready ? "ready" : "unavailable", identity.ApplicationId,
                identity.ReleaseId, identity.SourceCommit, runtimeEnvironment);

            context.Response.StatusCode = ready ? StatusCodes.Status200OK : StatusCodes.Status503ServiceUnavailable;
            context.Response.ContentType = "application/json; charset=utf-8";
            await JsonSerializer.SerializeAsync(context.Response.Body, response, cancellationToken: context.RequestAborted);
        });
    }
}
