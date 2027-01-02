# Set up a dedicated IIS deployment target

## Prepare the host

Use this revision for new standard hosts and completed [flat-to-standard migrations](programdata-migration.md). Reserve lowercase `clc-apps` for independent application directories. Verify that no other IIS site serves the shared parent. Never initialize a second root to upgrade an existing flat or nested host. Leave the previous `CLC` directory alone. Verify the consumer resolves `clc-apps` before commissioning.

Use Windows Server 2022 x64, stable x64 PowerShell 7.6.6 or later within 7.x, IIS management tools, and the x64 .NET 10 Hosting Bundle. Install IIS before the Hosting Bundle and repair the bundle if installation order differed. Add Application Initialization when requested by the site's settings. Confirm the native x64 host lists stable 10.0.x releases of Microsoft.NETCore.App and Microsoft.AspNetCore.App with `dotnet --list-runtimes`. Check the AspNetCoreModuleV2 registration and the installed x64 module (file major 20). [Hosting Bundle setup](https://learn.microsoft.com/en-us/aspnet/core/host-and-deploy/iis/hosting-bundle?view=aspnetcore-10.0)

Use a dedicated site, root application, and one-worker pool. Give DEV and Production separate dedicated servers. Enable access for the approved elevated deployment identity, and use a separately managed runtime identity for the pool.

