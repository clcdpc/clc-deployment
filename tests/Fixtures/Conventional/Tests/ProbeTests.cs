using System.Linq;
using System.Reflection;
using Xunit;

public class ProbeTests
{
    [Fact]
    public void ReferencedApplicationCarriesTheQualifiedRelease()
    {
        Assert.Equal("Hello from the packaged app", Probe.Greeting());
        var attributes = typeof(Probe).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>();
        Assert.DoesNotContain(typeof(ProbeTests).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>(), a => a.Key.StartsWith("Clc."));
        Assert.Equal("v1-2-3-dev-1", attributes.Single(attribute => attribute.Key == "Clc.ReleaseId").Value);
    }
}
