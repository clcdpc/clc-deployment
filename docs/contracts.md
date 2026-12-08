# PowerShell and data contracts

Import the manifest from a trusted checkout or verified distribution. The module exports six commands.

| Command | Required parameters | Result |
| --- | --- | --- |
| `Initialize-ClcDeploymentHost` | `Operation` Preview or Initialize, `ApplicationId`, `TargetId`. See optional inputs below. | Preview, Blocked, InitializedNeedsConfiguration, or AlreadyInitialized |
| `Test-ClcDeploymentHost` | `ApplicationId`, `TargetId`, `ExpectedRuntimeAccount`, `RuntimeEnvironment` | NotInitialized, InitializedNeedsConfiguration, ReadyForFirstDeployment, ReadyForDeployment, InvalidConfiguration, or RecoveryRequired |
| `New-ClcRelease` | `PublishRoot`, `MetadataPath`, `OutputPath` | New deterministic ZIP and digests |
| `Test-ClcRelease` | `ArchivePath` or `ReleaseTag` | Archive integrity and identity, or release tag identity |
| `Invoke-ClcIisDeployment` | Host validation parameters plus `ArchivePath`, `ExpectedSha256`, `ReleaseTag`, `ExpectedSourceCommit`, `ExpectedRepository` | Deployed with release, attempt and IIS state |
| `Restore-ClcIisDeployment` | Host validation parameters plus `AttemptId`, `Reason` | RestoredPrevious or RestoredEmpty with IIS state |

Use canonical lowercase application and target IDs, up to 64 characters, and explicit DNS hostnames on the managed HTTPS bindings. The expected runtime account is the administrator-selected account name. Set `RuntimeEnvironment` to the expected ASP.NET Core runtime environment on the selected target. `Invoke-ClcIisDeployment` accepts DEV tags with `Production` or `Staging` and stable tags with `Production`. Beta and RC tags are artifact-only. Recovery takes the unresolved attempt GUID and a short nonsecret reason or incident reference. Validation is read-only. Unsafe mutation requests terminate with a `Clc.*` error and an actionable diagnostic.

`Initialize-ClcDeploymentHost` emits one structured result on success or blocked Preview. Existing resources require a matching completed initialization record. A retained IIS configuration location for the selected site or one of its child paths also reports `Clc.ExistingResources` during fresh commissioning. An application already assigned to the requested dedicated pool causes `Clc.IisConflict` before provisioning, even if the pool is absent.

### Fresh commissioning options

| Parameter | Accepted value and default |
| --- | --- |
| `SiteName`, `ApplicationPoolName` | Application ID by default. Matching repeats use recorded names when omitted. |
| `ExpectedRuntimeAccount` | Optional specific nonadministrator Windows user. Resolution and effective access use its SID. Omission leaves ACL provisioning for the administrator. |
| `RuntimeEnvironment` | `Production` or `Staging`. The initializer sets `ASPNETCORE_ENVIRONMENT` and `DOTNET_ENVIRONMENT` on the dedicated pool. Omission leaves environment selection to the administrator. |
| `RuntimeCredential` | Optional `PSCredential` resolving to `ExpectedRuntimeAccount`. Initialize verifies the configured Batch or Service logon and uses the encrypted IIS process-model password attribute. Preview verifies the account and encrypted-attribute support. |
| `AnonymousAuthentication` | Boolean, defaults to `true` at site scope with the pool identity. If disabled, the consumer must still provide an anonymously reachable readiness endpoint for deployment. |
| `AncmShutdownSeconds`, `LockAncmShutdown` | Optional inclusive 0–600 second site policy. The Boolean lock defaults to `false` and requires the timeout when `true`. With locked site ANCM attributes, declare the ANCM section inline in `web.config` and inherit the locked settings, including `shutdownTimeLimit` when locked. When IIS locks the entire section, omit the application's ANCM declaration. |
| `PoolShutdownSeconds`, `PoolIdleSeconds` | Optional inclusive 1–600 and 0–86400 seconds. Zero idle timeout disables idle shutdown. Omission leaves the IIS timeout defaults effective. |
| `PoolStartMode`, `PreloadEnabled` | `OnDemand` by default or `AlwaysRunning`. Boolean preload defaults to `false` and requires `AlwaysRunning` and the IIS Application Initialization role service. |
| `ApplicationInitializationEnabled` | Optional Boolean for site `doAppInitAfterRestart`. Setting it requires the IIS Application Initialization role service. |
| `HttpsBindings` | Optional array of up to 16 binding objects. Each requires `hostname` and the 40-hex-digit `certificateThumbprint`. The optional `port`, `address`, `sni` and `certificateStore` default to `443`, `*`, `true` and `My`. Use a canonical local IPv4 or IPv6 address or `*` for All Unassigned. The certificate store is in LocalMachine. |
| `ApplicationConfigurationPath` | Optional direct PowerShell input for a reviewed canonical local NTFS file containing a JSON object up to 4 MiB. The command checks strict UTF-8 with an optional BOM, and accepts JSON comments and trailing commas. Initialize publishes the original validated bytes to `Config\application.json` with create-only semantics. |

