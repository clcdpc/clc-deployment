# Deployment and explicit recovery

Run [setup and host validation](setup-guide.md) on each target. Use the [six-command reference](contracts.md) for parameters.

## Routine deployment

GitHub-hosted jobs build, test and publish the application. The dedicated Windows job verifies the protected tag, exact source, successful producer and artifact against GitHub metadata. Pass the resulting expected ZIP digest and source identity to the toolkit. The archive itself supplies no trust to the caller.

```powershell
Invoke-ClcIisDeployment @hostInputs -ArchivePath $verifiedArchive -ExpectedSha256 $trustedSha256 `
    -ReleaseTag $trustedTag -ExpectedSourceCommit $trustedCommit -ExpectedRepository $trustedRepository
```

The engine checks target and package identity and obtains the exclusive target lock. It confirms local state, verifies the live managed inventory, checks the current and future backup paths, and checks space for staging. It durably writes the Preparing journal and exact manifest before publishing the pending attempt and high-water tag. It then stages the candidate and runs the application validator. It disables IIS automatic startup for the replacement interval and stops the site and pool. The stop observation allows the pool's shutdown timeout plus five seconds, bounded from 60 to 605 seconds. With zero workers, the engine verifies a complete backup and installs only managed application files. It starts the configured pool and site, checks exact release readiness and final hashes, enables automatic startup, and publishes current state.

After staging and validation, the engine checks free space again before disabling startup or stopping IIS. It budgets a complete previous-release backup and the largest candidate and previous files on the deployment volume, so a retained replacement temporary file can coexist with a recovery temporary file. On the live volume it budgets both complete payloads, taking no credit for files that replacement or recovery might remove. Requirements on the same volume are added together. The second check excludes the already allocated stage.

Each estimate rounds every file's manifest length up to a whole allocation unit on its destination NTFS volume and allows another 4 KiB per file for metadata. Each directory gets at least one allocation unit or 4 KiB, whichever is larger. Each destination volume also gets a 16 MiB margin for records and filesystem overhead. Quotas and concurrent disk use can change the available space. These checks reserve no space. If a later write fails, inspect the pending attempt and use the recovery procedure below.

Preflight validates every configured binding and its certificate. The attempt records its approved binding configuration in memory and rechecks it through startup and final verification. Configuration drift blocks completion. A successful recheck refreshes the eligible local addresses for subsequent probes. Between attempts administrators can add or remove aliases without reinitializing the host.

Both startup checks probe every validated HTTPS binding at `/health/ready`. An explicit binding uses its assigned local IP. A wildcard uses active local unicast addresses in its address family, or either family for IIS All Unassigned. After an unsuccessful round, the next round starts with the next approved local address, within the same deadline. The connection keeps the binding port, HTTP Host, TLS SNI, certificate hostname, platform trust and online revocation checks. Up to 16 bindings share a five-second concurrent request budget per round and a two-minute deadline per check. One exact application, release, source, runtime and configuration response with the site and pool started and one worker is sufficient. A valid unreachable alias is counted in the successful result. An invalid binding blocks preflight, and zero verified endpoints fails activation.

During cutover, inspect the protected attempt directory's deployment or recovery readiness JSON for the hostname and classification. For `LocalConnectionFailure`, compare the binding with the active adapter addresses and HTTP.sys listener on that port. For `TlsFailure`, check the certificate selected for the hostname, its SAN, chain, private key and revocation availability. For `IdentityMismatch`, compare the local release, source, runtime and configuration revision with the attempt. A `Timeout` can occur during connection, TLS or response reading. To exercise the same route from the server, run `curl.exe --noproxy "*" --resolve portal.example.org:8443:192.0.2.10 https://portal.example.org:8443/health/ready` with the actual hostname, port and local IP. Keep certificate validation enabled. The workflow reports aggregate counts. Verify client-facing DNS and every intended hostname separately during live acceptance.

Older tags and changed bytes under an already recorded tag are rejected. An exact same-tag retry can run the full lifecycle when no attempt is pending. Recovery retains the highest selected tag even when files return to an earlier release. An unrelated file, unverified backup, or unsafe sharing or path observation stops the operation.

## Operator procedure

