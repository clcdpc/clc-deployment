# Windows Server 2022 and IIS acceptance

The disposable CI runner exercises native commissioning and the IIS lifecycle with a test application. Exercise the consumer and its dependencies separately on the approved target. Live candidate DEV and Production acceptance are **NOT RUN** until observed. [Automated qualification](testing.md)

| Check | Expected evidence |
| --- | --- |
| Preview | Expected organization group, server, application environment, directory, site and pool. IIS and disk unchanged. |
| Initialize | Dedicated stopped site and pool with no workers or automatic startup, except the unbound-site state allowance. Fresh records and expected directory grants. |
| Hostname commissioning | Expected SNI binding and certificate expiration. On a deferred host, ConfigureHttps leaves it stopped, preserves records and credentials, and is a no-op on repeat. Validate and deploy use only the requested hostname. |
| Existing-host adoption | Matching site, pool, runtime account, bindings and access retained. Fresh deployment records. |
| First release and upgrade | Exact local HTTPS readiness, successful receipt, one worker and automatic startup. Upgrade backup and persistent configuration, keys and logs retained. |
| Preparation failure | Reported reason, intact prior application, and a normal retry after correction. |
| Interrupted replacement | Unresolved attempt and verified backup. Explicit restore or qualified repair-forward. |
| Client acceptance | Correct DNS and certificate, application authentication, external configuration, key use, logs and dependencies. |

Check the reported toolkit commit, tag, source SHA-256, runtime environment and the corresponding workflow run. Protect secrets and raw application logs when recording evidence. [Deployment guide](deployment.md)
