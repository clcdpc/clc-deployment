# Move a managed IIS application to standard ProgramData

**One application, one server, one maintenance window.** Select the toolkit by reviewed pin. Flat pins use `<CommonApplicationData>\clc-<application-id>`. Toolkits beta.25 through beta.27 use `<CommonApplicationData>\clc\<application-id>`. This revision uses only `<CommonApplicationData>\clc-apps\<application-id>`. The ID is literal. Different IDs can stay on different pins on one server. Keep one active layout per ID. Keep DEV and Production on separate servers.

| Installation | Route |
| --- | --- |
| Fresh | Follow [setup](setup-guide.md) with a standard-compatible consumer. Preview and Initialize create no legacy installation. |
| Flat, initialized without a release | Keep the stopped pool, site and records. Move them below, finish credentials and HTTPS commissioning, Validate and deploy the first standard release. |
| Flat, previously deployed | Preserve the current receipt and every attempt. Prepare a compatible upgrade and a rollback plan before moving. Do this even for pilots such as SSRS Web and Favorite Authors. |
| Missing, foreign, partial or obsolete records | Preserve the evidence and investigate ownership with the original pin. Do not initialize or adopt to bypass a failed move. |
| Historical `api` | Keep the [identity transition](#clc-api) separate. |

**Scope of the utility.** Only move a verified flat installation. Flat `apps` occupies the new shared parent itself and requires a separate plan. Never use that tree as a shared directory. Fresh `apps` remains valid under `clc-apps\apps` on an unambiguous host.

Never scan, rename or adopt `CLC`. It can contain unrelated material even under a matching ID. For a known previous nested installation, retain compatible pins and separately plan preservation of host paths, records, history, IIS settings, data, credentials, keys and rollback. Neither this utility nor adoption converts it. Keep Favorite Authors and SSRS Web on their existing versions pending individual plans.

For archived initialization-only targets with no active installation, follow fresh setup after the [coordinated consumer upgrade](shared-release-orchestration.md#upgrade-a-pin). A supported companion alone does not establish the layout.

## Prepare the change

1. Inventory the consumer, toolkit commit, package versions, application and target IDs, IIS site ID, root path, pool, runtime SID, bindings, certificates, service accounts and startup settings. Record any overrides, key directories, dependencies and collectors. Check other sites, including remote aliases and shares, for overlap. Verify effective access and sibling isolation. Keep sensitive inventory private.
2. Prepare and qualify the consumer and [coordinated pins](shared-release-orchestration.md#upgrade-a-pin) before cutover. Verify the published Configuration package resolves `ClcApplication.Standard("example")` under `clc-apps`. Beta.8 still selects `clc`. Legacy string overloads continue looking directly under CommonApplicationData. Resolve paths once for configuration, Data Protection and Clc.Logging. If supported, check `--clc-appdata-directory` in an isolated deployment. An application-side override can select another final directory. Preserve justified overrides separately and confirm the validator and runtime agree on the operator configuration. They cannot redirect toolkit writes.
3. Preserve all key rings, including application-specific paths, encryption certificates and their private-key permissions, DPAPI scope, service identity and Data Protection application discriminator. If the discriminator was derived from the content root, pin the original value in the consumer before moving. Test decryption of a pre-move sample.
4. Drain queued dispatches, releases, old retries and manual operations. Resolve **any** pending attempt with the old pin using [recovery](deployment.md#retry-and-recovery). Quiesce traffic, stop the site and pool, disable automatic startup for both and confirm worker exit. Stop scheduled tasks, services, log writers, rotation and collectors. For OverDrive Weeder stop the separately deployed worker as well. Keep everything stopped across retries. The utility checks IIS. Administrators must confirm that external processes have stopped.
5. Make a protected, restore-tested system backup including files, permissions, owners, IIS settings and any external state. Provide an independent ordinary-file copy of the complete flat tree on local NTFS outside ProgramData for comparison. Use a new directory under administrator-only storage. Verify backup permissions, free space, retention and recovery before Apply. Do not use a junction, hard link, mapped drive or writable application directory.

Use elevated pinned PowerShell in a fresh process at the reviewed checkout. This example assumes an already secured backup parent, an ordinary link-free source and a separate system backup. Confirm the source against the native machine location and host record. The comparison copy inherits the backup parent's security.

```powershell
$source = 'C:\ProgramData\clc-example'
$backup = 'D:\ProtectedBackups\example-dev-before-move'
if (Test-Path -LiteralPath $backup) { throw 'Choose a new backup directory.' }
& "$([Environment]::SystemDirectory)\robocopy.exe" $source $backup /E /COPY:DAT /DCOPY:DAT /XJ /SL /R:0 /W:0 /NFL /NDL /NP
if ($LASTEXITCODE -gt 1) { throw 'Inspect the comparison copy locally.' }

$move = @{
    ApplicationId = 'example'
    TargetId = 'example-dev'
    ExpectedRuntimeAccount = 'EXAMPLE\portal-worker'
    BackupRoot = $backup
}
./tools/Move-ClcDeploymentLayout.ps1 @move -Operation Preview
```

## Review and apply

Preview is read-only. Check source, destination, site, pool, deployment status and interruption status. The utility accepts matching host v3 and state v2, a matching SpecificUser or an undeployed initial ApplicationPoolIdentity, and a stopped dedicated site and pool. Only an unbound site can report Unavailable.

Administrators own [filesystem policy](contracts.md#runtime-access-policy), including confidentiality and protection of both backups, records and sibling applications. Review inherited write access on the shared parent and restrict untrusted writers. The utility does not check owners or writer lists or certify ACLs on the parent, backup, Deployment or Inbox. A matching comparison copy establishes content agreement only. The separate protected system backup and maintenance confirmation remain required.

The utility compares ordinary files by path, length and SHA-256, including state, attempts, binaries, configuration, keys, logs and extra data, and checks the directory inventory. It handles the empty lock and v3 host path separately. It rejects conflicting roots, links, unsafe names, an unwritable host record and IIS overlap. Apply can still fail if Windows denies a required operation such as adding missing traversal rights or renaming the tree. Nonstandard redirects require an independently reviewed storage plan. Preserve those targets and use a restored, direct, link-free copy in a disposable rehearsal before scheduling a move. Never automatically merge underscore-style or `-legacy` directories. Their selection, validation and retirement belong to the operator and consumer.

```powershell
# Confirm the original backup, exclusive maintenance and stopped writers first.
./tools/Move-ClcDeploymentLayout.ps1 @move -Operation Apply -MaintenanceConfirmed
```

Apply takes the commissioning mutex and target lock. It parks `Deployment\host.json` as `layout-<backup-digest>.pending` and flushes it before moving the whole directory. Both toolkits require the host record. The lock closes only for the NTFS rename and reopens at the destination. Existing owners, ACLs and inheritance stay in place. The utility adds missing directory-only traverse and metadata grants to the shared parent and application root. It verifies retained data and changes only the IIS root virtual directory path, reloads IIS and republishes the verified host record last. It leaves startup disabled. No configuration conversion, credential change, site recreation, release activation, key rotation or recursive cleanup occurs.

## Interruption and rollback

Keep writers stopped and preserve the parked file, paths and original backup. Repeat Preview with exactly the same inputs. An interrupted move can have the tree on either side and IIS pointing at either canonical path. Repeat Apply to finish. If the final flush was uncertain, Preview and Apply verify the result, reporting `AlreadyComplete` on a completed move. Do not edit markers, copy over a tree or rerun Initialize. If neither or both trees exist, proof differs, or the backup is missing, stop and reconcile from protected recovery media.

**Before reopening writes**, reverse the same verified move if necessary.

```powershell
./tools/Move-ClcDeploymentLayout.ps1 @move -Operation Preview -Rollback
./tools/Move-ClcDeploymentLayout.ps1 @move -Operation Apply -Rollback -MaintenanceConfirmed
```

Rollback restores the flat path, original host bytes and IIS physical path. Additive grants remain. Restore the old workflow pins, compatible binaries, service and collector paths and prior startup settings. Validate with the old toolkit and confirm exact prior readiness before reopening traffic.

**After data, settings or deployment history change**, automatic reversal refuses mismatched evidence. Preserve the new tree and records. Resolve pending attempts on their current layout. Prefer a compatible repair-forward. Never activate flat-only backup binaries against nested data. For disaster recovery, rehearse restoring the protected pre-cutover files, permissions, IIS configuration and old pins together on an isolated server. Reconcile subsequent writes, key changes, external state and release ordering with owners before any authorized restore. Preserve newer receipts separately and prevent stale release retries. A normal application restore covers only `Application`.

## Activate and verify

1. Compare the site ID, pool, credentials, tuning, HTTP and SNI bindings and certificates against the maintenance inventory. Complete outstanding [ConfigureHttps and certificate steps](setup-guide.md#enable-https-on-a-managed-host) for undeployed targets. Confirm runtime reads, key access, logging and isolation of Deployment and Inbox.
2. Keep flat-only binaries stopped. Use the reviewed standard pins for Validate and the first authorized compatible release. Verify exact local HTTPS application, tag, commit and environment, the new receipt and [client acceptance](iis-verification.md). Restore the intended operational startup policy.
3. Update workers and collectors before restarting them. For two conventional writers use `Logs` and `Logs\Worker` with separate retention. Verify decryption, log rotation, collector offsets and service health. Monitor filesystem writes through a full scheduled cycle. Confirm no flat root reappears and recorded legacy sources receive no new writes. Stop and investigate any divergence. Retire obsolete copies only under separate authorization.

## CLC API

For the historical installation keep `api`, `api-dev`, `api-production`, the flat `clc-api` root and their pins together. Do not run this utility for the identity change. Moving `api` unchanged would produce `clc-apps\api`. Commissioning `clc-api` on an old pin would produce `clc-clc-api`.

The current identity is `clc-api`. Its new standard root is `clc-apps\clc-api`. Coordinate consumer identity, assembly and release metadata, validator, readiness, authenticated producer and pinned callers, GitHub policies and environments, IIS resource names, runtime accounts, data and key protection. Rehearse on isolated storage. Freeze the old routes and retain all old receipts unchanged. Provision the new identity explicitly with its own records and authorized first release, migrate approved persistent data, verify readiness and client continuity, then switch traffic. Keep the old site and bindings recoverable without simultaneous writers or binding conflicts. Reverting requires the old consumer, storage, IIS routing and environment protections together, with reconciliation of intervening writes.
