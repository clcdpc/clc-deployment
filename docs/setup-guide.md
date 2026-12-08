# Setup guide

## 1. Prepare the server and runner

Use a dedicated Windows Server 2022 x64 IIS server with local IIS configuration for each target. Install IIS, IIS Management Scripts and Tools, and the x64 .NET 10 Hosting Bundle. Install the IIS Application Initialization role service (`Web-AppInit`) if the consumer requests preload or Application Initialization. Run host commands under an elevated local administrator token in stable x64 PowerShell 7.6.6 or later within 7.x. Register the dedicated runner and select a trusted toolkit revision. [GitHub setup](github-setup.md) · [Toolkit acquisition](installation.md) · [Application Initialization role service](https://learn.microsoft.com/en-us/iis/configuration/system.webserver/applicationinitialization/)

## 2. Preview and initialize

### Minimal inputs

Set `CLC_RUNTIME_ACCOUNT` exclusively in the target deployment environment before running **Preview**, **Initialize**, or **Validate**. The workflow stops before calling IIS when this value is blank or missing. Run the consumer commissioning workflow from protected `master`, choose the target and select **Preview**. Use **Initialize** with the same choices after reviewing the plan. The workflow uses `Production` for Production and the consumer's `devRuntimeEnvironment` for DEV. Both IIS names default to the application ID. [Deployment environments](github-setup.md#4-create-deployment-environments) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

For direct administration, supply the environment explicitly. You can omit `ExpectedRuntimeAccount` during direct PowerShell initialization and provision the worker permissions separately. This example uses the SSRS Web DEV settings.

```powershell
$hostInputs = @{
    ApplicationId = 'ssrs-web'
    TargetId = 'ssrs-web-dev'
    ExpectedRuntimeAccount = 'clcdpc\ssrs-web'
    RuntimeEnvironment = 'Production'
    AncmShutdownSeconds = 60
    LockAncmShutdown = $true
}
Initialize-ClcDeploymentHost -Operation Preview @hostInputs
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs
```

Use `-SiteName` or `-ApplicationPoolName` independently for a new installation that needs a different name. On an initialized host, omitted names reuse the recorded names and explicit names must match.

Review Preview's planned resources, account and grants, site policy, binding and certificate choices, and remaining actions. The workflow summary shows each binding's address, port, SNI setting, certificate store and thumbprint. Preview verifies prerequisites without committing changes. A successful Initialize returns `InitializedNeedsConfiguration` after verifying the scaffold and publishing both records. The summary then reports the observed commissioning results and the remaining administrator actions. A matching repeat returns `AlreadyInitialized` and preserves existing operational configuration.

Initialize provisions the grants for a supplied account, pins the requested environment at pool scope, enables site-level Anonymous Authentication using the pool identity, and applies the requested ANCM policy. It sets in-process hosting, Integrated pipeline, No Managed Code, x64, one worker, Load User Profile, profile environment, and disabled overlapping recycling. Both automatic-start flags stay disabled even with AlwaysRunning and preload requested. The pool must report `Stopped` with zero workers. A bound site must report `Stopped`. The narrowly scoped exception for an unbound site's `Unknown` or `Unavailable` state still applies.

### Provision optional inputs in advance

Set the optional binding array in `CLC_HTTPS_BINDINGS` exclusively in the target deployment environment. Use the same settings for Preview and Initialize. Add shared lifecycle, ANCM and authentication settings under `commissioning` in `.clc/release.json`. [Configuration and precedence](contracts.md#consumer-release-configuration-contract-3)

For direct administration, optionally supply `RuntimeCredential` as a local `PSCredential`, one or more existing certificate references, and a reviewed local UTF-8 configuration file. The two example DNS names must be covered by the selected certificate. A binding may choose a different certificate per hostname.

```powershell
$hostInputs.RuntimeCredential = Get-Credential -UserName $hostInputs.ExpectedRuntimeAccount
$hostInputs.HttpsBindings = @(
    @{ hostname = 'reports.example.org'; certificateThumbprint = $installedThumbprint }
    @{ hostname = 'reports-alias.example.org'; certificateThumbprint = $installedThumbprint }
)
$hostInputs.ApplicationConfigurationPath = $reviewedLocalConfigurationPath
Initialize-ClcDeploymentHost -Operation Preview @hostInputs
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs
```

With a local `RuntimeCredential`, Preview verifies the account and IIS encryption support. Initialize tests account logon before creating resources, then uses the native IIS encrypted configuration provider to store the password. The account must already have the Batch or Service logon right required by the pool. For managed service accounts, configure the identity in IIS using the host's approved procedure.

The config source is direct-administrator-only. Preview and Initialize require a UTF-8 JSON object, with an optional BOM, comments and trailing commas. Initialize copies the exact validated bytes into the protected `Config\application.json` after applying destination ACLs. An existing destination fails publication. The workflow exposes no filesystem path or configuration secret input. File contents, passwords and their raw errors stay off the workflow output.

### Investigate a blocked Preview

Workflow failures include `Clc.*` finding codes and sanitized diagnostics from Preview, Initialize and Validate. Run local inspection from a fresh, elevated x64 PowerShell 7 process. Use the [unpublished candidate procedure](installation.md#preview-an-unpublished-candidate) when qualifying a reviewed commit on a pilot host.

| Finding | Local inspection |
| --- | --- |
| `Clc.ExistingResources` | Check the selected site and pool, the application namespace, and any site or child location retained in `applicationHost.config`. Have the IIS administrator reconcile the retained configuration before commissioning. |
| Native ProgramData or IIS configuration | Compare the `ProgramData` environment value with `[Environment]::GetFolderPath('CommonApplicationData')`. Use Advanced Security Settings in Explorer to check effective access for the elevated operator on ProgramData and the native `System32\inetsrv\config\applicationHost.config`. Initialization preflight checks create-directory and IIS configuration write access even during Preview. |
| Native IIS management | Check that `System32\inetsrv\Microsoft.Web.Administration.dll` exists under Windows. Run `fsutil.exe hardlink list (Join-Path ([Environment]::SystemDirectory) 'inetsrv\Microsoft.Web.Administration.dll')` to inspect its links locally. For a loader or ServerManager error, use a fresh elevated x64 process and check IIS Management Scripts and Tools and local IIS events. |
| Hosting runtime | In IIS Manager, inspect the `AspNetCoreModuleV2` global module registration. It must resolve to `IIS\Asp.Net Core Module\V2\aspnetcorev2.dll` under native Program Files. Check its file version and run `& (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'dotnet\dotnet.exe') --list-runtimes` locally for stable `Microsoft.NETCore.App` and `Microsoft.AspNetCore.App` 10.0 versions. |
| `Clc.RuntimeIdentity`, `Clc.RuntimeCredential` | Verify name resolution, distinct nonadministrator identity, Batch or Service logon right, account status, and the approved password. Check WAS and Security events locally. |
| `Clc.IisEnvironment`, `Clc.IisPrerequisite` | Check machine and pool default environment selectors, site ANCM variables and application `web.config`. Check that IIS Application Initialization is installed and enabled where requested. |
| `Clc.HttpsBinding` | Check the exact binding address, hostname, port, SNI and any competing IIS or HTTP.sys registration. Verify the selected local machine certificate, matching SAN, private key, validity and installed server-authentication chain. |
| Unsafe path or file identity | Check the named resource for an unexpected path spelling, volume mapping, reparse point, file type, link count, or named stream. `Get-Item -LiteralPath $path -Stream *` lists stream names for a file. If the reported identity changed between observation and opening, check for concurrent maintenance and retry after it finishes. Preserve deployment records and existing files. |

Windows can maintain multiple NTFS hard links to one system file, such as a System32 path and its WinSxS component-store path. The toolkit accepts those links at the expected native IIS and Hosting Bundle paths. It accepts existing alternate data streams on those resources, the native ProgramData container and unrelated IIS physical paths. It still checks native path identity and rejects explicit stream-qualified paths. The `clc-<application-id>` directory and its contents remain subject to managed-storage checks, including the stream and file hard-link restrictions. Keep system link listings, IIS events, and configuration inspection on the server. [Filesystem policies](contracts.md#filesystem-policies) · [Microsoft Hosting Bundle documentation](https://learn.microsoft.com/en-us/aspnet/core/host-and-deploy/iis/hosting-bundle?view=aspnetcore-10.0)

### Reconcile a failed fresh initialization

Keep the scaffold and local evidence when Initialize fails after creating resources. The toolkit refuses a repeat over a partial or manual installation. Check the reported stage, IIS configuration and HTTP.sys bindings, protected directories, any provisioned `application.json`, and both records. Handle the configuration file as sensitive evidence. In a configured attempt, compare the exact site, pool, bindings, certificate references and grants with Preview. Obtain the host owner's approval to reconcile resources individually and preserve any unverified changes. Keep results on the server.

For the earlier unbound SSRS Web pilot scaffold, use the following read-only inspection in a fresh elevated x64 PowerShell session.

```powershell
$programData = [Environment]::GetFolderPath('CommonApplicationData')
$root = Join-Path $programData 'clc-ssrs-web'
$manual = Join-Path $programData 'clc-ssrs-web.manual'
$appcmd = Join-Path ([Environment]::SystemDirectory) 'inetsrv\appcmd.exe'
& $appcmd list site 'ssrs-web'
& $appcmd list site 'ssrs-web' '/text:serverAutoStart'
& $appcmd list apppool 'ssrs-web'
& $appcmd list apppool 'ssrs-web' '/text:autoStart'
& $appcmd list apppool 'ssrs-web' '/text:processModel.identityType'
& $appcmd list apps '/site.name:ssrs-web'
& $appcmd list apps '/apppool.name:ssrs-web'
& $appcmd list wps '/apppool.name:ssrs-web'
& $appcmd list vdirs '/app.name:ssrs-web/'
& $appcmd list vdirs

$scaffold = Get-Item -LiteralPath $root -Force -ErrorAction Stop
$scaffold | Select-Object FullName, Attributes, CreationTimeUtc
if ($scaffold.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Inspect the scaffold path manually.' }
$children = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop)
$children | Select-Object FullName, Attributes, CreationTimeUtc
foreach ($child in $children) {
    if (-not $child.PSIsContainer -or ($child.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Inspect the unexpected entry manually.' }
    Get-ChildItem -LiteralPath $child.FullName -Force -ErrorAction Stop | Select-Object FullName, Attributes
}
[pscustomobject]@{
    HostRecordPresent = Test-Path -LiteralPath (Join-Path $root 'Deployment\host.json')
    StateRecordPresent = Test-Path -LiteralPath (Join-Path $root 'Deployment\state.json')
    ManualBackupPresent = Test-Path -LiteralPath $manual -PathType Container
}
```

**Remediation requires explicit authorization from the DEVWEB owner.**

1. Suspend the dedicated runner, wait for any active jobs to finish, and exclude concurrent IIS or filesystem changes. Retain the failure result, IIS observations and a local backup of the evidence.
2. Confirm that no managed deployment or completed initialization ever existed there, both records are absent, and the `.manual` backup is intact. Confirm the failed attempt created the exact site and pool. Check for zero bindings and workers, disabled automatic startup, a stopped pool with the initial identity, and one root application and virtual directory pointing to the canonical `clc-ssrs-web\Application`. Verify no other IIS application uses the pool or maps into or over the failed namespace. Confirm the six directories are empty, administratively owned, and free of links and unexpected data, including named streams. If ownership or any of these facts is uncertain, preserve the resources for investigation.
3. In IIS Manager, remove just the verified failed `ssrs-web` site and then its dedicated `ssrs-web` pool. Remove each of the six verified empty directories and then the now-empty `clc-ssrs-web` root. Preserve `clc-ssrs-web.manual` and unrelated IIS configuration. Use the reviewed toolkit revision to run Preview before retrying Initialize. Leave the failed scaffold intact if new evidence appears. The deployment records must come from a successful Initialize.

## 3. Configure the stopped site and pool

Complete the initializer's remaining actions. Keep the site and pool stopped with automatic startup disabled until first deployment. An administrator still owns Windows prerequisites, installation and renewal of the certificate and chain, DNS, the service account and its rights, the reviewed external configuration and its secrets, existing keys and application dependencies. Entra, SQL, SSRS permissions and mail credentials follow the consumer's runbooks.

GitHub initialization leaves a new pool on `ApplicationPoolIdentity` while granting access to the account named in `CLC_RUNTIME_ACCOUNT`. Set the approved specific user once using the sequence below. Use the same procedure after direct initialization when you omit `RuntimeCredential`.

1. In IIS Manager, open **Application Pools** and select the dedicated pool.
2. Open **Advanced Settings**, then select **Identity**.
3. Select **Custom account**, choose **Set**, and enter the approved runtime account and password. The account must match `CLC_RUNTIME_ACCOUNT` for GitHub commissioning or `ExpectedRuntimeAccount` for direct PowerShell.
4. Before running Validate, verify that the account has the effective Windows logon right for the pool. The default IIS `LogonBatch` setting requires **Log on as a batch job**. `LogonService` requires **Log on as a service**. Check the effective domain Group Policy and applicable deny rights for the account and its groups. If the right is missing, grant only the required right through the approved Windows administration procedure. [IIS process model settings](https://learn.microsoft.com/en-us/iis/configuration/system.applicationhost/applicationpools/add/processmodel)

| If this input was omitted | Manual alternative |
| --- | --- |
| `ExpectedRuntimeAccount` in direct PowerShell | Grant the expected worker inherited Read and Execute on Application and Config, Modify on Keys and Logs, and keep the protected paths administratively controlled. Check Effective Access and inheritance. |
| `RuntimeEnvironment` in direct PowerShell | Set one or both of `ASPNETCORE_ENVIRONMENT` and `DOTNET_ENVIRONMENT` on the dedicated pool to the value expected by target routing. Resolve conflicting overrides. |
| `HttpsBindings` | Assign existing trusted LocalMachine certificates to explicit HTTPS hostnames on the stopped site. Enable SNI for names sharing a listener. Use a local address or wildcard. |
| `ApplicationConfigurationPath` | Provision `Config\application.json` locally after verifying its inherited ACL. Supply the consumer's configuration and secrets without putting them in the release or managed Application tree. |
| Optional pool and ANCM settings | Review app-owned hosting and shutdown requirements. Follow the site's effective ANCM policy for [section and attribute locks](deployment.md#routine-deployment). |

Use Advanced Security Settings to resolve `Clc.InsufficientRuntimeAccess` and `Clc.KeyStoreAccess` findings. Check effective grants, deny entries and the parent grant's inheritance scope. `Clc.DeploymentTrustBoundary` identifies writes or ownership that would allow changes to protected resources. [Runtime access contract](contracts.md#runtime-access-policy)

### Existing managed hosts

Use the new toolkit's **Validate** operation with the expected account and environment. It uses the existing records and the revised access policy. Matching Initialize requests remain read-only. Make any desired IIS or ACL changes under the host's approved maintenance procedure, then validate again. The initializer's new options apply when commissioning a fresh namespace.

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

For GitHub, dispatch **Validate** on protected `master` for the same target. Both entry points are read-only and check the configured pool identity and effective resource access. Once HTTPS and the application settings are configured, resolve the findings until the result is `ReadyForFirstDeployment` with a positively stopped site and pool. This result confirms the stopped host configuration. IIS exercises Windows logon with the configured credentials when the first managed deployment starts the worker.

Deployment and recovery require positively verified IIS states at shutdown and readiness. A protected DEV or stable tag pushed by a permitted release actor starts the GitHub workflow, which builds, publishes, verifies and deploys the release unattended. The deployment starts the site and pool for the readiness check and enables automatic startup after readiness succeeds. Subsequent releases use the same workflow.

If a deployment fails, preserve local evidence and follow the [recovery procedure](deployment.md). Use the [IIS verification checklist](iis-verification.md) before operational acceptance.
