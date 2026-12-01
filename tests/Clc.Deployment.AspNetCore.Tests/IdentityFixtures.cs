using System.Reflection;
using System.Reflection.Emit;
using Clc.Deployment.AspNetCore;

internal static class IdentityFixtures
{
    internal static void Verify(string directory)
    {
        Directory.CreateDirectory(directory);
        const string commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        (string Key, string? Value)[] fields = [
            ("Clc.ApplicationId", "probe"), ("Clc.ReleaseId", "v1-2-3"),
            ("Clc.SourceCommit", commit), ("Clc.IdentityKind", "Release")];

        Write("release", [.. fields, ("Component", "one"), ("Component", new string('x', 300)),
            ("Optional", null), ("clc.ReleaseId", "unrelated")], expectedRelease: true);
        foreach (var field in fields)
        {
            var others = fields.Where(item => item.Key != field.Key).ToArray();
            Write("missing-" + field.Key, others);
            Write("duplicate-" + field.Key, [.. fields, field]);
            Write("conflict-" + field.Key, [.. fields, (field.Key, "different")]);
        }
        Write("development", [.. fields[..3], ("Clc.IdentityKind", "Development")]);
        Write("embedded-null", [fields[0], ("Clc.ReleaseId", "v1-\0" + "2-3"), .. fields[2..]]);
        Write("null-release", [fields[0], ("Clc.ReleaseId", null), .. fields[2..]]);
        Write("synthetic", [fields[0], ("Clc.ReleaseId", "synthetic-local"), .. fields[2..]]);
        Write("invalid-source", [.. fields[..2], ("Clc.SourceCommit", new string('0', 40)), fields[3]]);
        Write("oversize", [fields[0], ("Clc.ReleaseId", new string('a', 257)), .. fields[2..]]);
        Write("malformed", fields, malformed: true);

        void Write(string name, (string Key, string? Value)[] attributes, bool expectedRelease = false, bool malformed = false)
        {
            var assembly = new PersistedAssemblyBuilder(new AssemblyName(name), typeof(object).Assembly);
            assembly.DefineDynamicModule(name);
            var constructor = typeof(AssemblyMetadataAttribute).GetConstructor([typeof(string), typeof(string)])!;
            foreach (var (key, value) in attributes)
            {
                assembly.SetCustomAttribute(new CustomAttributeBuilder(constructor, [key, value]));
            }
            if (malformed) { assembly.SetCustomAttribute(constructor, new byte[] { 0 }); }
            var path = Path.Combine(directory, name + ".dll");
            assembly.Save(path);
            var identity = ClcApplicationIdentity.ReadFromAssembly(Assembly.Load(File.ReadAllBytes(path)), "probe");
            if (identity.IsRelease != expectedRelease)
            {
                throw new InvalidOperationException($"Unexpected companion identity for {name}.");
            }
        }
    }
}
