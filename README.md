# Clc.Deployment

Clc.Deployment packages and deploys ASP.NET Core applications to dedicated IIS sites on Windows Server 2022. The lifecycle is **preview, initialize, complete the remaining application provisioning, validate, and deploy from protected GitHub tags**. Recovery is explicit.

Initialization defaults both IIS names to the application ID. Fresh initialization assigns recommended NTFS grants to the configured runtime account, configures IIS policy, and can bind existing HTTPS certificates. GitHub commissioning uses the existing target environment. An administrator sets the approved pool credentials in IIS Manager or supplies them locally during direct PowerShell initialization. The site and pool stay dormant before the first release. Deployment and recovery connect to the site's verified local bindings and require at least one exact release response. [Setup guide](docs/setup-guide.md)

GitHub controls release authorization. A GitHub-hosted runner builds, tests, and publishes the release. A dedicated Windows runner verifies the artifact against trusted GitHub metadata and deploys it. Each target has its own server and uses native ProgramData under `clc-<application-id>`. Releases replace only the `Application` tree. Configuration, Data Protection keys, and logs remain outside it.

Clc.Deployment assumes a trusted, administrator-managed Windows host. Preflight checks deployment prerequisites, the deployment token's access, and clear hosting configuration errors. The infrastructure administrator maintains IIS tuning, runtime permissions, and Windows ownership and protects the inputs to elevated deployments and validators. IIS startup, exact readiness, and application acceptance verify the running application. [IIS hosting checks](docs/contracts.md#iis-hosting-checks) · [Default permissions and access checks](docs/contracts.md#runtime-access-policy)

Start with the [setup guide](docs/setup-guide.md), then use the [command reference](docs/contracts.md), [deployment and recovery runbook](docs/deployment.md), and [shared workflow integration](docs/shared-release-orchestration.md). The [ASP.NET Core companion](docs/aspnetcore-integration.md) provides compiled release identity, application validation, and readiness.

Packages use contract 3 and toolkit distributions use format 4. Obtain an exact version from GitHub Releases or an authenticated immutable checkout. [GitHub releases](https://github.com/clcdpc/clc-deployment/releases) · [Toolkit acquisition](docs/installation.md) · [Maintainer release conventions](docs/releasing.md)

SSRS Web is the first intended consumer. Its workflow integration and live IIS acceptance remain **NOT RUN** in this repository.
