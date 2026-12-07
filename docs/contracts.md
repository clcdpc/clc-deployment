# PowerShell and data contracts

Import the manifest from a trusted checkout or verified distribution. The module exports six commands.

| Command | Required parameters | Result |
| --- | --- | --- |
| `Initialize-ClcDeploymentHost` | `Operation` Preview or Initialize, `ApplicationId`, `TargetId`; optional site and pool overrides (`SiteName`, `ApplicationPoolName`) | Preview, Blocked, InitializedNeedsConfiguration, or AlreadyInitialized |
| `Test-ClcDeploymentHost` | `ApplicationId`, `TargetId`, `ExpectedRuntimeAccount`, `RuntimeEnvironment` | NotInitialized, InitializedNeedsConfiguration, ReadyForFirstDeployment, ReadyForDeployment, InvalidConfiguration, or RecoveryRequired |
| `New-ClcRelease` | `PublishRoot`, `MetadataPath`, `OutputPath` | New deterministic ZIP and digests |
| `Test-ClcRelease` | `ArchivePath` or `ReleaseTag` | Archive integrity and identity, or release tag identity |
| `Invoke-ClcIisDeployment` | Host validation parameters plus `ArchivePath`, `ExpectedSha256`, `ReleaseTag`, `ExpectedSourceCommit`, `ExpectedRepository` | Deployed with release, attempt and IIS state |
| `Restore-ClcIisDeployment` | Host validation parameters plus `AttemptId`, `Reason` | RestoredPrevious or RestoredEmpty with IIS state |

Use canonical lowercase application and target IDs, up to 64 characters, and explicit DNS hostnames on the managed HTTPS bindings. The expected runtime account is the administrator-selected account name. Set `RuntimeEnvironment` to the expected ASP.NET Core runtime environment on the selected target. `Invoke-ClcIisDeployment` accepts DEV tags with `Production` or `Staging` and stable tags with `Production`. Beta and RC tags are artifact-only. Recovery takes the unresolved attempt GUID and a short nonsecret reason or incident reference. Validation is read-only. Unsafe mutation requests terminate with a `Clc.*` error and an actionable diagnostic.

`Initialize-ClcDeploymentHost` emits one structured result on success or blocked Preview. Existing resources require a matching completed initialization record. An unowned or incomplete installation reports `Clc.ExistingResources`.

In `Preview`, `iis.siteState` and `iis.poolState` describe the intended stopped scaffold. In `InitializedNeedsConfiguration`, they report the observations after IIS commits. The dedicated pool must report `Stopped`. The new site can report `Stopped`, `Unknown` or `Unavailable`. Initialization accepts the last two only for the verified unbound site with both automatic-start flags disabled and zero dedicated workers. `Unavailable` covers a missing state or the native missing runtime object for that site. Other query failures block initialization. Host validation, deployment and recovery still require verifiable runtime states for the operation.

## Filesystem policies

All observations require safe local NTFS paths, canonical native identity and the expected type. Explicit stream names, reparse points, unsafe aliases and case-sensitive directories fail closed.

| Policy | Validation |
| --- | --- |
| Managed storage | Checks protected-path admission, one hard link per file, and absence of named streams. Application data within the target namespace, release inputs, locks, records, backups and temporary files follow these checks. Lifecycle operations also enforce the applicable ownership, access and integrity requirements. |
| Trusted system dependencies | Checks the native Windows or Hosting Bundle location, identity, type, access, and architecture and version where required. Accepts multiple hard links and existing named streams without reading the streams. Initialization still verifies effective administrator access to create directories in ProgramData and write IIS configuration. |
| External references | Resolves unrelated IIS physical paths through existing ancestors and checks native identity and overlap. Existing named streams are allowed. Unresolved or unsafe mappings block isolation. The selected application directory undergoes managed-storage validation at its lifecycle boundaries. |

The native volume root is infrastructure. For resources admitted under the Windows ProgramData known folder, strict stream checks begin at the `clc-<application-id>` directory and apply to all its managed descendants. Traversal checks still cover every ancestor. Standalone release inputs and other managed paths outside native ProgramData retain strict stream checks on their named ancestors.

## Consumer release configuration contract 3

The consumer's `.clc/release.json` requires `devRuntimeEnvironment` with the exact string `Production` or `Staging`. The shared workflow reads this value from the authenticated tagged revision for DEV deployments. Stable tags always use the `Production` runtime environment. The verified tag determines the deployment channel, target ID and GitHub environment. [Example configuration](examples/shared-release.json) · [Shared workflow routing](shared-release-orchestration.md)

## Package contract 3

The archive contains `manifest.json` and the complete `application/` file inventory. Use the [metadata](../schemas/release-metadata.schema.json) and [manifest](../schemas/release-manifest.schema.json) schemas. Stable and DEV packages carry the exact target ID. Artifact-only packages can use null. The release ID is derived from the tag by replacing periods with hyphens. Source repository and exact commit, workflow producer identity, builder identity, runtime, hashes, and fixed validator DLL are part of the manifest.

SHA-256 covers exact ZIP and manifest bytes. The inventory digest is SHA-256 over ordinal-sorted UTF-8 `path + NUL + invariant length + NUL + lowercase SHA-256 + LF`. ZIP inspection bounds compressed and expanded bytes at 1 GiB, entries at 20,000, a file at 256 MiB, and compression expansion at 100:1. JSON records are bounded and reject duplicate keys, coercion, and unsupported versions. Canonical NTFS paths are bounded to 240 characters. Reparse points, alternate streams, hard links, aliases, directory collisions, and unrelated files fail closed.

The application validator and readiness response retain contract 1. See the [companion integration](aspnetcore-integration.md).

## Local deployment records

`Deployment/host.json` identifies the completed scaffold. `Deployment/state.json` holds the current release, latest selected release, and any unresolved attempt. `Deployment/attempt-<GUID>/` holds the exact candidate manifest, attempt record, staged files, verified backup, and diagnostic remnants when available. State and deployment attempts use schema 1. During explicit recovery preparation, `attempt.json` uses schema 2 with phase `PreparingRecovery`. It contains the original schema 1 deployment attempt and tracks the recovery reason, start time, validator and any preparation error. Use a toolkit that understands this journal to retry preparation. A target-local exclusive file handle serializes operations. Filesystem and IIS identity checks confirm that each mutation still addresses the recorded site, pool and application path.

New initializations write host schema 2 with the site name, pool name, assigned numeric site ID and canonical root. Initial state uses schema 1 with `current`, `highWater` and `pending` set to `null`. A matching repeat returns `AlreadyInitialized` and preserves both records. Host schema 1 still requires its original valid readiness URI. Both host formats use current IIS bindings at runtime. Reading or deploying preserves the original host record bytes. Older toolkit pins require schema 1 and its single matching binding. Existing immutable tags keep their original toolkit pin. Use a release admitted with the new toolkit for host schema 2 or multiple bindings.
