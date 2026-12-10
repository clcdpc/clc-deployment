# PowerShell and data contracts

Import the manifest from a trusted checkout or verified distribution. The module exports six commands.

| Command | Required parameters | Result |
| --- | --- | --- |
| `Initialize-ClcDeploymentHost` | `Operation` Preview or Initialize, `ApplicationId`, `TargetId`. See optional inputs below. | Preview, Blocked, InitializedNeedsConfiguration, or AlreadyInitialized |
| `Test-ClcDeploymentHost` | `ApplicationId`, `TargetId`, `ExpectedRuntimeAccount`, `RuntimeEnvironment` | Read-only host, pool identity and deployment-access checks. Returns NotInitialized, InitializedNeedsConfiguration, ReadyForFirstDeployment, ReadyForDeployment, InvalidConfiguration, or RecoveryRequired. |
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
| `ExpectedRuntimeAccount` | Optional local or domain Windows user for the IIS `SpecificUser` identity. Preview and Initialize verify the account type and resolve its SID. Omission leaves ACL provisioning for the administrator. |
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

### IIS hosting checks

Use a dedicated IIS site and pool with one x64 Integrated worker, overlapping recycling disabled, and in-process ASP.NET Core Module (ANCM) hosting. The toolkit controls the site and pool automatic-start flags at deployment and recovery boundaries. No Managed Code, Load User Profile and the profile environment are fresh commissioning defaults. Existing pools may use their administrator-selected CLR and profile settings. Idle timeouts, recycle schedules, authentication, preload and other tuning are application and administrator choices within the supported hosting model. Readiness must remain anonymously reachable.

For `Production` or `Staging`, either `ASPNETCORE_ENVIRONMENT` or `DOTNET_ENVIRONMENT` can select the expected environment. Both may specify the same value. With neither selector configured, ASP.NET Core defaults to `Production`. The check observes the dedicated pool, IIS pool defaults and machine settings. It reads the two machine selectors without expanding references in the deployment process. A pool selector takes precedence over the same name in lower scopes. A default that could have been removed by a local pool collection is treated as uncertain. The check also reads the effective ANCM collection, including applicable `web.config` settings. Other runtime variables are administrator-managed.

When the applicable application configuration is available, `Clc.IisEnvironment` reports clear mismatches and an unset environment on a `Staging` target. When that configuration is unavailable, environment checks defer because the application may supply or override a selector. Conflicting selectors, differing worker and ANCM selectors, unobservable machine values, and values depending on runtime expansion can proceed to application validation and startup. Exact readiness must report the requested runtime environment before deployment or prior-release recovery succeeds. An unsupported effective ANCM hosting model is an IIS settings finding (`Clc.IisSettings`).

Fresh Preview stages the requested selectors on the new pool in memory. Initialize writes and verifies those pool settings. Validate and matching Initialize preserve the existing selectors and their configuration scopes.

### Runtime access policy

Clc.Deployment assumes a trusted, administrator-managed Windows host. Separate administrative deployment and least-privilege IIS accounts are recommended. The administrator maintains runtime permissions and controls account and group membership, Windows ownership, ACLs and inheritance. Matching Initialize and Validate preserve existing ACLs and ownership.

Fresh initialization sets Administrators ownership and provisions the following recommended defaults. The Administrators and SYSTEM grants inherit to descendants. IIS worker grants are assigned directly to the configured account SID.

| Resource | Administrators and SYSTEM | IIS worker |
| --- | --- | --- |
| Namespace root | Full Control | Traverse on the root only |
| Application | Full Control | Inheritable Read and Execute |
| Config | Full Control | Inheritable Read and Execute |
| Keys | Full Control | Inheritable Modify |
| Logs | Full Control | Inheritable Modify |
| Inbox | Full Control | No default grant |
| Deployment | Full Control | No default grant |

- `Clc.InsufficientAccess` identifies a missing deployment prerequisite such as an enabled elevated administrator token, directory creation in native ProgramData during fresh initialization, writes to native IIS configuration, creation of local deployment records and attempts, or publication access. Deployment checks use the current process token. Publication requires creation and removal of application entries, read access for inventory verification, and access to set permissions and rename the temporary file under the deployment attempt. Delete on the entry or Delete Child on its parent can satisfy removal.

Fresh Preview and Initialize, Validate, deployment, and recovery check that local `applicationHost.config` can be written. A Read-only attribute produces `Clc.InsufficientAccess` even when the account has Write Data access. Matching initialization only inspects the existing IIS configuration and resources.

Preflight evaluates effective access only for the current deployment token, including when it has the same user SID as the configured IIS account. The toolkit resolves the expected Windows user and checks the pool's SpecificUser identity and supported logon settings. Fresh Initialize can verify Batch or Service logon when the administrator supplies a credential. Beta.17 removes the modeled worker authorization context and its Kerberos S4U dependency.

