using Clc.Deployment.AspNetCore;

var builder = WebApplication.CreateBuilder(args);
builder.Services.AddClcDeployment();

var app = builder.Build();
app.UseClcDeploymentReadiness();
app.MapPost("/webhook", Webhook.Receive);

// Complete required application checks here.
app.MarkClcDeploymentReady();
app.Run();

public static class Webhook
{
    public static IResult Receive() => Results.Accepted();
}
