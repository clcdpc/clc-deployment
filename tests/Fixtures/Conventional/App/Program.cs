using Microsoft.AspNetCore.Builder;

var app = WebApplication.CreateBuilder(args).Build();
app.MapGet("/", Probe.Greeting);
app.Run();

public static class Probe
{
    public static string Greeting() => "Hello from the packaged app";
}
