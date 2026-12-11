# Shared GitHub Actions release workflows

Pin all reusable workflows to the same immutable Clc.Deployment commit. Use the [conventional](examples/shared-conventional-build.yml) or [prequalified](examples/shared-prequalified-build.yml) build example, and the [publication/deployment chain](examples/shared-application-deploy.yml). Configure the consumer's `.clc/release.json` with contract 3, the exact producer and shared revision, `master` as the protected integration branch, and the required `devRuntimeEnvironment`. [Example configuration](examples/shared-release.json)

GitHub-hosted runners build or package the prequalified output, verify compiled identity, and publish an immutable tagged release. DEV `vX.Y.Z-dev.N` tags can point to authorized commits outside master. Stable `vX.Y.Z` tags require protected master ancestry.

The conventional build qualifies and publishes a framework-dependent `win-x64` application on Windows x64. With SDK 10.0.403, generate and commit the dependency lock for the application and each configured test project using `dotnet restore <project> --use-lock-file --runtime win-x64 -p:Configuration=Release -p:SelfContained=false`. Use the same settings for both projects. Tests can reference the application directly. Before either restore, the workflow checks the lock NuGet selects for each project, including a configured `NuGetLockFilePath` or a project-specific lock filename. The release manifest records the SHA-256 of the selected application lock. When a test project is configured, its VSTest TRX results must record at least one passing test.

For prequalified output, the consumer's qualifying build identifies the application lock used by its restore. Set `<NuGetLockFilePath>release.lock.json</NuGetLockFilePath>` in the application's `.csproj` to use a custom lock while referenced projects keep their own lock settings. The example uses the same SDK and properties for NuGet's restore graph and locked restore. It checks that the selected application's lock has the same SHA-256 before and after restore, then passes that digest to `New-ClcApplicationPackage.ps1 -DependencyLockSha256`. A neighboring `packages.lock.json` can belong to another restore. Consumers without lock evidence can omit the parameter and contract 3 will record `dependencyLockSha256: null`, even when that file exists. [Prequalified workflow example](examples/shared-prequalified-build.yml)

