# PowerShell and data contracts

Import the module from a [verified distribution or immutable checkout](installation.md).

| Command | Required inputs |
| --- | --- |
| `Initialize-ClcDeploymentHost` | `Operation` (`Preview`, `Initialize` or `ConfigureHttps`), `ApplicationId`, and `TargetId`. Use `-AdoptExisting` and `ExpectedRuntimeAccount` to adopt the existing dedicated IIS resources. |
| `Test-ClcDeploymentHost` | `ApplicationId`, `TargetId`, `ExpectedRuntimeAccount`, and `RuntimeEnvironment`. |
| `New-ClcRelease` | `PublishRoot`, `MetadataPath`, and a new `OutputPath`. |
| `Test-ClcRelease` | `ArchivePath` or `ReleaseTag`. |
| `Invoke-ClcIisDeployment` | Host validation inputs, `ArchivePath`, `ExpectedSha256`, `ReleaseTag`, `ExpectedSourceCommit`, and `ExpectedRepository`. Supply `RepairFromAttempt` for an authorized repair-forward. The shared workflow supplies `ToolkitRevision` for the receipt. |
| `Restore-ClcIisDeployment` | Host validation inputs, unresolved `AttemptId`, and a short nonsecret `Reason` such as a ticket identifier. |

Use canonical lowercase IDs of at most 64 characters. The `RuntimeEnvironment` is `Production` or `Staging`. Stable releases require `Production`. The [release workflow](shared-release-orchestration.md) supplies the trusted digest, tag, repository, source commit, and target. `Test-ClcRelease` verifies internal package integrity. Obtain the expected digest independently before deploying.

## Storage identity

The trusted machine ProfileList value selects CommonApplicationData. The only standard namespace is `<CommonApplicationData>\clc-apps\<application-id>`. Use the validated ID unchanged, including any `clc-` prefix. Windows reserved device names cannot serve as directory components. Application overrides, environment variables and release metadata cannot choose an elevated root. If writing a new package under ProgramData, supply an explicit path inside a standard application namespace. Prefer a separate build workspace.

