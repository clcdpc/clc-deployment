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

The hosted routing job verifies the producer and GitHub Actions artifact digest, inspects the package and matches its SHA-256 to the immutable GitHub release asset. The Windows deployment job repeats these checks and invokes Clc.Deployment with the authenticated release digest. Set `CLC_RUNTIME_ACCOUNT` as a target environment variable with the expected pool account name. Keep credentials and application configuration on the host. The checkout on the self-hosted deployment runner contains pinned shared toolkit code. Application build and test execution happens on GitHub-hosted runners.

## Commissioning workflow

The commissioning example admits manual dispatches from protected `master` on a GitHub-hosted job. The dedicated Windows job shares the deployment target, runner labels, and concurrency group, reads consumer configuration from that exact dispatch commit, and invokes the commissioning script from the pinned toolkit checkout. It uses the target's `-commissioning` environment with a single Branch rule for `master` and no tag rules. Create and protect it before dispatching the workflow. [Commissioning example](examples/shared-host-commissioning.yml) · [Commissioning environments](github-setup.md#commissioning-environments)

Both jobs use `queue: max` and `cancel-in-progress: false` for the shared per-application, per-target group. One operation runs at a time and up to 100 requests can wait. GitHub cancels additional requests when that queue fills. Deployments still use release sequencing checks because jobs can reach the queue in a different order from tag creation. Older immutable workflow revisions keep their original queue policy. [GitHub concurrency](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)

Select Preview, Initialize or Validate. Preview and Initialize take application defaults from `.clc/release.json`. The commissioning environment supplies `CLC_RUNTIME_ACCOUNT`, optional `CLC_HTTPS_BINDINGS`, and the optional `CLC_RUNTIME_PASSWORD` secret. Tagged deployment still reads `CLC_RUNTIME_ACCOUNT` from its release environment. Dispatch can override the IIS names or the complete binding list. Validate uses the recorded IIS names, expected account and routed environment. The Preview and Initialize step clears the password from the process environment during credential preparation. Summaries show planned or observed settings, each certificate selection, sanitized findings and remaining actions. [Settings and precedence](contracts.md#consumer-release-configuration-contract-3)

### SSRS Web adoption

Update the three release workflow pins, the commissioning checkout and `orchestration.sharedRevision` together to the reviewed beta.14 commit. Copy the commissioning example's `host.concurrency` block with its existing per-target group, `cancel-in-progress: false`, and `queue: max`. In the example's hosted admission step, set `APPLICATION_ID` to `ssrs-web` and `CONSUMER_REPOSITORY` to `clcdpc/ssrs-web`. Use `devRuntimeEnvironment: "Production"` in `.clc/release.json`. Production routing already selects `Production`. Add these commissioning defaults for subscriptions-enabled installations.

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

| Target ID, runner label, and release environment | Commissioning environment |
| --- | --- |
| `ssrs-web-dev` | `ssrs-web-dev-commissioning` |
| `ssrs-web-production` | `ssrs-web-production-commissioning` |

Set `CLC_RUNTIME_ACCOUNT=clcdpc\ssrs-web` in all four environments. Restrict each commissioning environment to the `master` branch with no tag rules. Set optional `CLC_HTTPS_BINDINGS` independently for each commissioning environment and place the optional `CLC_RUNTIME_PASSWORD` only there. Follow the migration steps if a password was previously added to a release environment. Provision reviewed `Config\application.json` locally, or supply its path to direct PowerShell initialization on a fresh host. SSRS, SQL, Entra, mail, DNS, certificates and application acceptance remain with the consumer and infrastructure owners. [Commissioning environments and migration](github-setup.md#commissioning-environments)

For a fresh target, invoke the installed workflow with the remaining override inputs blank. Use `Production` in place of `DEV` for the Production target.

```powershell
gh workflow run initialize-deployment.yml --repo clcdpc/ssrs-web --ref master -f target=DEV -f operation=Preview
gh workflow run initialize-deployment.yml --repo clcdpc/ssrs-web --ref master -f target=DEV -f operation=Initialize
gh workflow run initialize-deployment.yml --repo clcdpc/ssrs-web --ref master -f target=DEV -f operation=Validate
```

On the already initialized DEVWEB host, use the new **Validate** operation and its revised ACL policy. Apply any outstanding site-specific policy under the existing IIS maintenance procedure. The current host records, config, keys, logs and operational settings are preserved on a matching Initialize. A selective, previewable configuration operation for managed hosts is a follow-up. [Existing-host procedure](setup-guide.md#existing-managed-hosts)

## Retrying a tagged workflow

When upgrading the toolkit pin, update all three consumer jobs together. Both package routes export `producer-run-id`, `producer-run-attempt`, and the upload action's `artifact-id`. Pass these package outputs to publication, then pass the successful publication's matching outputs to deployment. Both reusable workflows require the artifact ID. The examples show the numeric input conversions.

Use **Re-run failed jobs** after a publication or deployment failure when the original package job succeeded and its artifact is still available. Each stage verifies that exact run, attempt, job and artifact. An in-progress attempt must have no conclusion. A completed attempt may have concluded success or failure if the unique configured producer completed successfully. Other workflow conclusions block qualification. Publication can resume a compatible draft or preserve a matching immutable release.

If the producer failed, rerun it to produce a new artifact. If a successful producer's artifact expired or was deleted before publication, a full rerun creates a new attempt and embeds that attempt in the package. A draft can resume with a missing `release.zip`. Any other asset name or spelling requires inspection. After immutable publication, rebuilding changes the bytes and cannot replace the published release. Use the exact published archive and trusted release metadata through the direct API, or issue a new authorized tag. [Publication conflicts and time limits](releasing.md#publication-conflicts-and-time-limits)

After a deployment failure, inspect the target before retrying. An unresolved local attempt requires explicit recovery. Same-tag retries still require identical bytes and must satisfy target ordering. [Deployment and recovery procedure](deployment.md)
