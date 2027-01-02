# Clc.Deployment

Clc.Deployment packages qualified ASP.NET Core applications and deploys them to dedicated IIS sites on Windows Server 2022. An authorized release tag starts the build and publication. For DEV and stable tags, the pinned workflow sends the exact published package to the channel’s [shared Windows runner group](docs/github-setup.md#5-register-deployment-runners). Beta and release-candidate tags publish artifacts for qualification and distribution.

The runner stages the package, runs any application-supplied configuration validator, stops IIS and verifies worker exit, backs up the installed application, and replaces the binaries. It records success after the expected application, release, commit, and runtime environment report ready over local HTTPS.

Use one native ProgramData directory (`clc-apps\<application-id>`) and a dedicated IIS site and one-worker pool per application and server. Keep DEV and Production on separate servers. The toolkit replaces only `Application`. Operational configuration, keys, logs, and other persistent data belong outside that directory. Administrators manage IIS, access, credentials, certificates, and deployment inputs.

**Filesystem permissions are administrator-managed.** On trusted hosts the toolkit sets [secure defaults](docs/contracts.md#runtime-access-policy) on new directories. It preserves existing owners, inheritance and permissions, adding only missing directory-local traversal and metadata grants during setup or migration. Protect sibling applications, deployment records and backups. Validate checks deployment prerequisites. It does not certify filesystem security.

**Upgrading an existing server?** Keep flat and previous nested installations on their compatible toolkit and consumer pins until a [coordinated storage migration](docs/programdata-migration.md). This revision uses only the lowercase nested path, including `clc-apps\clc-api` for ID `clc-api`. Beta.27 uses `clc\<application-id>`. Never rename or adopt unrelated `CLC` storage. Adoption does not move files or convert history.

Start with [IIS application onboarding](docs/github-setup.md#onboard-an-iis-application). CLC provisions GitHub controls through [clc-github-policies](https://github.com/clcdpc/clc-github-policies). Independent provisioning is supported. Keep branch and tag protection wherever available. See [private repository compatibility](docs/github-setup.md#private-repository-compatibility) for the explicit administrator opt-in.

The [optional GitHub diagnostic](docs/github-setup-check.md) checks settings. [Consumer verification](docs/shared-release-orchestration.md#verify-a-consumer) checks workflow integration and packaging. Follow the [host setup guide](docs/setup-guide.md) and [deployment and recovery guide](docs/deployment.md) for IIS. See the [PowerShell contracts](docs/contracts.md) and [ASP.NET Core integration](docs/aspnetcore-integration.md).

Set the optional [CLC_HOSTNAME](docs/setup-guide.md#choose-https-settings) in each GitHub target environment to create HTTP on port 80 and SNI HTTPS on port 443. The toolkit assigns an eligible installed certificate when available. Otherwise, complete [manual certificate provisioning](docs/setup-guide.md#provision-a-deferred-certificate) before Validate. Deployment readiness always uses HTTPS.

**Preparing toolkit v0.1.0-beta.28.** This toolkit-only candidate supports the published `Clc.Deployment.AspNetCore` packages `[0.1.0-beta.25]` and `[0.1.0-beta.26]`. After publication, [upgrade the toolkit pins](docs/shared-release-orchestration.md#upgrade-a-pin) together. Keep a supported exact companion. Coordinate a published Clc.Configuration version that resolves `clc-apps` and refresh affected consumer locks before commissioning. The pinned toolkit owns the [compatibility declaration](src/Clc.Deployment/compatibility.json).

Use an [immutable checkout or verified toolkit distribution](docs/installation.md). Application packages use contract 4. Toolkit distributions use format 4. [Release details](docs/releasing.md)

The SSRS Web pilot completed managed DEV deployments [dev.3](https://github.com/clcdpc/ssrs-web/actions/runs/48892177537) and [dev.4](https://github.com/clcdpc/ssrs-web/actions/runs/51609135729) on earlier pins. Beta.28 live host, recovery and consumer acceptance are **NOT RUN**.