`ReadyForFirstDeployment` and `ReadyForDeployment` mean the host passed the documented predeployment checks. IIS startup and exact readiness exercise Windows logon and the application under the configured worker identity. Insufficient worker permissions can surface during startup or later application operation. Application acceptance covers features and dependencies such as external configuration, logging and rotation, persistent keys, authentication and database access. Key files are application data. Validators must parse them safely without activating types or executing their contents.

Deployment and application validators run elevated. Protect application binaries, configuration, credentials, artifacts, staging, backups, records and IIS configuration from untrusted changes. The administrator is responsible for exposure created by a grant that lets an untrusted principal modify those inputs. Package verification and path checks verify release bytes and filesystem targets. Windows access controls provide protection from other local users.

## Filesystem policies

All observations require safe local NTFS paths, canonical native identity and the expected type. Explicit stream names, reparse points, unsafe aliases and case-sensitive directories fail closed.

| Policy | Validation |
| --- | --- |
| Managed storage | Checks native path admission, one hard link per file, and absence of named streams. Application data within the target namespace, release inputs, locks, records, backups and temporary files follow these checks. Lifecycle operations also check applicable access and integrity requirements. |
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

When recovery will change application files, the engine can flush the preparation journal, disable automatic startup, and stop IIS while the attempt is still retryable. It verifies quiescence, the live inventory and file sharing before committing. Application restoration and prior-release activation require a published and flushed `before-recovery.json`. A visible marker or a recorded `Clc.RecoveryCommitUnconfirmed` requires reconciliation.

New initializations write host schema 2 with the site name, pool name, assigned numeric site ID and canonical root. Initial state uses schema 1 with `current`, `highWater` and `pending` set to `null`. A matching repeat returns `AlreadyInitialized` and preserves both records. Host schema 1 still requires its original valid readiness URI. Both host formats use current IIS bindings at runtime. Reading or deploying preserves the original host record bytes. Older toolkit pins require schema 1 and its single matching binding. Existing immutable tags keep their original toolkit pin. Use a release admitted with the new toolkit for host schema 2 or multiple bindings.

Existing supported initialized hosts, including beta.17 installations, can adopt beta.18 after publication by changing the immutable pin and running read-only Validate with their existing IIS configuration, records and ACLs. Historical attempt codes such as `Clc.InsufficientRuntimeAccess`, `Clc.RuntimeAccess` and `Clc.KeyStoreAccess` remain readable.

Validate observes deployment lock access without creating or opening a lock exclusively. An existing lock must be empty and writable. Listing the Deployment directory can supply Read Attributes on the lock file. Deployment and recovery use the verified exclusive handle. If they create the lock, they check that its actual inherited permissions also allow subsequent opens.

Every deployment replaces or removes every installed application file, including files whose bytes match the next release. Validate checks the verified inventory for the Read-only attribute and for effective Delete on each file or Delete Child on its parent. With the site and pool stopped and zero workers, it also checks sharing for removal. A reader that shares Delete can permit removal of an optional file. The candidate manifest determines which files require classic replacement, which directories must be removed and which new paths must be created.

Every release publishes `Application\web.config`. Validate checks Add File on the Application root and the deployment account's ability to read and remove the resulting file under the new or retained ACL. On a stopped target it also checks Add File sharing on the root and classic replacement sharing on an installed `web.config`. On a running target deployment checks application sharing after shutdown and worker drain.

Every deployment replaces `Deployment\state.json` before shutdown. Validate observes replacement sharing on the record and Add File sharing on its directory regardless of IIS state. These native observations close their handles before Validate returns. Later opens or permission changes can still block deployment.

Validate uses the deployment token to project inherited access for the new attempt, the initial journal and manifest, temporary application publication, and staging the required root `web.config`. It also projects backup access from the verified installed manifest. The backup check covers creating, inspecting and enumerating required directories, adding files in populated directories and reopening them for verification. A listable parent can supply Read Attributes. The first deployment requires directory creation and enumeration for an empty backup. Deployment projects the full candidate staging layout and the required backup before creating the attempt or advancing `highWater`. Validate performs these checks read-only. Recovery uses the permissions of its existing attempt.

Fresh Preview, fresh Initialize, Validate, deployment and recovery check the Read-only attribute and effective Write Data permission on native `applicationHost.config`. They briefly open the existing file for Write Data with read, write and delete sharing, verify its native identity, and close it. A reader that denies write sharing blocks these operations. Matching initialization needs only the read observation. A later IIS commit can still encounter a different sharing or configuration state.

Record publication flushes an owned temporary file and reopens it using the same native checks and read access as a record reader. The writer verifies its bytes and closes the read handles before atomically renaming the file into place. A failed readback preserves the destination and leaves the temporary file as evidence. Validate observes replacement prerequisites for `state.json` without a write probe. Deployment and recovery exercise temporary creation, readback and publication in preparation, and check that required destination records can be replaced or created. [Deployment and recovery procedure](deployment.md)
