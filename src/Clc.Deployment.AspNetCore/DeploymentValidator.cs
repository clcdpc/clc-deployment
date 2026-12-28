using System.Text.Json;
using System.Text.RegularExpressions;

namespace Clc.Deployment.AspNetCore;

/// <summary>Inputs for read-only application validation before ASP.NET Core host construction.</summary>
public sealed record DeploymentValidationRequest(string ConfigurationPath, string RuntimeEnvironment);

public static class ClcDeploymentValidator
{
    private static readonly Regex DiagnosticCode = new(@"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z", RegexOptions.CultureInvariant);

    /// <summary>
    /// Handles the optional validation command. Return null for success or an application-defined,
    /// nonsecret diagnostic code. Call before creating the application host.
    /// </summary>
    public static bool TryRun(string[] args, Func<DeploymentValidationRequest, string?> validate, TextWriter output, out int exitCode)
    {
        exitCode = 0;
        if (!args.Any(argument => argument.StartsWith("--validate-deployment", StringComparison.OrdinalIgnoreCase)))
        {
            return false;
        }

        string? diagnostic = "InvalidValidationArguments";
        if (args is ["--validate-deployment", "--configuration-path", var path, "--environment", var environment] &&
            Path.IsPathFullyQualified(path) && environment is "Production" or "Staging")
        {
            try
            {
                diagnostic = validate(new(path, environment));
                if (diagnostic is not null && !DiagnosticCode.IsMatch(diagnostic))
                {
                    diagnostic = "InvalidValidationDiagnostic";
                }
            }
            catch (Exception)
            {
                diagnostic = "UnexpectedValidationFailure";
            }
        }

        var valid = diagnostic is null;
        output.WriteLine(JsonSerializer.Serialize(new { validationContractVersion = 2, valid, diagnostic }));
        exitCode = valid ? 0 : 1;
        return true;
    }
}