1. Inspect the failed attempt ID, local attempt directory, and reported site, pool, worker, and startup state. Preserve the state, logs, staged files, and backup. Avoid competing IIS, filesystem, or deployment changes while investigating.
2. Check application configuration, persistent keys and external systems with the application owner. Deployment and recovery check key-store ACLs for the pool account before application validation. For a rejected key path, follow the [provisioning instructions](setup-guide.md#3-configure-the-stopped-site-and-pool). The application validator checks configuration and key compatibility. Database and external-state recovery require their own procedure.
3. Use the exact unresolved attempt and a nonsecret reason when the retained evidence supports file recovery.

```powershell
Restore-ClcIisDeployment @hostInputs -AttemptId $failedAttempt -Reason 'incident-123'
```

With a prior release, recovery verifies its manifest, the live contents and any recorded backup. If replacement could have started, it requires the verified backup. Otherwise it can validate the intact live release. Recovery checks the prior release against current external configuration and the recorded key-store compatibility identity. A failed first deployment can recover to an empty, stopped application with automatic startup disabled. Config, Keys, Logs, and external dependencies stay outside file recovery.

While `attempt.json` shows `PreparingRecovery` and `before-recovery.json` is absent, configuration rejection, malformed validator output and a key-store mismatch can be corrected. Rerun the same pending attempt ID. The toolkit checks validator exit before starting another preparation and retains each superseded preparation in a `prep-*.json` file. Before launch, it writes the recovery validator intent and flushes the deployment volume. `Clc.RecoveryIntentUnconfirmed` stops recovery before launch. Preserve the journal and check the deployment volume. A recorded launch intent without a process identity requires manual reconciliation. For a recorded PID and creation time, wait for that exact process to exit. If the toolkit cannot establish exit, preserve the journal and reconcile the process on the host.

The toolkit checks for journal space before preparation and checks current free space again immediately before committing recovery. If files need restoring, allow for the complete previous inventory on the application volume and the largest previous file as `restore.tmp` on the deployment volume. Existing mixed files receive no deletion credit. The backup and any retained `replace.tmp` already occupy space. The same allocation rounding, metadata overhead and 16 MiB per-volume margin described above apply. Shared volumes carry the combined requirement. An intact prior release or a restore to empty needs only the deployment-volume margin for records. For `Clc.InsufficientStorage`, bring free space on the named volume up to the reported requirement, preserve the attempt and retry.

**Recovery commits when `before-recovery.json` is published and the deployment volume flush succeeds.** The file contains the original failed deployment record. The engine then records `Recovering` before changing IIS or application files and verifies prior-release readiness before publishing success. `Clc.RecoveryCommitUnconfirmed` stops recovery before IIS changes. Preserve any visible marker and check the deployment volume. For an attempt still listed in `state.pending`, reconcile manually if the marker exists or the journal shows `Recovering` or `Restored`. This includes interrupted recoveries from older toolkits. Unknown files, uncertain workers and missing required backups also require investigation.

A pending attempt blocks ordinary deployment. Individual file publication is atomic on the application volume. A reboot or later storage failure can still interrupt replacement. If final state publication cannot be confirmed, the engine preserves the journal and attempts to disable startup and stop the site and pool. Once storage is readable, inspect the state, journal and actual IIS status. Never remove the lock or rewrite a pending record to bypass these checks.

## Completed-attempt housekeeping

Each attempt keeps its own staged candidate and previous-release backup for verification, failure investigation and explicit recovery. These copies accumulate across releases and retries.

1. Schedule a maintenance window, disable the dedicated deployment runner, wait for active jobs to finish, and exclude manual deploy and recovery commands for the entire window. If exclusive access cannot be established, defer housekeeping.
2. Read `Deployment/state.json` and the relevant `attempt.json` journals. Defer cleanup while any attempt is pending. Its stage, backup and diagnostics may be needed to establish what happened and which bytes can be restored. An unreferenced Preparing directory can also be evidence of interrupted initialization.
3. For an attempt confirmed successfully deployed or explicitly restored by its completion result and records, remove only its `stage/` and `backup/` payload directories after incident evidence has been retained. Keep the attempt directory, exact `manifest.json`, `attempt.json`, `before-recovery.json` when present, readiness reports and all other evidence. Keep `host.json`, `state.json` and `deployment.lock`. Future deployments verify the current release against its retained manifest and make a fresh backup of live files.
4. Leave uncertain and orphaned attempts intact for investigation. End the maintenance window and re-enable the runner.
