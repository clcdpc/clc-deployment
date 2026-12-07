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

Review Preview's planned paths and IIS settings. For a blocked Preview, inspect the reported findings and existing resources. `Clc.ExistingResources` protects a partial scaffold or previous manual installation without a matching completed record. The toolkit requires manual inspection of those resources before commissioning. Completed initialization returns `InitializedNeedsConfiguration`. A matching repeat returns `AlreadyInitialized`.

The new site has zero bindings and the pool uses an inert `ApplicationPoolIdentity`. Initialization leaves both automatic-start flags disabled. It verifies the dedicated pool is stopped and has zero workers. IIS can report an unbound site as `Unknown` or have no runtime object for it. Initialize accepts this only after verifying the committed site, its single root application and virtual directory, the canonical Application path, and the dedicated pool settings. The initializer sets Integrated pipeline, No Managed Code, x64, one worker, Load User Profile, and disabled overlapping recycling.

### Investigate a blocked Preview

Preview reports the `Clc.*` finding code and a short diagnostic. Workflow summaries can include those fields. Run local inspection from a fresh, elevated x64 PowerShell 7 process. Use the [unpublished candidate procedure](installation.md#preview-an-unpublished-candidate) when qualifying a reviewed commit on a pilot host.

| Finding | Local inspection |
| --- | --- |
| Native ProgramData or IIS configuration | Compare the `ProgramData` environment value with `[Environment]::GetFolderPath('CommonApplicationData')`. Use Advanced Security Settings in Explorer to check effective access for the elevated operator on ProgramData and the native `System32\inetsrv\config\applicationHost.config`. Initialization preflight checks create-directory and IIS configuration write access even during Preview. |
| Native IIS management | Check that `System32\inetsrv\Microsoft.Web.Administration.dll` exists under Windows. Run `fsutil.exe hardlink list (Join-Path ([Environment]::SystemDirectory) 'inetsrv\Microsoft.Web.Administration.dll')` to inspect its links locally. For a loader or ServerManager error, use a fresh elevated x64 process and check IIS Management Scripts and Tools and local IIS events. |
| Hosting runtime | In IIS Manager, inspect the `AspNetCoreModuleV2` global module registration. It must resolve to `IIS\Asp.Net Core Module\V2\aspnetcorev2.dll` under native Program Files. Check its file version and run `& (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'dotnet\dotnet.exe') --list-runtimes` locally for stable `Microsoft.NETCore.App` and `Microsoft.AspNetCore.App` 10.0 versions. |
| Unsafe path or file identity | Check the named resource for an unexpected path spelling, volume mapping, reparse point, file type, link count, or named stream. `Get-Item -LiteralPath $path -Stream *` lists stream names for a file. If the reported identity changed between observation and opening, check for concurrent maintenance and retry after it finishes. Preserve deployment records and existing files. |

Windows can maintain multiple NTFS hard links to one system file, such as a System32 path and its WinSxS component-store path. The toolkit accepts those links at the expected native IIS and Hosting Bundle paths. It accepts existing alternate data streams on those resources, the native ProgramData container and unrelated IIS physical paths. It still checks native path identity and rejects explicit stream-qualified paths. The `clc-<application-id>` directory and its contents remain subject to managed-storage checks, including the stream and file hard-link restrictions. Keep system link listings, IIS events, and configuration inspection on the server. [Filesystem policies](contracts.md#filesystem-policies) · [Microsoft Hosting Bundle documentation](https://learn.microsoft.com/en-us/aspnet/core/host-and-deploy/iis/hosting-bundle?view=aspnetcore-10.0)

### Reconcile a failed fresh initialization

Keep the scaffold and local evidence when Initialize fails after creating resources. The toolkit refuses a repeat over a partial or manual installation. On DEVWEB, use a fresh elevated x64 PowerShell session to inspect the failed SSRS Web namespace. Keep the output on the server.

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

`Test-ClcDeploymentHost` is read-only. Once HTTPS and the application settings are configured, resolve the findings until the result is `ReadyForFirstDeployment` with a positively stopped site and pool. Deployment and recovery require positively verified IIS states at shutdown and readiness. A protected DEV or stable tag pushed by a permitted release actor starts the GitHub workflow, which builds, publishes, verifies and deploys the release unattended. The deployment starts the site and pool for the readiness check and enables automatic startup after readiness succeeds. Subsequent releases use the same workflow.

If a deployment fails, preserve local evidence and follow the [recovery procedure](deployment.md). Use the [IIS verification checklist](iis-verification.md) before operational acceptance.