Use a trusted, administrator-managed host. Review [filesystem permissions](contracts.md#runtime-access-policy), especially inherited write access on the shared parent. Restrict untrusted writers to protect siblings and deployment records. Existing ownership, inheritance and additional grants are supported. When initializing a new application under an existing parent, the only permission addition is missing traversal and metadata access for the selected runtime account on that parent alone.

Select an [immutable toolkit revision or a verified distribution](installation.md). For GitHub, follow [application onboarding](github-setup.md#onboard-an-iis-application). For a [toolkit-only upgrade](shared-release-orchestration.md#upgrade-a-pin) within the same layout, keep supported application dependencies and existing managed host records, then run Validate. Reuse the [server's shared runner](github-setup.md#5-register-deployment-runners). Administrators manage its service account and Windows permissions, target variables, IIS, certificates and ProgramData independently of GitHub policy automation.

Keep other IIS content roots separate from the managed `Application` directory. The overlap check resolves drive paths, local administrative drive shares, and named local SMB shares with optional paths beneath them. It recognizes `localhost`, `127.0.0.1`, literal IP addresses assigned to active local interfaces, the Windows computer name, and the locally configured DNS host name and fully qualified name. Administrators must verify separation for content configured through custom aliases, DFS, or other remote paths.

## Choose HTTPS settings

Set the variables independently in each approved GitHub deployment environment. For example, `example-dev` could use the following values.

```text
CLC_RUNTIME_ACCOUNT=EXAMPLE\portal-worker
CLC_HOSTNAME=portal.example.org
```

| Settings | Behavior |
| --- | --- |
| Neither variable for HTTPS | Initialize an unbound site and configure HTTPS separately. Existing deployments retain normal local binding discovery. |
| `CLC_HOSTNAME` | Create HTTP `*:80:<hostname>` and SNI HTTPS `*:443:<hostname>`. Select from Local Computer Personal (`LocalMachine\My`) or defer certificate assignment. |
| `CLC_HTTPS_BINDINGS` | Provide explicit fresh-site bindings, including thumbprints, alternate stores, addresses, ports or SNI options. |
| Both | Block the operation. Clear one setting. A dispatch override cannot hide a conflicting environment setting. |

An absent or empty string is unset. `[]` means no explicit bindings. A nonempty override array also conflicts with `CLC_HOSTNAME`. Supply one fully qualified ASCII DNS name, at most 253 characters with labels of 1–63 letters, digits or internal hyphens. Uppercase becomes lowercase. Omit whitespace, trailing dots, wildcards, IP addresses, schemes, ports and paths. The runtime environment and application ID never determine this name.

For a new or unassigned standard binding, Preview and the write operation check installed certificates independently. The certificate must be in date, have a private key and match a DNS subject alternative name under .NET TLS rules. For example, `*.example.org` covers `api.example.org` but neither `example.org` nor `api.dev.example.org`. The machine chain must pass server authentication with downloads disabled and the existing offline revocation policy. Latest expiration wins, then latest start date, then the ordinally smallest uppercase thumbprint. Inspect the proposed name, certificate, expiration and readiness URL before proceeding. Missing or unsuitable candidates defer assignment. Store or HTTP.sys inspection errors, conflicts and invalid assigned certificates block the operation. Explicit bindings always require eligible installed certificates.

## Preview and initialize

From the pinned checkout or distribution, import `Clc.Deployment.psd1`. Set the application and target, runtime account, environment, and the selected HTTPS option. For example, preview a new site and inspect the result before running Initialize.

```powershell
$hostInputs = @{
    ApplicationId = 'example'
    TargetId = 'example-dev'
    ExpectedRuntimeAccount = $approvedRuntimeAccount
    RuntimeEnvironment = 'Production'
    Hostname = 'portal.example.org'
}
Initialize-ClcDeploymentHost -Operation Preview @hostInputs
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs
```

For GitHub commissioning, dispatch **Preview** from `master` under the [repository protection policy](github-setup.md#private-repository-compatibility) using the [commissioning workflow](shared-release-orchestration.md#host-commissioning). Verify routing and the planned target. For `AlreadyInitialized`, keep the records and [check the planned bindings](#enable-https-on-a-managed-host). Run **Initialize** for a new namespace with unused site and pool names or for [explicit adoption](#adopt-an-existing-host). If initialization stops partway, preserve the scaffold and original findings. Have the host owner reconcile the resources independently before retrying.

The toolkit creates one native ProgramData root `clc-apps\<application-id>` with `Application`, `Config`, `Keys`, `Logs`, `Inbox`, and `Deployment`. The new pool and any bound site are stopped with automatic startup disabled. Verify these states before provisioning. Inspect both hostname bindings in IIS Manager, including SNI on 443. If the summary reports **Deferred** for the certificate, [provision it manually](#provision-a-deferred-certificate). Use the [recommended ACLs](contracts.md#runtime-access-policy) when granting or maintaining runtime access.

## Enable HTTPS on a managed host

After the [pin upgrade](shared-release-orchestration.md#upgrade-a-pin), set the approved hostname, clear explicit binding settings and dispatch **Preview** without adoption or overrides.

Use **ConfigureHttps** or `Initialize-ClcDeploymentHost @hostInputs -Operation ConfigureHttps` only before the first deployment. The site must match the recorded ID, pool and physical root, with no current release or pending attempt. Keep the site and pool stopped with zero workers and automatic startup disabled. Only a genuinely unbound site may report `Unavailable`.

| Preview on an initialized host | Next step |
| --- | --- |
| Neither binding or one missing | ConfigureHttps adds the missing standard bindings. It preserves the matching binding and any compliant certificate. |
| Both bindings, certificate unassigned | If Preview reports **Assign**, run ConfigureHttps. Otherwise follow the manual steps below. |
| Both bindings and compliant certificate | Complete application provisioning and run Validate. Repeating ConfigureHttps on an eligible host changes nothing. |
| Blocked | Check IIS resource ownership, stopped state, hostname, certificates, IIS bindings and HTTP.sys registrations, including centralized certificates. Preserve all files and records. Resolve conflicts or partial registrations before repeating Preview. |

ConfigureHttps refuses unexpected bindings. After an uncertain commit, inspect the stored pair, listener, pool and site state. Once a release is installed, use Validate directly. Normal deployment permits additional bindings and does not require HTTP.

## Provision a deferred certificate

A deferred standard certificate leaves both hostname bindings in IIS, with SNI enabled and no certificate registration for that name. **Do not deploy yet.**

1. Verify the site and pool are stopped, automatic startup is disabled and the HTTP and HTTPS hostnames match the approved target.
2. Manually start the site for commissioning. Run win-acme under the administrator's approved procedure. The toolkit never runs win-acme. The disposable test models [self-hosted HTTP validation](https://www.win-acme.com/reference/plugins/validation/http/selfhosting) sharing port 80. If using file-based validation, verify that IIS serves the exact challenge bytes first. An empty site can return a successful status with an empty body.
3. Confirm the valid certificate with its private key in `LocalMachine\My` and verify its assignment to the correct SNI binding in IIS and HTTP.sys.
4. Stop the site and pool, confirm zero workers and leave automatic startup disabled.
5. [Complete application provisioning](#complete-application-provisioning), run **Validate** and proceed with an authorized deployment only after it passes.

HTTP is intentionally retained after assignment. The toolkit adds no redirect or cleanup rules. Certificate issuance and [renewal](deployment.md#https-checks-and-renewal) remain externally managed. If an administrator instead installs a certificate without assigning it, repeat Preview and use ConfigureHttps on the stopped, undeployed host. For an existing unassigned binding it uses Windows `netsh http add sslcert` to add the missing HTTP.sys registration and verifies the result after reloading IIS. It never updates or deletes a registration.

## Complete application provisioning

Set the pool's approved SpecificUser credentials in IIS Manager or supply a local `PSCredential` to the initializer. Ensure the runtime account has the effective Batch or Service logon right required by IIS. For manually managed HTTPS, configure each hostname, port, SNI policy and trusted Local Computer certificate with its private key. Confirm the bound site stays stopped. A fresh commissioning binding array can look like this, using an actual installed certificate thumbprint.

```json
[{"hostname":"portal.example.org","port":443,"sni":true,"certificateThumbprint":"0123456789ABCDEF0123456789ABCDEF01234567"}]
```

Use the environment binding array or replace the entire list for this dispatch. To leave the entire site unbound, omit both HTTPS variables and the override. Give the runtime account access to the application resources it needs.

Supply the consumer's external configuration, normally at `Config\application.json`, and provision its keys and dependencies. Application and database owners manage database provisioning, migrations, external service credentials and runtime grants separately. Keep persistent resources outside `Application` and `Deployment`. Redirects within `Config`, `Keys`, and `Logs` must resolve to separate local storage. The toolkit checks nested redirects and refuses targets that contain or overlap either managed directory or enter a sibling namespace or the previous `CLC` parent. Standard Clc.Configuration reads require a direct path through `Config\application.json`. The migration utility requires a link-free tree. Use the consumer's instructions for its configuration, secrets and startup prerequisites.

## Adopt an existing host

Adoption applies only at the standard root. Select the matching site, pool, native application directory and runtime account. Reserve an exclusive maintenance window. Check the Actions queue and local activity, including recovery and the target lock. Resolve any pending cutover first. Only when replacing obsolete records, preserve the prior deployment evidence and manually archive the entire obsolete `Deployment` directory outside the managed application root. Keep the application directory and persistent resources in place. Use `-AdoptExisting` with Preview and Initialize to create fresh deployment records. The tool refuses to adopt over existing records and keeps the existing IIS resources and ACLs.

```powershell
Initialize-ClcDeploymentHost -Operation Preview @hostInputs -AdoptExisting
Initialize-ClcDeploymentHost -Operation Initialize @hostInputs -AdoptExisting
```

Pass `SiteName` and `ApplicationPoolName` when the existing names differ from the application ID. For GitHub, check **Adopt existing** during both Preview and Initialize. Leave the HTTPS override empty. Adoption ignores fresh tuning and explicit environment bindings. If supplied, `Hostname` must match the existing standard binding. Review the plan and verify the `Adopted` status and the new host and state records. Leave adoption unchecked and clear overrides for Validate. If the host already has matching managed records, keep them in place and use Validate for routine upgrades.

## Validate and deploy

Run `Test-ClcDeploymentHost @hostInputs` or dispatch **Validate** from `master` under the [repository protection policy](github-setup.md#private-repository-compatibility). Expect `ReadyForFirstDeployment` before a first install or `ReadyForDeployment` on a healthy managed host. Resolve issues it identifies. Deploy by pushing an authorized tag and follow the [deployment guide](deployment.md) and [IIS acceptance checklist](iis-verification.md). IIS exercises the worker's application configuration, key access, logging, and dependencies at startup and during acceptance.

### Troubleshoot access failures

Preview and Validate are read-only. Neither certifies ACLs or exercises every later write. If Windows denies a directory creation, traversal addition or record publication, check the reported path under the actual elevated account. Preserve any partial scaffold and records. Resolve the specific failure before proceeding. Avoid resetting permissions across the tree. For worker startup failures, verify IIS credentials, logon rights, effective access including denies, and the application's configuration, keys and logs. Correct runtime access through normal administration.
