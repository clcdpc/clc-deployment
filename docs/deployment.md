# Deployment and recovery

## Routine deployment

For a [toolkit-only upgrade](shared-release-orchestration.md#upgrade-a-pin) retain a supported companion. Regenerate locks when a coordinated Configuration upgrade changes the dependency graph. A retry uses the exact original publication. Changing tooling does not requalify or rewrite an older release.

Use the toolkit pin matching the layout throughout deployment and recovery. This revision reads only `<CommonApplicationData>\clc-apps\<application-id>`. For an interrupted storage move, keep writers stopped and follow the [migration procedure](programdata-migration.md) before using normal recovery. A release built for flat storage or the previous `clc` parent can fail or write to the old path even after its files have been restored. Confirm path compatibility before activating any prior release.

1. For a new target, [commission the host](setup-guide.md) and provision application configuration and dependencies. Keep existing managed records for upgrades.
2. Run `Test-ClcDeploymentHost` or the consumer's **Validate** workflow from `master` under the [repository protection policy](github-setup.md#private-repository-compatibility). Resolve its findings.
3. Push an authorized DEV or stable release tag using the [release workflow](shared-release-orchestration.md). The workflow qualifies the exact output, publishes it immutably, and deploys it to the selected target.
4. Verify the workflow's readiness result, successful receipt, and application-specific acceptance. Check client-facing DNS and authentication from the usual client route. [IIS acceptance checklist](iis-verification.md)

The workflow logs staging, optional application validation, shutdown, backup, installation, startup and readiness. It reports known errors without copying raw validator output, application configuration, or secrets into the log. The successful receipt in `Deployment\state.json` records the tag, source commit, archive digest, build run and attempt, toolkit identity, timestamp and backup attempt.

## Filesystem access during deployment and recovery

Administrators protect deployment records, backups and other elevated inputs and maintain [worker and sibling isolation](contracts.md#runtime-access-policy). Validate checks deployment-token creation access on Deployment and probes the lock. It does not certify ACLs or worker permissions. Deployment and recovery leave administrator-managed permissions in place. A denied lock, read, write, rename, replacement or verification still blocks the operation.

For access failures, check the reported path, deployment token, attributes, open handles and free space. Preserve the attempt and its backup. Resolve the cause before choosing a retry or recovery below. For startup errors, check effective runtime permissions under the pool identity and follow [access troubleshooting](setup-guide.md#troubleshoot-access-failures).

## HTTPS checks and renewal

With `CLC_HOSTNAME`, Validate and deployment preflight check the [standard binding](setup-guide.md#choose-https-settings) and the certificate currently bound to the recorded site. An unassigned or unsuitable certificate blocks both operations. HTTP may remain or be removed by the administrator. It never satisfies readiness. During startup only `https://<hostname>/health/ready` can establish readiness. The TLS name and HTTP Host stay intact while the connection uses a local address. A healthy alias cannot satisfy this check. Verify public DNS and the client route separately.

Renewal and IIS assignment remain external, for example through administrator-managed win-acme. Validate, deployment and recovery never replace certificates. A newer certificate in the store alone has no effect. Any compliant replacement is accepted without changing GitHub or deployment records. For an expired, missing or untrusted certificate, check the bound hash in IIS and HTTP.sys, private key, dates, DNS SAN and local chain. Correct the binding or environment setting, run Validate and retry the published release.

## Retry and recovery

| Last operation | What to do |
| --- | --- |
| Download, verification, staging, or optional validation failed | Correct the reported issue and rerun the failed deployment job. Preparation leaves the installed application intact. |
| IIS shutdown or backup failed before replacement | Check IIS state and the reported path. The toolkit tries to restore the prior site and pool state. An interrupted shutdown with intact files can be reconciled during a normal retry. |
| Replacement or readiness failed | Preserve `Deployment\state.json`, the attempt directory and its verified backup. Confirm the site and pool are stopped. Restore the previous application or explicitly repair forward. |
| Final record could not be confirmed | The toolkit attempts to disable automatic startup, stop the site and pool, and confirm worker exit. Inspect the stored receipt, pending cutover, and IIS status. Preserve the records and backup while resolving the storage error. |

For HTTPS failures, `TlsFailure` warrants checking the hostname, certificate chain, private key and HTTP.sys listener. `LocalConnectionFailure` warrants checking the binding and active addresses. `IdentityMismatch` means the response differed from the expected application, tag, commit or environment. Check IIS and application startup logs for HTTP 500 or 503. To test local routing while DNS still points at the previous server, use `curl.exe --noproxy "*" --resolve portal.example.org:8443:192.0.2.10 https://portal.example.org:8443/health/ready` with the real binding. Keep TLS verification enabled.

### Restore application files

Use elevated PowerShell on the affected server with the pinned toolkit and the identity and runtime inputs used for Validate. Omit `Hostname` from the restore splat so a changed environment setting cannot block recovery. Restore retains local binding discovery and exact prior-release readiness. A repair-forward is a deployment and takes `Hostname` as usual. Read the unresolved attempt ID from the state record or deployment failure. Confirm that the previous application works with the current persistent data and dependencies. Then run:

```powershell
Restore-ClcIisDeployment @hostInputs -AttemptId '<attempt-id>' -Reason 'INC-123'
```

The toolkit verifies the backup, keeps independently stored files whose ordinary contents already match it, and verifies ordinary file contents and directory structure before activation. See the [file verification contract](contracts.md#release-and-readiness-formats) for the treatment of named NTFS streams. Restore requires in-process hosting and exact readiness before clearing a previous release's pending cutover. If the hosting model of a running application cannot be confirmed, stop the site and pool and independently verify the application process has exited before retrying. On a first install with no successful receipt, restore returns the original files and leaves IIS stopped. Beyond the application files, follow the application's recovery procedures for databases and other persistent resources.

### Repair forward

An operator can authorize a repair from the same immutable package after correcting the underlying problem, or use a newer qualified release. Obtain the archive, its expected SHA-256, tag and source from the authorized publication. Supply those normal deployment inputs and the unresolved ID.

```powershell
Invoke-ClcIisDeployment @deploymentInputs -RepairFromAttempt '<attempt-id>'
```

The repair verifies and retains the original backup. The latest successful version rejects older queued deployments. A retry at the same version requires identical bytes. The latest successful version remains the ordering boundary after restoring a failed cutover.

### Retain evidence

Keep the current records and any unresolved attempt. Completed attempt directories may contain staged packages, previous application files and retained failure information. Review retention in an exclusive maintenance window, after the runner and manual invocations have stopped. Preserve the backups needed for operational recovery and carry out cleanup under the host's retention policy.
