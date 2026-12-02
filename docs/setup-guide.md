# Setup guide

## 1. Prepare the server and runner

Use a dedicated Windows Server 2022 x64 IIS server for each target. Install IIS, IIS Management Scripts and Tools, and the x64 .NET 10 Hosting Bundle. Use stable PowerShell 7.6.6 or later within the 7.x major version. Run host commands with an enabled elevated local administrator token. Register the dedicated GitHub Actions runner according to the [GitHub setup](github-setup.md), and select a [trusted toolkit revision](installation.md).

## 2. Preview and initialize

Both IIS names default to the application ID. For SSRS Web on its DEV server, run:

~~~powershell
Initialize-ClcDeploymentHost -Operation Preview -ApplicationId ssrs-web -TargetId ssrs-web-dev
Initialize-ClcDeploymentHost -Operation Initialize -ApplicationId ssrs-web -TargetId ssrs-web-dev
~~~

Use `-SiteName` or `-ApplicationPoolName` independently for a new installation that needs a different name. On an initialized host, omitted names reuse the recorded names and explicit names must match.

Review Preview's planned paths and IIS settings. For a blocked Preview, inspect the reported findings and existing resources. Completed initialization returns `InitializedNeedsConfiguration`. A matching repeat returns `AlreadyInitialized`. An incomplete scaffold requires manual inspection. Preserve its evidence and account for every existing resource before deciding how to proceed.

The new site has zero bindings and the pool uses an inert ApplicationPoolIdentity. Both remain stopped and have automatic startup disabled. The initializer sets Integrated pipeline, No Managed Code, x64, one worker, Load User Profile, and disabled overlapping recycling.

## 3. Configure the stopped site and pool

In IIS Manager, configure the pool with the expected specific, distinct nonadministrator service account. Add one or more HTTPS bindings with explicit DNS hostnames and ports. Select a current hostname-matching certificate with a private key in a local machine store for each. Install the server-authentication chain so local machine trust can validate it offline. Use SNI for distinct names sharing an address and port. Each binding needs a reachable HTTPS listener on an address assigned to this server. Readiness connects directly to that address with the binding hostname for HTTP and TLS, even while public DNS points elsewhere.

Set `ASPNETCORE_ENVIRONMENT` or `DOTNET_ENVIRONMENT` to `Production` on the Production target. On the DEV target, match `devRuntimeEnvironment` in the consumer's `.clc/release.json`. The example uses `Production`, as required for the SSRS Web DEV pilot. Applications that use `Staging` on DEV can select it explicitly. Leave the site and pool stopped with both auto-start flags disabled for the first deployment. [Shared workflow routing](shared-release-orchestration.md)

The administrator provides the application dependencies and operational settings. The app root is always under the operating system's ProgramData known folder. Assign the following access to the service account SID. Keep Administrators and SYSTEM as the trusted owners of protected paths.

| Directory | Purpose | Runtime access |
| --- | --- | --- |
| Application | Managed release files | Inherited Read and Execute |
| Config | External `application.json` and app configuration | Read and Execute |
| Keys | Persistent Data Protection key ring | Inherited Modify |
| Logs | Persistent application logs | Inherited Modify |
| Inbox | Temporary package intake, when used | Exclude write access |
| Deployment | Local control and retained attempts | Exclude write access |

Validation evaluates the configured account with its account groups, the pool SID (`IIS APPPOOL\<pool name>`), the configured Batch or Service logon group, and the `IIS_IUSRS` group IIS adds when `manualGroupMembership` is false. Both allows and denies apply to required reads, log and key access, and prohibited writes. Verify that new Application directories inherit read and execute, including beneath existing directories with custom ACLs. New worker-created files and subdirectories in Logs must inherit Modify. Keep write grants on Keys and Logs limited to Administrators, SYSTEM, the runtime account and applicable Creator Owner entries. Keep deployment storage and retained evidence under administrative control. Provision existing Data Protection material and permissions if the application requires it. Keep configuration and credentials on the server. The application owns their format and the readiness response.

On `Keys`, grant the pool account Modify on **this folder, subfolders and files** for the usual setup. Each existing subdirectory must let the worker list, traverse and create files. The worker writes a new key through the handle returned at creation. The inherited file ACL can be read-only when the parent permits Delete subfolders and files for the rename. Delete on the new file also permits the rename.

Existing administrator-provisioned keys need effective Read. Protected files can grant it directly or through a group, and List folder on the parent supplies Read attributes.

Keep write grants on `Deployment\deployment.lock` limited to Administrators and SYSTEM. The elevated account running the toolkit can also own its existing lock file.

If preflight reports `Clc.KeyStoreAccess`, inspect the named location in Advanced Security Settings. Check the owner, Effective Access for the configured pool account, deny entries and the **Applies to** scope on its parent. Correct the specific entry or inheritance scope and rerun host validation. Keep writable trustees limited to Administrators, SYSTEM, the runtime account and applicable Creator Owner entries. Preserve existing key material.

## 4. Validate and deploy

```powershell
$hostInputs = @{
    ApplicationId = 'ssrs-web'
    TargetId = 'ssrs-web-dev'
    ExpectedRuntimeAccount = $expectedServiceAccount
    RuntimeEnvironment = 'Production'
}
Test-ClcDeploymentHost @hostInputs
```

`Test-ClcDeploymentHost` is read-only. Resolve the reported findings until the result is `ReadyForFirstDeployment`. A protected DEV or stable tag pushed by a permitted release actor starts the GitHub workflow, which builds, publishes, verifies and deploys the release unattended. The deployment starts the site and pool for the readiness check and enables automatic startup after readiness succeeds. Subsequent releases use the same workflow.

If a deployment fails, preserve local evidence and follow the [recovery procedure](deployment.md). Use the [IIS verification checklist](iis-verification.md) before operational acceptance.