| Relative path | Responsibility |
| --- | --- |
| `Application\` | IIS physical root and replaceable binaries |
| `Config\application.json` | Operator configuration and explicit validator input |
| `Deployment\host.json`, `state.json` and `deployment.lock` | Ownership v3, state v2 and exclusive target lock |
| `Deployment\attempt-<id>\` | Staging and verified `backup\` |
| `Inbox\` | Operator transfer storage |
| `Keys\`, `Logs\` and application-owned data | Persistent resources, including independent `Logs\Worker\` |

An existing `clc-<application-id>` entry blocks standard host operations for that ID, except where the name itself denotes the shared parent. A new `apps` application can use `clc-apps\apps`. A flat `apps` installation would occupy `clc-apps` itself. Direct deployment evidence there blocks use as a shared parent, including package output. The flat migration command cannot move that ID in either direction. Keep the previous pin or use the [checkout migration utility](programdata-migration.md). Never repurpose the previous `clc` parent, even when an ID matches. No fallback, dual writes or automatic adoption. Host v3 records the absolute Application path. State and historical receipts are layout independent.

## Host initialization

Site and pool names default to the application ID. Supply `SiteName` and `ApplicationPoolName` for other existing names. Fresh Preview reports the requested site, pool, directories, and administrative work. Initialize creates the resources without automatic startup. A bound site reports stopped, and the new pool reports stopped with zero workers. An explicitly unbound fresh site can lack a runtime state.

Use `-Hostname` with `Initialize-ClcDeploymentHost`, `Test-ClcDeploymentHost` and `Invoke-ClcIisDeployment` for the [standard HTTPS configuration](setup-guide.md#choose-https-settings). The workflows pass `CLC_HOSTNAME` explicitly. Local commands use only their arguments. Omit `HttpsBindings` or pass an empty array with `Hostname`. A successful hostname check adds an `https` object with the action, binding, certificate, expiration, validation and readiness URL to command output. Host record v3 and state v2 retain their existing schemas and contain no hostname or certificate pin.

`ConfigureHttps` requires `Hostname` and matching records. It completes the standard HTTP and SNI HTTPS pair on a stopped, undeployed target, preserving matching bindings and a valid assigned certificate. Preview reports `https.httpAction`, `https.action` (HTTPS) and `https.certificateAction`. If selection is deferred, `validation` is `Deferred`, the thumbprint and expiration are null and there is no verified endpoint. Only commissioning can defer. A subsequent ConfigureHttps can assign an eligible certificate. It returns `HttpsConfigured` for a change or `AlreadyInitialized` for a no-op. Initialize continues to return `AlreadyInitialized` without applying it.

Fresh initialization accepts an expected runtime account, an optional local `PSCredential`, and a `RuntimeEnvironment` for the new pool. An administrator can set credentials later in IIS Manager. `HttpsBindings` accepts explicit `hostname` and `certificateThumbprint` values, with optional `port` (443), `address` (all unassigned), `sni` (true), and `certificateStore` (LocalMachine My). Use `ApplicationConfigurationPath` to copy a reviewed UTF-8 JSON object to a new `Config\application.json`.

The initializer also accepts fresh-site options for anonymous authentication, pool shutdown and idle timeouts, pool start mode, preload, application initialization, and ANCM shutdown. Configure existing IIS resources through standard IIS administration. Adopting a previously configured target requires clean deployment storage, the recorded physical directory, and matching dedicated IIS resources and runtime account. Existing records are preserved.

## IIS hosting checks

Use a dedicated root application, its own x64 Integrated pool with one worker, an installed ASP.NET Core Hosting Bundle, and a local HTTPS readiness endpoint. The application must use in-process ASP.NET Core hosting, which can be inherited from IIS. The toolkit checks the effective hosting model before stopping a running target for replacement and before starting an installed or restored release. It verifies that the configured site and pool are stopped, automatic startup is disabled, and observed workers have exited before replacing files. Disallow overlapping recycling for applications that require one request-serving worker throughout normal recycling.

Validate checks local hosting prerequisites, target isolation, the configured pool identity, and the availability of a local HTTPS binding. It checks effective in-process hosting for a running target and accepts a fully stopped site and pool with zero workers while application configuration is incomplete. The read-only access probe checks whether the deployment token currently has file and subdirectory creation access on the existing `Deployment` directory. Actual staging and backup operations establish access for their writes. Validate reports invalid, read-only, unwritable, or busy deployment locks and can report a clear environment selector discrepancy. The lock probe leaves the file as found. IIS startup and exact readiness establish the actual environment, certificate trust, and whether the application starts with its configured permissions. The readiness request uses the binding's hostname for TLS and HTTP over a local interface.

## Runtime access policy

Run the deployment under an enabled elevated local Administrators token. The toolkit assumes a trusted, administrator-managed host. Administrators control ownership, permissions, inheritance, credentials, runtime access and application isolation. They protect deployment records, elevated inputs and backups. New directories start with protected ACLs owned by local Administrators. Fresh initialization supplies these defaults when a runtime account is specified.

| Resource | Administrators and SYSTEM | Configured IIS worker |
| --- | --- | --- |
| Shared parent and namespace | Full Control | Traverse and ReadAttributes on each directory only |
| Application and Config | Full Control | Inheritable Read and Execute |
| Keys and Logs | Full Control | Inheritable Modify |
| Inbox and Deployment | Full Control | No default grant |

Existing permissions are administrator-managed. There is no filesystem owner or writer allowlist, ACL composition check or runtime access simulation. IIS resource ownership and the recorded application and target must still match. Read-only Preview and Validate do not change permissions. A successful Validate establishes the [functional checks](#iis-hosting-checks) at that time. It cannot certify filesystem security or guarantee future writes.

Fresh Initialize can add missing Traverse and ReadAttributes for the specified account to an existing shared parent. Forward migration can also add them on the application root. These grants apply only to the directory itself. Existing entries, owners and inheritance are preserved. The toolkit counts applicable grants for the account, leaves denies in place and avoids adding rights denied directly to the account or by inherited denies that an explicit allow could override. Administrators resolve any resulting runtime access gaps. Adoption, matching Initialize, ConfigureHttps, deployment and restore do not provision traversal.

Restrict untrusted writers on the shared parent. Depending on the rights granted, inherited write access can allow creation of competing application roots, alteration of sibling data or replacement of directories. Review permissions on each sibling, including access to Deployment and Inbox. The toolkit does not make this review a commissioning gate.

New binaries inherit from the destination directory. Replacement preserves the existing file's Windows access list when its path is retained. Verify application runtime permissions through startup and acceptance. Diagnose staging, backup, and publication errors against the path and operation reported by Windows.

## Independent component identity

The toolkit version and pinned builder commit identify deployment code. The application source commit identifies the release being deployed. A direct `Clc.Deployment.AspNetCore` dependency has its own exact NuGet version, repository commit and integrity evidence. The [policy](../src/Clc.Deployment/compatibility.json) uses format 1 with readiness 2, validation 2 and application schema 4. A matching major, minor or earlier version establishes no compatibility.

The source and module inventories in toolkit distribution 4 cover the same policy bytes. The [component release manifest](releasing.md#publish-and-verify) uses format 2 to distinguish exactly one publication from the supported-package list. It is separate from the application ZIP manifest below. Verify against independent trusted workflow evidence.

## Release and readiness formats

Application metadata and manifests use `schemaVersion: 4`. They describe the source, build, target, toolkit, entry-point DLL and file inventory. `validateConfiguration` is a Boolean in the package. Publication requires it to match the protected consumer setting, which defaults to false. [Metadata schema](../schemas/release-metadata.schema.json) · [Manifest schema](../schemas/release-manifest.schema.json)

The manifest verifies ordinary application file contents by length and SHA-256. Backup and restore verify ordinary file contents and the expected directory structure. Named NTFS alternate data streams are outside the verified payload, and their preservation, removal, and restoration are unspecified. Store required state and persistent data in ordinary files or another application-managed data store outside `Application`.

The optional validator and `/health/ready` use contract version 2. See the [application integration guide](aspnetcore-integration.md) for the command, response fields, and what belongs in startup. [Validator schema](../schemas/application-validation.schema.json) · [Readiness schema](../schemas/readiness.schema.json)

The target's protected `Deployment\state.json` contains the latest successful receipt and any unresolved cutover. `host.json` records the selected site, pool, application and target. The deployment lock covers state reads and mutations. Backups live under `Deployment\attempt-<ID>\backup`. Follow the [recovery runbook](deployment.md) when a cutover is interrupted.
