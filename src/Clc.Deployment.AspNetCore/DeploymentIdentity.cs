using System.Reflection;
using System.Text.RegularExpressions;

namespace Clc.Deployment.AspNetCore;

/// <summary>Identity compiled into the consuming application assembly.</summary>
public sealed class ClcApplicationIdentity
{
    private const string InvalidReleaseId = "synthetic-invalid";
    private const string InvalidSourceCommit = "0000000000000000000000000000000000000000";
    private static readonly Regex ApplicationIdPattern = new(@"\A[a-z0-9][a-z0-9-]{0,63}\z", RegexOptions.CultureInvariant);
    private static readonly Regex ReleaseIdPattern = new(@"\A[a-z0-9][a-z0-9-]{0,63}\z", RegexOptions.CultureInvariant);
    private static readonly Regex SourceCommitPattern = new(@"\A[a-f0-9]{40}\z", RegexOptions.CultureInvariant);

    private readonly string releaseId;
    private readonly string sourceCommit;

    private ClcApplicationIdentity(string applicationId, string releaseId, string sourceCommit, bool isRelease)
    {
        ApplicationId = applicationId;
        this.releaseId = releaseId;
        this.sourceCommit = sourceCommit;
        IsRelease = isRelease;
    }

    /// <summary>The compiled operational target for a strictly bound release, otherwise null.</summary>
    public string? TargetId { get; private init; }

    internal static ClcApplicationIdentity ReadApplication(Assembly assembly)
    {
        var metadata = ReadMetadata(assembly);
        var id = metadata.GetValueOrDefault("Clc.ApplicationId");
        if (id is null) { throw new InvalidOperationException("Missing or duplicate CLC application identity."); }
        var identity = ReadFromAssembly(assembly, id);
        if (!identity.IsRelease && (metadata.GetValueOrDefault("Clc.IdentityKind") != "Synthetic" ||
            metadata.ContainsKey("Clc.ReleaseTag") || metadata.ContainsKey("Clc.TargetId")))
        {
            throw new InvalidOperationException("Invalid or artifact-only CLC release identity.");
        }
        return identity;
    }

    /// <summary>The expected, application-owned identifier supplied by the consumer.</summary>
    public string ApplicationId { get; }

    /// <summary>True only for a valid release identity in the supplied application assembly.</summary>
    public bool IsRelease { get; }

    /// <summary>Returns a safe placeholder when the compiled identity is invalid.</summary>
    public string ReleaseId => IsRelease ? releaseId : InvalidReleaseId;

    /// <summary>Returns a safe placeholder when the compiled identity is invalid.</summary>
    public string SourceCommit => IsRelease ? sourceCommit : InvalidSourceCommit;

    /// <summary>Reads Clc.* assembly metadata from the supplied consuming application assembly.</summary>
    public static ClcApplicationIdentity ReadFromAssembly(Assembly applicationAssembly, string expectedApplicationId)
    {
        ArgumentNullException.ThrowIfNull(applicationAssembly);
        ArgumentException.ThrowIfNullOrWhiteSpace(expectedApplicationId);
        if (!ApplicationIdPattern.IsMatch(expectedApplicationId))
        {
            throw new ArgumentException("Expected application ID is not a contract identifier.", nameof(expectedApplicationId));
        }

        var metadata = ReadMetadata(applicationAssembly);
        var applicationId = metadata.GetValueOrDefault("Clc.ApplicationId");
        var releaseId = metadata.GetValueOrDefault("Clc.ReleaseId");
        var sourceCommit = metadata.GetValueOrDefault("Clc.SourceCommit");
        var kind = metadata.GetValueOrDefault("Clc.IdentityKind");
        var valid = string.Equals(applicationId, expectedApplicationId, StringComparison.Ordinal) &&
            string.Equals(kind, "Release", StringComparison.Ordinal) &&
            releaseId is not null && ReleaseIdPattern.IsMatch(releaseId) &&
            !releaseId.StartsWith("synthetic-", StringComparison.Ordinal) &&
            sourceCommit is not null && SourceCommitPattern.IsMatch(sourceCommit) &&
            !string.Equals(sourceCommit, InvalidSourceCommit, StringComparison.Ordinal);

        string? target = null;
        if (metadata.ContainsKey("Clc.ReleaseTag") || metadata.ContainsKey("Clc.TargetId"))
        {
            try
            {
                var tag = Contracts.ReleaseTag.Parse(metadata.GetValueOrDefault("Clc.ReleaseTag") ?? "");
                target = tag.Target(expectedApplicationId);
                valid = valid && tag.ReleaseId == releaseId && target.Length is > 0 and <= 64 &&
                    target == metadata.GetValueOrDefault("Clc.TargetId");
            }
            catch (FormatException) { valid = false; }
        }
        return new(expectedApplicationId, releaseId ?? string.Empty, sourceCommit ?? string.Empty, valid)
        {
            TargetId = valid ? target : null
        };
    }

    private static Dictionary<string, string?> ReadMetadata(Assembly assembly)
    {
        try
        {
            var values = assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
                .Where(attribute => attribute.Key is "Clc.ApplicationId" or "Clc.ReleaseId" or "Clc.SourceCommit" or "Clc.IdentityKind" or "Clc.ReleaseTag" or "Clc.TargetId")
                .GroupBy(attribute => attribute.Key, StringComparer.Ordinal);
            var result = new Dictionary<string, string?>(StringComparer.Ordinal);
            foreach (var group in values)
            {
                var entries = group.ToArray();
                result.Add(group.Key, entries.Length == 1 ? entries[0].Value : null);
            }
            return result;
        }
        catch (Exception)
        {
            return new Dictionary<string, string?>(StringComparer.Ordinal);
        }
    }
}