`Preview` describes the intended IIS states, resources and safe configuration, including `runtimeAccount`, `runtimeGrants`, `credentialsSupplied`, `provisionApplicationConfiguration`, and optional binding and certificate selection. `InitializedNeedsConfiguration` reports observed IIS states and `configurationProvisioned`. Both include the applicable `administratorActions`. The remaining verification uses `Test-ClcDeploymentHost`.

The pool must report `Stopped`, with zero workers and both automatic-start flags disabled. Bound sites must also report `Stopped`. Initialization accepts `Unknown` or `Unavailable` for the verified unbound site only. `Unavailable` covers a missing state or the corresponding native missing runtime object. Host validation, deployment and recovery require verifiable runtime states for the operation.

Initialization verifies HTTPS using the same checks as deployment. It also checks for conflicting HTTP.sys hostname, IP and Centralized Certificate Store registrations and requires explicit certificate selection. It scopes IIS writes to the new site and pool. Matching repeats preserve the completed host, its credentials, bindings, configuration, persistent data and records. The toolkit uses verified local IIS configuration. [IIS binding APIs](https://learn.microsoft.com/en-us/dotnet/api/microsoft.web.administration.bindingcollection.add?view=iis-dotnet) · [ANCM timeout reference](https://learn.microsoft.com/en-us/aspnet/core/host-and-deploy/iis/web-config)

### Runtime access policy

Initialization assigns the worker SID noninherited Traverse at the application namespace root, inherited Read and Execute on Application and Config, and inherited Modify on Keys and Logs. Administrators and SYSTEM retain ownership and inheritable Full Control. Inbox and Deployment receive no worker write grant. Preflight checks the account and configured logon groups. After the IIS commit, initialization resolves the actual pool SID and rechecks access before writing the records.

- `Clc.InsufficientRuntimeAccess` blocks missing required effective access. Application needs effective read and execute, including files and directories created during replacement. Config needs directory read and traverse plus read of `application.json`. Listing Config can supply Read Attributes on `application.json`. Logs needs effective Modify on its directory and inherited access for new files and directories. Access calculation includes the account groups, pool SID, Batch or Service logon group, and `IIS_IUSRS` when IIS adds it.
- `Clc.KeyStoreAccess` identifies insufficient directory list, traversal, key creation, effective Read Attributes on the Keys root, effective read on existing files, or inheritance that prevents publishing and reading a new key. A worker that can list the namespace can obtain Read Attributes on its Keys child through that access. File Delete or parent Delete Child can satisfy rename. Maintain control of the key ring for Administrators, SYSTEM, the worker and applicable Creator Owner entries. A ring affects protected application data and is supplied to the elevated validator as application data. Validator implementations must treat key files as untrusted data and avoid activating types or executing inputs from them.
- `Clc.DeploymentTrustBoundary` blocks unauthorized writers and ownership on Application, Config, Inbox and Deployment, including deployment records, locks, artifacts, staging, backups and recovery evidence. The elevated runner and validators trust those bytes for loading, validation, replacement or recovery. Runtime control of protected parents or native IIS configuration also blocks the operation. Explicit write entries for users whose current administrative authority Windows can verify are accepted on protected storage under its existing owner policy.

Additional read access and functionally equivalent grants are allowed. Logs can have additional writers or Full Control grants because elevated deployment leaves log content to the application. The initializer's ACLs describe recommended defaults. Read-only validation reports blocking findings and accepts harmless extra grants without emitting warnings.

## Filesystem policies

All observations require safe local NTFS paths, canonical native identity and the expected type. Explicit stream names, reparse points, unsafe aliases and case-sensitive directories fail closed.

| Policy | Validation |
| --- | --- |
| Managed storage | Checks protected-path admission, one hard link per file, and absence of named streams. Application data within the target namespace, release inputs, locks, records, backups and temporary files follow these checks. Lifecycle operations also enforce the applicable ownership, access and integrity requirements. |
| Trusted system dependencies | Checks the native Windows or Hosting Bundle location, identity, type, access, and architecture and version where required. Accepts multiple hard links and existing named streams without reading the streams. Initialization still verifies effective administrator access to create directories in ProgramData and write IIS configuration. |
| External references | Resolves unrelated IIS physical paths through existing ancestors and checks native identity and overlap. Existing named streams are allowed. Unresolved or unsafe mappings block isolation. The selected application directory undergoes managed-storage validation at its lifecycle boundaries. |

The native volume root is infrastructure. For resources admitted under the Windows ProgramData known folder, strict stream checks begin at the `clc-<application-id>` directory and apply to all its managed descendants. Traversal checks still cover every ancestor. Standalone release inputs and other managed paths outside native ProgramData retain strict stream checks on their named ancestors.

## Consumer release configuration contract 3

The consumer's `.clc/release.json` requires `devRuntimeEnvironment` with the exact string `Production` or `Staging`. DEV deployment reads it from the authenticated tagged revision. The commissioning workflow reads it from the protected dispatch commit. Stable tags and Production commissioning use `Production`.

The optional `commissioning` object accepts `anonymousAuthentication`, `ancmShutdownSeconds`, `lockAncmShutdown`, `poolShutdownSeconds`, `poolIdleSeconds`, `poolStartMode`, `preloadEnabled`, and `applicationInitializationEnabled`, with the types and defaults in the PowerShell table. It supplies fresh-host defaults. Use a matching new toolkit pin throughout the consumer workflow chain when adding this object. Omit the setting or use an empty JSON object to use the defaults. [Example configuration](examples/shared-release.json)

The commissioning workflow admits dispatches from protected `master` and uses the ordinary `<target-id>` environment with `deployment: false`. Preview, Initialize, and Validate require a nonblank `CLC_RUNTIME_ACCOUNT`. The optional `CLC_HTTPS_BINDINGS` variable supplies the binding JSON array. Define both variables exclusively in the target environment. A nonempty resolved value for either variable in the admission job's GitHub `vars` context blocks every operation, including dispatches with a binding override. Verify both broader scopes in GitHub settings and remove all repository and organization definitions, including empty ones, even if admission succeeds. [Deployment environments](github-setup.md#4-create-deployment-environments)

After admission, the `https-bindings` dispatch input overrides the entire array, and `[]` explicitly defers bindings. `site-name` and `pool-name` independently override the application ID on a fresh host. The workflow uses `.clc/release.json` for durable application policy, and IIS and toolkit defaults for omitted settings. A new pool uses `ApplicationPoolIdentity` until an administrator sets the approved specific user. Direct PowerShell initialization can defer grants by omitting `ExpectedRuntimeAccount` or set credentials locally with `RuntimeCredential` and the matching account. [Pool identity setup](setup-guide.md#3-configure-the-stopped-site-and-pool) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

## Package contract 3

The archive contains `manifest.json` and the complete `application/` file inventory. Use the [metadata](../schemas/release-metadata.schema.json) and [manifest](../schemas/release-manifest.schema.json) schemas. Stable and DEV packages carry the exact target ID. Artifact-only packages can use null. The release ID is derived from the tag by replacing periods with hyphens. Source repository and exact commit, workflow producer identity, builder identity, runtime, hashes, and fixed validator DLL are part of the manifest.

SHA-256 covers exact ZIP and manifest bytes. The inventory digest is SHA-256 over ordinal-sorted UTF-8 `path + NUL + invariant length + NUL + lowercase SHA-256 + LF`. ZIP inspection bounds compressed and expanded bytes at 1 GiB, entries at 20,000, a file at 256 MiB, and compression expansion at 100:1. JSON records are bounded and reject duplicate keys, coercion, and unsupported versions. Canonical NTFS paths are bounded to 240 characters. Reparse points, alternate streams, hard links, aliases, directory collisions, and unrelated files fail closed.

The application validator and readiness response retain contract 1. See the [companion integration](aspnetcore-integration.md).

## Local deployment records

`Deployment/host.json` identifies the completed scaffold. `Deployment/state.json` holds the current release, latest selected release, and any unresolved attempt. `Deployment/attempt-<GUID>/` holds the exact candidate manifest, attempt record, staged files, verified backup, and diagnostic remnants when available. State and deployment attempts use schema 1. During explicit recovery preparation, `attempt.json` uses schema 2 with phase `PreparingRecovery`. It contains the original schema 1 deployment attempt and tracks the recovery reason, start time, validator and any preparation error. Use a toolkit that understands this journal to retry preparation. A target-local exclusive file handle serializes operations. Filesystem and IIS identity checks confirm that each mutation still addresses the recorded site, pool and application path.

New initializations write host schema 2 with the site name, pool name, assigned numeric site ID and canonical root. Initial state uses schema 1 with `current`, `highWater` and `pending` set to `null`. A matching repeat returns `AlreadyInitialized` and preserves both records. Host schema 1 still requires its original valid readiness URI. Both host formats use current IIS bindings at runtime. Reading or deploying preserves the original host record bytes. Older toolkit pins require schema 1 and its single matching binding. Existing immutable tags keep their original toolkit pin. Use a release admitted with the new toolkit for host schema 2 or multiple bindings.
