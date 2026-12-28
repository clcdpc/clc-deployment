using System;
using System.Collections.Generic;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Clc.Deployment.Metadata;

[DiagnosticAnalyzer(LanguageNames.CSharp, LanguageNames.VisualBasic)]
public sealed class DeploymentMetadataAnalyzer : DiagnosticAnalyzer
{
    private static readonly DiagnosticDescriptor Conflict = new(
        "CLC001", "Conflicting deployment metadata",
        "Remove manual deployment attribute '{0}' or set ClcGenerateAssemblyMetadata to false",
        "Deployment", DiagnosticSeverity.Error, isEnabledByDefault: true,
        customTags: new[] { WellKnownDiagnosticTags.NotConfigurable, WellKnownDiagnosticTags.CompilationEnd });

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => ImmutableArray.Create(Conflict);

    public override void Initialize(AnalysisContext context)
    {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.Analyze | GeneratedCodeAnalysisFlags.ReportDiagnostics);
        context.RegisterCompilationAction(CheckMetadata);
    }

    private static void CheckMetadata(CompilationAnalysisContext context)
    {
        var type = context.Compilation.GetTypeByMetadataName("System.Reflection.AssemblyMetadataAttribute");
        var seen = new HashSet<string>(StringComparer.Ordinal);
        context.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue("build_property.ClcBindReleaseTarget", out var binding);
        context.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue("build_property.ClcIdentityKind", out var kind);
        var strict = string.Equals(binding, "true", StringComparison.OrdinalIgnoreCase) && kind == "Release";
        foreach (var attribute in context.Compilation.Assembly.GetAttributes())
        {
            if (!SymbolEqualityComparer.Default.Equals(attribute.AttributeClass, type) ||
                attribute.ConstructorArguments.Length != 2 ||
                attribute.ConstructorArguments[0].Value is not string key) { continue; }
            var bound = key is "Clc.ReleaseTag" or "Clc.TargetId";
            if (!bound && key is not ("Clc.ApplicationId" or "Clc.ReleaseId" or "Clc.SourceCommit" or "Clc.IdentityKind")) { continue; }
            if (seen.Add(key) && (!bound || strict)) { continue; }

            var location = attribute.ApplicationSyntaxReference?.GetSyntax(context.CancellationToken).GetLocation();
            context.ReportDiagnostic(Diagnostic.Create(Conflict, location, key));
        }
    }
}