Hosted package creation, artifact extraction for package inspection, and toolkit distribution verification use a new writable NTFS directory. The selector checks the opened directory and its ancestors, tries `RUNNER_TEMP` first, and falls back to the runner account's Windows LocalApplicationData known folder. For prequalified builds, publish the qualified web tree directly to selected NTFS storage before calling the packaging script. The hosted VM owns the scratch directory's lifetime. [GitHub runner storage announcement](https://github.com/actions/runner-images/issues/15315)

| Release tag | Deployment channel | Deployment target ID | GitHub environment | ASP.NET Core runtime environment |
| --- | --- | --- | --- | --- |
| `vX.Y.Z-dev.N` | DEV | `<application-id>-dev` | `<application-id>-dev` | `devRuntimeEnvironment` |
| `vX.Y.Z` | Production | `<application-id>-production` | `<application-id>-production` | `Production` |
| `vX.Y.Z-beta.N` or `vX.Y.Z-rc.N` | Artifact-only | — | — | — |

The tag selects the channel, which identifies the dedicated server target and the GitHub environment that governs its job. The runner labels are `self-hosted`, `Windows`, `X64`, and the target ID. The ASP.NET Core runtime environment controls application behavior on that server. For DEV, the workflow reads it from the authenticated `.clc/release.json` at the tagged revision. Use `Production` for the SSRS Web DEV pilot or explicitly select `Staging` for an application that expects it. Set the host's runtime environment to match.

The hosted routing job verifies the producer and GitHub Actions artifact digest, inspects the package and matches its SHA-256 to the immutable GitHub release asset. The Windows deployment job repeats these checks and invokes Clc.Deployment with the authenticated release digest. Set `CLC_RUNTIME_ACCOUNT` exclusively in the target environment. Deployment verifies the configured IIS pool identity against that account. Keep credentials and application configuration on the host. The infrastructure administrator protects the pinned toolkit checkout and all inputs consumed by the elevated deployment job and validators. Application build and test execution happens on GitHub-hosted runners. [Windows host trust and access](contracts.md#runtime-access-policy)

## Commissioning workflow

The commissioning example admits manual dispatches from protected `master` on a GitHub-hosted job. That job rejects a dispatch if either commissioning variable resolves to a nonempty value in its GitHub `vars` context. Verify removal of every repository and organization definition of both variables, including empty definitions, even if admission succeeds. The dedicated Windows job uses the ordinary target environment, runner labels and concurrency group. Its `deployment: false` setting keeps deployment history for tagged application releases. It reads consumer configuration from the exact dispatch commit and invokes the commissioning script from the pinned toolkit checkout. Keep the environment open to authorized tagged deployments with **Deployment branches and tags** set to **No restriction**. [Commissioning example](examples/shared-host-commissioning.yml) · [Deployment environments](github-setup.md#4-create-deployment-environments)

Both jobs use `queue: max` and `cancel-in-progress: false` for the shared per-application, per-target group. One operation runs at a time and up to 100 requests can wait. GitHub cancels additional requests when that queue fills. Deployments still use release sequencing checks because jobs can reach the queue in a different order from tag creation. Older immutable workflow revisions keep their original queue policy. [GitHub concurrency](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)

Select Preview, Initialize or Validate. Preview and Initialize take application defaults from `.clc/release.json`. The target environment supplies `CLC_RUNTIME_ACCOUNT` and optional `CLC_HTTPS_BINDINGS`. Dispatch can override the IIS names independently or replace the complete binding list. Fresh Initialize assigns the recommended runtime ACLs. Set the pool credentials locally in IIS Manager and verify the account's effective Windows logon right before Validate. Validate uses the recorded IIS names, expected account and routed environment to check configured identity and deployment-token access. IIS startup and exact readiness exercise the actual worker. The administrator maintains runtime ACLs and the consumer verifies application-specific dependencies during acceptance. Summaries show planned or observed settings, each certificate selection, sanitized findings and remaining actions. [Settings and precedence](contracts.md#consumer-release-configuration-contract-3) · [Pool identity setup](setup-guide.md#3-configure-the-stopped-site-and-pool)

### SSRS Web adoption

After `v0.1.0-beta.18` is published and approved for adoption, update the three reusable release workflow pins, the commissioning checkout and `orchestration.sharedRevision` together to its exact released commit. Use the exact released `Clc.Deployment.AspNetCore` version `0.1.0-beta.18` and regenerate the affected dependency locks with the release build's SDK and restore properties.

Update consumer compatibility assertions, tests and operational documentation for the new pin and the deployment-token preflight checks. Retain target variable isolation, local credential management, protected `master` admission, deployment history and the shared per-target queue. [Commissioning example](examples/shared-host-commissioning.yml)

After adoption, run read-only **Validate** from protected `master` for `ssrs-web-dev` on the existing initialized DEVWEB host. Keep its IIS site and pool, namespace, ACLs and owners, deployment records, external configuration, keys and logs in place. Check the reported identity and deployment access and complete the existing HTTPS certificate prerequisites. After `ReadyForFirstDeployment` and deployment authorization, use the first managed deployment and application acceptance to verify the actual worker. DEVWEB validation and consumer acceptance with beta.18 are **NOT RUN**. [Existing managed hosts](setup-guide.md#existing-managed-hosts)

Keep `devRuntimeEnvironment: "Production"` in `.clc/release.json`. Production routing already selects `Production`. Keep these commissioning defaults for subscriptions-enabled installations.

```json
{
  "commissioning": {
    "ancmShutdownSeconds": 60,
    "lockAncmShutdown": true,
    "poolShutdownSeconds": 90,
    "poolIdleSeconds": 0,
    "poolStartMode": "AlwaysRunning",
    "preloadEnabled": true,
    "applicationInitializationEnabled": true
  }
}
```

For installations without subscriptions, use the two ANCM settings and select other lifecycle settings as needed. Keep SSRS Web's application-host and Hangfire budgets at 45 and 30 seconds in the app. The published `web.config` must inherit the locked ANCM attribute. Install `Web-AppInit` on hosts that use preload and Application Initialization.

For fresh SSRS Web commissioning, use `ssrs-web-dev` and `ssrs-web-production` as the target IDs, runner labels and GitHub environments. Set `CLC_RUNTIME_ACCOUNT=clcdpc\ssrs-web` in each environment and optionally set each target's `CLC_HTTPS_BINDINGS`. Remove repository and organization definitions of both variables, including empty definitions. Set the pool password locally and provision reviewed `Config\application.json`. SSRS, SQL, Entra, mail, DNS, certificates and application acceptance remain with the consumer and infrastructure owners. [Deployment environments](github-setup.md#4-create-deployment-environments) · [Pool identity setup](setup-guide.md#3-configure-the-stopped-site-and-pool)

For a fresh target, dispatch Preview, review the plan, then dispatch Initialize. Complete the local pool credential setup, verify the account's effective Windows logon right and finish provisioning before dispatching Validate. Leave the override inputs blank to use the documented defaults. Use `Production` in place of `DEV` for the Production target.

```powershell
gh workflow run initialize-deployment.yml --repo clcdpc/ssrs-web --ref master -f target=DEV -f operation=Preview
gh workflow run initialize-deployment.yml --repo clcdpc/ssrs-web --ref master -f target=DEV -f operation=Initialize
gh workflow run initialize-deployment.yml --repo clcdpc/ssrs-web --ref master -f target=DEV -f operation=Validate
```

On the already initialized DEVWEB host, run only the read-only **Validate** operation. Apply any outstanding site-specific policy under the existing IIS maintenance procedure. [Existing-host procedure](setup-guide.md#existing-managed-hosts)

## Retrying a tagged workflow

When upgrading the toolkit pin, update all three consumer jobs together. Both package routes export `producer-run-id`, `producer-run-attempt`, and the upload action's `artifact-id`. Pass these package outputs to publication, then pass the successful publication's matching outputs to deployment. Both reusable workflows require the artifact ID. The examples show the numeric input conversions.

Use **Re-run failed jobs** after a publication or deployment failure when the original package job succeeded and its artifact is still available. Each stage verifies that exact run, attempt, job and artifact. An in-progress attempt must have no conclusion. A completed attempt may have concluded success or failure if the unique configured producer completed successfully. Other workflow conclusions block qualification. Publication can resume a compatible draft or preserve a matching immutable release.

If the producer failed, rerun it to produce a new artifact. If a successful producer's artifact expired or was deleted before publication, a full rerun creates a new attempt and embeds that attempt in the package. A draft can resume with a missing `release.zip`. Any other asset name or spelling requires inspection. After immutable publication, rebuilding changes the bytes and cannot replace the published release. Use the exact published archive and trusted release metadata through the direct API, or issue a new authorized tag. [Publication conflicts and time limits](releasing.md#publication-conflicts-and-time-limits)

After a deployment failure, inspect the target before retrying. An unresolved local attempt requires explicit recovery. Same-tag retries still require identical bytes and must satisfy target ordering. [Deployment and recovery procedure](deployment.md)
