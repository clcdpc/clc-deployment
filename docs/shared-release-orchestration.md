# Shared GitHub Actions release workflows

Pin all reusable workflows to the same immutable Clc.Deployment commit. Use the [conventional](examples/shared-conventional-build.yml) or [prequalified](examples/shared-prequalified-build.yml) build example, and the [publication/deployment chain](examples/shared-application-deploy.yml). Configure the consumer's `.clc/release.json` with contract 3, the exact producer and shared revision, `master` as the protected integration branch, and the required `devRuntimeEnvironment`. [Example configuration](examples/shared-release.json)

GitHub-hosted runners build or package the prequalified output, verify compiled identity, and publish an immutable tagged release. DEV `vX.Y.Z-dev.N` tags can point to authorized commits outside master. Stable `vX.Y.Z` tags require protected master ancestry.

The conventional build qualifies and publishes a framework-dependent `win-x64` application on Windows x64. With SDK 10.0.403, generate and commit the dependency lock for the application and each configured test project using `dotnet restore <project> --use-lock-file --runtime win-x64 -p:Configuration=Release -p:SelfContained=false`. Use the same settings for both projects. Tests can reference the application directly. Before either restore, the workflow checks the lock NuGet selects for each project, including a configured `NuGetLockFilePath` or a project-specific lock filename. The release manifest records the SHA-256 of the selected application lock. When a test project is configured, its VSTest TRX results must record at least one passing test.

For prequalified output, the consumer's qualifying build identifies the application lock used by its restore. Capture the lowercase SHA-256 at restore time and pass it to `New-ClcApplicationPackage.ps1 -DependencyLockSha256`. The example hashes `src/Example/release.lock.json` using a source-relative path and gives that same file to the locked restore. It carries the digest forward with the qualified output. A neighboring `packages.lock.json` can belong to another restore. Existing consumers can omit the parameter and contract 3 will record `dependencyLockSha256: null`, even when that file exists. [Prequalified workflow example](examples/shared-prequalified-build.yml)

Hosted package creation, artifact extraction for package inspection, and toolkit distribution verification use a new writable NTFS directory. The selector checks the opened directory and its ancestors, tries `RUNNER_TEMP` first, and falls back to the runner account's Windows LocalApplicationData known folder. For prequalified builds, publish the qualified web tree directly to selected NTFS storage before calling the packaging script. The hosted VM owns the scratch directory's lifetime. [GitHub runner storage announcement](https://github.com/actions/runner-images/issues/15315)

| Release tag | Deployment channel | Deployment target ID | GitHub environment | ASP.NET Core runtime environment |
| --- | --- | --- | --- | --- |
| `vX.Y.Z-dev.N` | DEV | `<application-id>-dev` | `<application-id>-dev` | `devRuntimeEnvironment` |
| `vX.Y.Z` | Production | `<application-id>-production` | `<application-id>-production` | `Production` |
| `vX.Y.Z-beta.N` or `vX.Y.Z-rc.N` | Artifact-only | — | — | — |

The tag selects the channel, which identifies the dedicated server target and the GitHub environment that governs its job. The runner labels are `self-hosted`, `Windows`, `X64`, and the target ID. The ASP.NET Core runtime environment controls application behavior on that server. For DEV, the workflow reads it from the authenticated `.clc/release.json` at the tagged revision. Use `Production` for the SSRS Web DEV pilot or explicitly select `Staging` for an application that expects it. Set the host's runtime environment to match.

The hosted routing job verifies the producer and GitHub Actions artifact digest, inspects the package and matches its SHA-256 to the immutable GitHub release asset. The Windows deployment job repeats these checks and invokes Clc.Deployment with the authenticated release digest. Set `CLC_RUNTIME_ACCOUNT` as a target environment variable with the expected pool account name. Keep credentials and application configuration on the host. The checkout on the self-hosted deployment runner contains pinned shared toolkit code. Application build and test execution happens on GitHub-hosted runners.

The consumer owns its initialization workflow. Use a manual dispatch from trusted workflow code, enforce the protected branch and runner access before scheduling a self-hosted job, and supply the application ID, target ID, IIS names and URI explicitly. The follow-up SSRS Web integration owns these inputs, runner routing, toolkit selection, application build/validator and environment configuration. Follow the [GitHub setup](github-setup.md).

## Retrying a tagged workflow

When upgrading the toolkit pin, update all three consumer jobs together. Both package routes export `producer-run-id`, `producer-run-attempt`, and the upload action's `artifact-id`. Pass these package outputs to publication, then pass the successful publication's matching outputs to deployment. Both reusable workflows require the artifact ID. The examples show the numeric input conversions.

Use **Re-run failed jobs** after a publication or deployment failure when the original package job succeeded and its artifact is still available. Each stage verifies that exact run, attempt, job and artifact. An in-progress attempt must have no conclusion. A completed attempt may have concluded success or failure if the unique configured producer completed successfully. Other workflow conclusions block qualification. Publication can resume a compatible draft or preserve a matching immutable release.

If the producer failed, rerun it to produce a new artifact. If a successful producer's artifact expired or was deleted before publication, a full rerun creates a new attempt and embeds that attempt in the package. Conflicting draft assets require inspection. After immutable publication, rebuilding changes the bytes and cannot replace the published release. Use the exact published archive and trusted release metadata through the direct API, or issue a new authorized tag.

After a deployment failure, inspect the target before retrying. An unresolved local attempt requires explicit recovery. Same-tag retries still require identical bytes and must satisfy target ordering. [Deployment and recovery procedure](deployment.md)
