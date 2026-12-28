using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.Loader;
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
        Write("wrong-tag", [.. fields, ("Clc.ReleaseTag", "v1.2.4"), ("Clc.TargetId", "probe-production")]);
        Write("wrong-target", [.. fields, ("Clc.ReleaseTag", "v1.2.3"), ("Clc.TargetId", "probe-dev")]);
        Write("missing-target", [.. fields, ("Clc.ReleaseTag", "v1.2.3")]);
        Write("duplicate-tag", [.. fields, ("Clc.ReleaseTag", "v1.2.3"), ("Clc.ReleaseTag", "v1.2.3"), ("Clc.TargetId", "probe-production")]);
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
            if (expectedRelease)
            {
                assembly.SetCustomAttribute(new CustomAttributeBuilder(LookalikeConstructor(), ["Clc.ApplicationId", "probe"]));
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

    // A separate annotation library happens to use the framework attribute's full type name.
    private static ConstructorInfo LookalikeConstructor()
    {
        var library = new PersistedAssemblyBuilder(new AssemblyName("FixtureAnnotations"), typeof(object).Assembly);
        var typeName = typeof(AssemblyMetadataAttribute).FullName!;
        var type = library.DefineDynamicModule("Annotations").DefineType(typeName, TypeAttributes.Public, typeof(Attribute));
        Type[] parameters = [typeof(string), typeof(string)];
        var il = type.DefineConstructor(MethodAttributes.Public, CallingConventions.Standard, parameters).GetILGenerator();
        il.Emit(OpCodes.Ldarg_0);
        il.Emit(OpCodes.Call, typeof(Attribute).GetConstructor(BindingFlags.NonPublic | BindingFlags.Instance, [])!);
        il.Emit(OpCodes.Ret);
        type.CreateType();
        using var bytes = new MemoryStream();
        library.Save(bytes);
        bytes.Position = 0;
        return AssemblyLoadContext.Default.LoadFromStream(bytes).GetType(typeName, true)!.GetConstructor(parameters)!;
    }
}
