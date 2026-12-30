# Clc.Deployment

Clc.Deployment packages qualified ASP.NET Core applications and deploys them to dedicated IIS sites on Windows Server 2022. An authorized release tag starts the build and publication. For DEV and stable tags, the pinned workflow sends the exact published package to the channel’s [shared Windows runner group](docs/github-setup.md#5-register-deployment-runners). Beta and release-candidate tags publish artifacts for qualification and distribution.

The runner stages the package, runs any application-supplied configuration validator, stops IIS and verifies worker exit, backs up the installed application, and replaces the binaries. It records success after the expected application, release, commit, and runtime environment report ready over local HTTPS.

Use one native ProgramData directory and a dedicated IIS site and one-worker pool per application and server. Keep DEV and Production on separate servers. The toolkit replaces only `Application`. Operational configuration, keys, logs, and other persistent data belong outside that directory. Administrators manage IIS, access, credentials, certificates, and deployment inputs.

Branch and tag protection is the default. See [private repository compatibility](docs/github-setup.md#private-repository-compatibility) for the administrator opt-in when GitHub cannot enforce those rules.

Start with the [consumer files and dependency locks](docs/shared-release-orchestration.md), then follow the [host setup guide](docs/setup-guide.md) and the [deployment and recovery guide](docs/deployment.md). See the [PowerShell contracts](docs/contracts.md), [ASP.NET Core integration](docs/aspnetcore-integration.md), and [GitHub release workflows](docs/shared-release-orchestration.md).

Use an [immutable checkout or verified toolkit distribution](docs/installation.md). Application packages use contract 4. Toolkit distributions use format 4. [Release details](docs/releasing.md)

The SSRS Web pilot completed managed DEV deployments [dev.3](https://github.com/clcdpc/ssrs-web/actions/runs/48892177537) and [dev.4](https://github.com/clcdpc/ssrs-web/actions/runs/51609135729) on earlier pins. Beta.23 live host, recovery and consumer acceptance are **NOT RUN**.
