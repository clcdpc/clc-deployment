# Set up a dedicated IIS deployment target

## Prepare the host

Use Windows Server 2022 x64, stable x64 PowerShell 7.6.6 or later within 7.x, IIS management tools, and the x64 .NET 10 Hosting Bundle. Install IIS before the Hosting Bundle and repair the bundle if installation order differed. Add Application Initialization when requested by the site's settings. Confirm the native x64 host lists stable 10.0.x releases of Microsoft.NETCore.App and Microsoft.AspNetCore.App with `dotnet --list-runtimes`. Check the AspNetCoreModuleV2 registration and the installed x64 module (file major 20). [Hosting Bundle setup](https://learn.microsoft.com/en-us/aspnet/core/host-and-deploy/iis/hosting-bundle?view=aspnetcore-10.0)

Use a dedicated site, root application, and one-worker pool. Give DEV and Production separate dedicated servers. Enable access for the approved elevated deployment identity, and use a separately managed runtime identity for the pool.

Select an [immutable toolkit revision or a verified distribution](installation.md). For GitHub, follow [application onboarding](github-setup.md#onboard-an-iis-application). Reuse the [server's shared runner](github-setup.md#5-register-deployment-runners). Administrators manage its service account and Windows permissions, target variables, IIS, certificates and ProgramData independently of GitHub policy automation.

Keep other IIS content roots separate from the managed `Application` directory. The overlap check resolves drive paths, local administrative drive shares, and named local SMB shares with optional paths beneath them. It recognizes `localhost`, `127.0.0.1`, literal IP addresses assigned to active local interfaces, the Windows computer name, and the locally configured DNS host name and fully qualified name. Administrators must verify separation for content configured through custom aliases, DFS, or other remote paths.

## Preview and initialize

From the pinned checkout or distribution, import `Clc.Deployment.psd1`. Set the application and target, runtime account, environment, and any explicit HTTPS bindings. For example:

```powershell
$hostInputs = @{
    ApplicationId = 'example'
    TargetId = 'example-dev'
    ExpectedRuntimeAccount = $approvedRuntimeAccount
    RuntimeEnvironment = 'Production'
}
Initialize-ClcDeploymentHost -Operation Preview @hostInputs
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs
```

For GitHub commissioning, dispatch **Preview** from `master` under the [repository protection policy](github-setup.md#private-repository-compatibility) using the [commissioning workflow](shared-release-orchestration.md#host-commissioning). Verify routing and the planned target. For `AlreadyInitialized`, keep the records and [Validate](#validate-and-deploy). Run **Initialize** for a new namespace with unused site and pool names or for [explicit adoption](#adopt-an-existing-host). If initialization stops partway, preserve the scaffold and original findings. Have the host owner reconcile the resources independently before retrying.

The toolkit creates one native ProgramData root `clc-<application-id>` with `Application`, `Config`, `Keys`, `Logs`, `Inbox`, and `Deployment`. The new pool and any bound site are stopped with automatic startup disabled. Verify these states before provisioning. Use the [recommended ACLs](contracts.md#runtime-access-policy) when granting or maintaining runtime access.

## Complete application provisioning

Set the pool's approved SpecificUser credentials in IIS Manager or supply a local `PSCredential` to the initializer. Ensure the runtime account has the effective Batch or Service logon right required by IIS. Configure each HTTPS hostname, port, SNI policy and trusted Local Computer certificate with its private key. Confirm the bound site stays stopped. A fresh commissioning binding array can look like this, using an actual installed certificate thumbprint.

```json
[{"hostname":"portal.example.org","port":443,"sni":true,"certificateThumbprint":"0123456789ABCDEF0123456789ABCDEF01234567"}]
```

Use the environment binding array or replace the entire list for this dispatch. Leave both blank for deferred binding. Give the runtime account access to the application resources it needs.

Supply the consumer's external configuration, normally at `Config\application.json`, and provision its keys and dependencies. Application and database owners manage database provisioning, migrations, external service credentials and runtime grants separately. Keep persistent resources outside `Application` and `Deployment`. Redirects within `Config`, `Keys`, and `Logs` must resolve to separate local storage. The toolkit checks nested redirects and refuses targets that contain or overlap either managed directory. Use the consumer's instructions for its configuration, secrets and startup prerequisites.

## Adopt an existing host

Select the matching site, pool, native application directory and runtime account. Reserve an exclusive maintenance window. Check the Actions queue and local activity, including recovery and the target lock. Resolve any pending cutover first. Only when replacing obsolete records, preserve the prior deployment evidence and manually archive the entire obsolete `Deployment` directory outside the managed application root. Keep the application directory and persistent resources in place. Use `-AdoptExisting` with Preview and Initialize to create fresh deployment records. The tool refuses to adopt over existing records and keeps the existing IIS resources and ACLs.

```powershell
Initialize-ClcDeploymentHost -Operation Preview @hostInputs -AdoptExisting
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs -AdoptExisting
```

Pass `SiteName` and `ApplicationPoolName` when the existing names differ from the application ID. For GitHub, check **Adopt existing** during both Preview and Initialize. Leave the HTTPS override empty. Fresh tuning and environment bindings do not apply to adoption. Review the plan and verify the `Adopted` status and the new host and state records. Leave adoption unchecked and clear overrides for Validate. If the host already has matching managed records, keep them in place and use Validate for routine upgrades.

## Validate and deploy

Run `Test-ClcDeploymentHost @hostInputs` or dispatch **Validate** from `master` under the [repository protection policy](github-setup.md#private-repository-compatibility). Expect `ReadyForFirstDeployment` before a first install or `ReadyForDeployment` on a healthy managed host. Resolve issues it identifies. Deploy by pushing an authorized tag and follow the [deployment guide](deployment.md) and [IIS acceptance checklist](iis-verification.md). IIS exercises the worker's application configuration, key access, logging, and dependencies at startup and during acceptance.
