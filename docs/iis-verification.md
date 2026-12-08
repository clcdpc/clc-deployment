# Windows Server 2022 and IIS acceptance

Live target commissioning and SSRS Web integration and acceptance remain **NOT RUN**. The disposable hosted Windows Server 2022 foundation job exercises native commissioning separately. The server and application owners coordinate live checks on the approved isolated target. Capture operating system and Hosting Bundle versions, toolkit commit, expected release identities, safe result codes, site and pool state, worker counts, and attempt IDs. [Hosted qualification](testing.md)

| Check | Required observation |
| --- | --- |
| Initialization Preview | Exact canonical root and IIS settings, with no filesystem or IIS changes |
| Initialize | One dedicated site with the requested bindings and `Stopped`, or an unbound site with the documented state allowance. The pool reports `Stopped`, zero workers and disabled automatic startup on both resources. Both deployment records exist. |
| Commissioned settings | Verify the recommended fresh ACLs, the configured account and required effective access, HTTPS registrations and certificates, pool environment, site authentication, ANCM and lifecycle policy. Verify that Validate accepts functionally sufficient administrator-managed grants and that repeated initialization preserves ACLs and ownership. |
| Remaining provisioning | The administrator completes any deferred identity, bindings or configuration and configures external dependencies. |
| Read-only validation | ReadyForFirstDeployment with the configured site and pool still stopped |
| First tagged release | Correct source/target, readiness matching release and configuration, Started site and pool, one worker, both auto-start flags enabled |
| Routine upgrade | Verified prior inventory in the retained backup and intact external configuration, keys and logs |
| Failed deployment | Test release passes validation and fails readiness. Check for an unresolved attempt, the previous release or an empty first-install state in the current release record, and the observed IIS state in the cleanup result |
| Explicit recovery | Verified previous bytes and readiness, or an empty stopped first-install state. The failure and recovery reason remain recorded |

On an isolated qualification server, exercise two SNI names sharing port 443 and one nonstandard HTTPS port. Confirm the discovered addresses and certificate selections. With one valid alias temporarily unreachable, verify both readiness stages report it locally and deployment and prior-release recovery still verify the other endpoint. Test an untrusted chain, mismatched or expired certificate, missing private key, and a competing wildcard listener. Confirm read-only validation blocks each case. Change a binding during an attempt and verify drift prevents success. Add or remove a secondary hostname between attempts and compare the original host record bytes. Exercise schema 1 with its historical URL and schema 2. Record all outcomes as NOT RUN until observed.

During a cutover, verify deployment and prior-release recovery against an explicit local IP and a wildcard while client DNS still points to the old server. With the old server healthy and the local application unhealthy, expect local activation to fail. Check client-facing routing separately after the DNS change. Exercise the configured service account with the actual IIS worker groups and confirm that an inherited group deny on config or log access blocks validation. Exercise interrupted replacement, path drift and corrupt backups within the agreed scope. Leave unsupported or unobserved scenarios marked NOT RUN. Preserve evidence with application secrets and raw validator output excluded. [Deployment and recovery runbook](deployment.md)
