# Set up a dedicated IIS deployment target

## Prepare the host

Use Windows Server 2022 x64, stable x64 PowerShell 7.6.6 or later within 7.x, IIS management tools, and the x64 .NET 10 Hosting Bundle. Use a dedicated site, root application, and one-worker pool. Give DEV and Production separate dedicated servers. Enable access for the approved elevated deployment identity, and use a separately managed runtime identity for the pool.

Select an [immutable toolkit revision or a verified distribution](installation.md). For GitHub, configure the target environment, runner and release authorization. [GitHub setup](github-setup.md)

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

For GitHub commissioning, run **Preview** and **Initialize** from protected `master` using the [commissioning workflow](shared-release-orchestration.md#host-commissioning). Fresh initialization requires an unused namespace and site and pool names. If initialization stops partway, preserve the scaffold and original findings. Have the host owner reconcile the resources independently before retrying.

The toolkit creates one native ProgramData root `clc-<application-id>` with `Application`, `Config`, `Keys`, `Logs`, `Inbox`, and `Deployment`. The new pool and any bound site are stopped with automatic startup disabled. Use the [recommended ACLs](contracts.md#runtime-access-policy) when granting or maintaining runtime access.

## Complete application provisioning

Set the pool's approved SpecificUser credentials in IIS Manager or supply a local `PSCredential` to the initializer. Ensure the runtime account has the effective Batch or Service logon right required by IIS. Configure the expected HTTPS hostname and trusted certificate on the site. Give the runtime account access to the application resources it needs.

Supply the consumer's external configuration, normally at `Config\application.json`, and provision its keys and dependencies. Keep persistent resources outside `Application` and `Deployment`. Redirects within `Config`, `Keys`, and `Logs` must resolve to separate local storage. The toolkit checks nested redirects and refuses targets that contain or overlap either managed directory. Use the consumer's instructions for its configuration, secrets and startup prerequisites.

## Adopt an existing host

Select the matching site, pool, native application directory and runtime account. Verify that no deployment or recovery holds the target lock. Preserve the prior deployment evidence and archive the entire obsolete `Deployment` directory outside the managed application root. Keep the application directory and persistent resources in place. Use `-AdoptExisting` with Preview and Initialize to create fresh deployment records. The tool refuses to adopt over existing records and keeps the existing IIS resources and ACLs.

```powershell
Initialize-ClcDeploymentHost -Operation Preview @hostInputs -AdoptExisting
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs -AdoptExisting
```

Pass `SiteName` and `ApplicationPoolName` when the existing names differ from the application ID. For DEVWEB, use the [SSRS Web handoff](shared-release-orchestration.md#ssrs-web-adoption) after publication and consumer review.

## Validate and deploy

Run `Test-ClcDeploymentHost @hostInputs` or dispatch **Validate** from protected `master`. Resolve issues it identifies. Deploy by pushing an authorized tag and follow the [deployment guide](deployment.md) and [IIS acceptance checklist](iis-verification.md). IIS exercises the worker's application configuration, key access, logging, and dependencies at startup and during acceptance.
