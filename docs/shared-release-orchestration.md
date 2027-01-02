# Shared GitHub release workflow

## Choose a producer

Use the conventional build for a single framework-dependent .NET 10 web application on win-x64 with in-process IIS hosting. The [example project](examples/Example.csproj) can target `net10.0` or `net10.0-windows`. Include referenced projects as usual. Choose the custom path if you need specialized SQL, browser or accessibility qualification, a different pinned SDK, or a custom publish layout.

1. Select a reviewed [toolkit release](releasing.md) and record its full source commit. Use that commit for **every** `aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa` example pin. If using the [companion](aspnetcore-integration.md), choose an exact version listed by the pinned toolkit. The synthetic SHA in the [configuration](examples/shared-release.json) selects only the toolkit. Never add a package allowlist to consumer configuration.
2. Choose an application ID, independently of the repository name. ID `carousels` gives native `ProgramData\clc-apps\carousels`, `carousels-dev` and `carousels-production`. CLC API uses `clc-api`. Preserve the [historical `api` installation](programdata-migration.md#clc-api) separately.
3. Install these files, substituting the repository, ID, project paths, DEV runtime and pin. Record your application checks and prerequisites alongside them.

| Consumer path | Conventional source |
| --- | --- |
| `.clc/release.json` | [One test project](examples/shared-release.json), [multiple](examples/shared-multiple.json) or [none](examples/shared-no-tests.json) |
| `.github/workflows/release.yml` | [Tagged producer and publication](examples/shared-conventional-build.yml) |
| `.github/workflows/initialize-deployment.yml` | [Commissioning dispatch](examples/shared-host-commissioning.yml) |
| `.github/workflows/verify-deployment.yml` | [PR and manual integration checks](examples/shared-verify.yml) |

Contract 4 defaults to integration branch `master`, required toolkit contract 4 and, for a project, `release.yml` calling `package` with shared job `build`. GitHub reports that producer as `package / build`. Set `producer.workflowPath`, `job` and optionally `jobName` explicitly for a different chain. Keep `devRuntimeEnvironment` explicit, even when it is Production. Omit `commissioning` for fresh defaults and `validateConfiguration` to disable predeployment validation.

For a custom producer use the [prequalified configuration](examples/shared-prequalified.json) and [complete caller](examples/shared-prequalified-build.yml). Insert application-specific tests before packaging. Supply the qualified directory, evaluated entry DLL, actual SDK version and the SHA-256 of the exact application lock. Only applications without the companion can omit the digest if there is no lock evidence. Never reconstruct it from a different restore. Keep the selected output intact through packaging. The plain producer job is `package`. Publication consumes that attempt's outputs.

## Create and maintain the locks

Use the exact SDK from [sdk.lock.json](../tools/sdk.lock.json) (10.0.405 for the beta.28 candidate). If the consumer's `global.json` cannot resolve that version, align the pins or use a prequalified producer. Run from the consumer root with the selected SDK. Include each configured test project in `$projects`, or just the application when there are none.

```powershell
$projects = 'src/Example/Example.csproj', 'tests/Example.Tests/Example.Tests.csproj'
$properties = @(
    '-p:Configuration=Release', '-p:RuntimeIdentifier=win-x64', '-p:SelfContained=false',
    '-p:UseAppHost=false', '-p:ClcIdentityKind=Release', '-p:ClcExpectedApplicationId=example',
    '-p:ClcReleaseId=v1-2-3-dev-1', '-p:ClcReleaseTag=v1.2.3-dev.1',
    '-p:ClcTargetId=example-dev', "-p:ClcSourceCommit=$(git rev-parse HEAD)"
)
foreach ($project in $projects) {
    dotnet restore $project --use-lock-file --force-evaluate @properties
    if ($LASTEXITCODE) { throw "Could not generate the lock for $project." }
}
```

Review and commit all selected locks including those for referenced libraries. Use ordinary `packages.lock.json` where it works. If local builds rewrite the runtime graph, declare `<RuntimeIdentifiers>win-x64</RuntimeIdentifiers>` for those projects or select a separate `NuGetLockFilePath` conditioned on `ClcIdentityKind=Release`. Projects sharing a directory can use `packages.<ProjectName>.lock.json`. Generate ordinary locks separately where needed. Regenerate deliberately after dependency, SDK or project graph changes.

Specify either `testProject` or `testProjects`. Each configured project must pass, including at least one passed test in its own TRX results. Omit both for no tests. The builder evaluates all graphs before restoring, requires locked restores and checks the selected lock hashes after publishing. The package records the application lock digest.

Verification uses the single selected framework in the application's restore assets. For example, NuGet can record `net10.0-windows/win-x64` in the assets and `net10.0-windows7.0` in the lock. Keep the generated keys and use the assets from that same restore.

## Verify a consumer

The read-only [verification caller](examples/shared-verify.yml) checks the actual workflow files with actionlint and YamlDotNet, their pinned references, job names and permissions. Keep the documented `pull_request` and `workflow_dispatch` events and pass `full: ${{ github.event_name == 'workflow_dispatch' }}`.

For a conventional producer, use an unfiltered `pull_request` or only `branches: [master]`. Call the verification workflow directly in an unconditional job without `if`, `needs` or `strategy`. This keeps the job reachable for both events. Routine PR verification exercises four routes and builds, tests, packages and reopens a DEV example. Manual dispatch also qualifies stable, beta and RC packages.

The conventional release caller uses a single tag filter `v*` (also accepts `v**` or `v*.*.*`). Run the package and publication jobs once per authorized tag, and commissioning once per authorized master dispatch. Publication must depend on the package job alone and consume its three outputs. Put any additional prerequisite checks before packaging or commissioning. They must be able to run on the same event.

Keep matrices off these three shared calls. Multiple builds compete for one artifact and producer identity. Repeated publication or commissioning could repeat the same operation. This rule also excludes a single-row or dynamic matrix on those calls. Remove the wrapper or put a test matrix in a prerequisite job.

The verifier follows required dependencies and rejects simple conditions that contradict the trigger, such as a branch-only package job or a PR-only commissioning prerequisite. It checks direct literal comparisons of `github.event_name`, `ref_type`, `ref` and `ref_name`. A `github.ref_protected` guard is valid for protected refs. The verifier warns that it skips unprotected refs. Review warnings about other expressions in GitHub, including status functions that change how skipped jobs propagate. Local verification cannot prove effective policies or predict arbitrary conditions. [GitHub job dependencies](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_idneeds) · [Reusable workflow matrices](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows#using-a-matrix-strategy-with-a-reusable-workflow)

Custom producers retain their own trigger filters, job conditions and qualification steps. Verification requires no release tags, secrets or deployment environments. The toolkit itself owns the lifecycle and [native qualification](testing.md).

For a local Windows check use a clean, pinned toolkit checkout in a separate directory. From the consumer root, use stable PowerShell and a new absolute NTFS work location outside both checkouts.

```powershell
$toolkit = 'C:\code\clc-deployment'
$work = Join-Path $env:TEMP ([guid]::NewGuid().ToString('N'))
$tools = Join-Path $work 'tools'
$sdk = & "$toolkit/tools/Initialize-VerificationTools.ps1" -DestinationRoot $tools -Actionlint -Sdk
& "$tools/powershell/pwsh.exe" -NoProfile -File "$toolkit/tools/release/Test-ClcApplicationIntegration.ps1" `
    -SourceRoot $PWD.Path -Repository example-org/example -OutputDirectory (Join-Path $work 'checks') `
    -ToolsRoot $tools -DotnetPath $sdk.dotnetPath -Full
if ($LASTEXITCODE) { throw 'Consumer integration verification failed.' }
```

Use a trusted development checkout. Builds and tests execute consumer code. Integration checks use the actual consumer HEAD for synthetic identity. For a custom producer the reusable workflow checks wiring and routes only. In its own hosted qualification job run the same local entry point replacing `-Full` with `-QualifiedPublishRoot $publish -Reference $tag -SdkVersion $version -ApplicationEntryPoint Example.dll` and use the matching compiled identity and a new output directory per case.

For a locked custom publish, pass the selected application lock as `-DependencyLockPath` relative to the consumer root. Keep the restore cache and producer SDK available. The verifier looks for `obj/project.assets.json` beside the lock. For a separate lock or intermediate directory, supply the actual `-ProjectAssetsPath` (absolute or relative to the consumer root). Use `-DotnetPath` for the producer SDK if it is outside PATH.

Before creating an archive, the verifier uses the producer SDK's NuGet libraries to select the ordinary, project-specific or explicit lock and compare its contents with the restore assets. This covers direct requests, resolved versions, dependency entries and package content hashes. If another restore overwrites the same path, recover the reviewed release lock and repeat the locked restore, publish and qualification. A separate intermediate directory alone leaves the shared lock exposed to rewrites.

The [prequalified example](examples/shared-prequalified-build.yml) captures the lock SHA-256 before restore and checks it after restore. After application qualification it passes that original digest as `-DependencyLockSha256` to `Test-ClcApplicationIntegration.ps1`. This optional check catches even a formatting change. Verification records the digest of the exact bytes it inspected and checks the archived companion DLL and dependencies against the exact direct reference, restored NuGet package and [toolkit-owned compatibility declaration](../src/Clc.Deployment/compatibility.json). The package repository commit is checked against its own entry.

Pass the same captured digest to `New-ClcApplicationPackage.ps1` with the unchanged qualified directory. Standalone packaging can run after the restore files are gone. For a companion publish, retain the selected lock and restore assets through verification and supply the digest for packaging. Custom application tests and locked qualification remain the producer’s responsibility. The publisher can recheck the packaged DLL and dependency metadata against its own trusted pin, but it cannot reconstruct a restore from a digest. A producer without a companion can still omit both paths and the digest when there is no lock evidence.

The consumer decides which application files to publish and must exclude operational configuration, secrets and persistent data. Sanitized examples such as `config/example.json` can ship with the application. Applications that use Clc.Configuration can rely on its applicable publish safeguards. The toolkit applies the same [packaging exclusions](../src/Clc.Deployment/Private/Inventory.ps1) during verification and release.

Check external settings and test startup, anonymous readiness and any optional validator in the consumer. Verification does not launch arbitrary published applications or prove live acceptance.

## Qualify and release

Complete [GitHub onboarding and commissioning](github-setup.md#onboard-an-iis-application). Policy audit results grant no runtime authorization. Review the exact application commit, workflow pins and checks. Fetch current master, confirm master ancestry for Production with `git merge-base --is-ancestor <commit> origin/master`, and check that the intended tag is unused locally and on the remote. The authorized actor creates the tag on the reviewed SHA and pushes only that tag. Never move a published tag.

The tagged consumer workflow calls `application-release.yml` after its required qualification and successful package upload. The reusable workflow handles publication, routing and deployment:

1. The GitHub-hosted publication job verifies the current tag and source, qualified producer job, artifact digest, package digest and compiled identity. It publishes the exact `release.zip` to an immutable GitHub Release. The producer uses the documented GitHub Actions artifact API media type.
2. The GitHub-hosted routing job reads the published asset metadata and compares its digest with the successful publication job's output. It derives the application target and environment from the verified configuration and channel. Commissioning and deployment select the same [runner group](github-setup.md#5-register-deployment-runners) by channel alone, even when DEV uses a Production runtime. Beta and RC stop after hosted routing.
3. The dedicated target job checks the same configuration and release digest, downloads `release.zip` from the GitHub Release, and invokes the pinned toolkit with the verified archive and identity. Commissioning and deployment share the repository's per-target concurrency queue. GitHub concurrency does not coordinate separate repositories. The single runner service executes one job at a time on the server. The file lock still protects deployment and recovery.

The publication digest flows between jobs inside the same pinned reusable workflow. The platform's OIDC job identity binds the caller, run and toolkit revision. Production also requires the stable tag commit to be in `master` history, including under the [private repository exception](github-setup.md#private-repository-compatibility). Under the repository's release authorization, the workflow receives its GitHub token and selects the target without checking out consumer code on the elevated runner. Only package code that completed qualification can run as an optional validator or be installed.

| Tag | Result |
| --- | --- |
| `v1.2.3-dev.1` | Publish and deploy to `<application>-dev`, using the configured runtime environment. |
| `v1.2.3` | Publish and deploy to `<application>-production`, using Production. |
| `v1.2.3-beta.1` or `v1.2.3-rc.1` | Publish the verified artifact. |

Rerun the failed deployment job after correcting a download or preparation error. The job reuses the completed publication's digest and downloads from the immutable GitHub Release, including after the original Actions artifact expires. Re-running publication itself requires its qualified producer artifact.

## Host commissioning

Use [the commissioning example](examples/shared-host-commissioning.yml) for Preview, Initialize, ConfigureHttps and Validate. Keep both required choices, default to Preview and pass each administrator selection directly to the matching workflow input. Optional adoption and override inputs can be omitted together with their mappings. Dispatch from `master` under the [repository protection policy](github-setup.md#private-repository-compatibility). Select the ordinary target environment and ensure its branch and tag rules admit both commissioning and authorized releases. The target environment supplies `CLC_RUNTIME_ACCOUNT` and its optional [HTTPS settings](setup-guide.md#choose-https-settings).

After the usual pin upgrade, the shared workflows read `CLC_HOSTNAME` directly. No caller forwarding or new secret is needed. Existing three-operation callers remain valid. To complete the HTTP and SNI HTTPS pair on existing undeployed hosts, change `on.workflow_dispatch.inputs.operation.options` in `.github/workflows/initialize-deployment.yml` to `[Preview, Initialize, ConfigureHttps, Validate]`. Keep the Preview default and the existing `operation` mapping. Leave adoption and all overrides clear for ConfigureHttps and Validate. Check both binding actions in Preview. [Provision a deferred certificate](setup-guide.md#provision-a-deferred-certificate) before Validate. HTTP remains in place after assignment.

The GitHub.com commissioning caller has only contents read permission. The hosted job uses the [caller and job workflow identities](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#job-context) to require a master dispatch at the caller commit and a full SHA for the reusable workflow. It reads the repository, application ID and toolkit pin from that revision's configuration before routing. The elevated job checks out only the toolkit and reads that same configuration through the API. No OIDC grant, inherited secrets or consumer script is needed for commissioning. The tagged build and publication retain their OIDC checks. [Reusable workflow permissions and runner access](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations)

## Upgrade a pin

Check the layout before changing pins. A flat installation requires a [coordinated move](programdata-migration.md). A previous nested installation needs its own plan. Do not switch the toolkit alone across layouts. Freeze old dispatches and release retries during cutover. The workflow inputs and release formats stay the same.

**Toolkit beta.27 to beta.28.** Wait for the immutable toolkit release and a published Clc.Configuration resolving `clc-apps`. In one consumer PR replace the old toolkit commit `ca6497abc793202513bf2df95e7b8b0b331ebaa1` with the actual full commit from that release in all of these locations.

- `.clc/release.json` → `orchestration.sharedRevision`
- Applicable `application-build.yml`, `application-release.yml`, `application-initialize.yml` and `application-verify.yml` references
- Each custom toolkit checkout, including a prequalified producer

Keep the direct companion reference `[0.1.0-beta.25]` or `[0.1.0-beta.26]`. Toolkit pins alone require no dependency edits. For the storage change, upgrade Configuration across all processes, review paths and overrides, and [regenerate affected application, library, test and release locks](#create-and-maintain-the-locks). Verify configuration, keys, Worker storage and log collectors before startup. Run locked restores and [verify the consumer](#verify-a-consumer). Inspect the diff for lock changes before approval. Use the verified toolkit ZIP or matching checkout for manual work.

**Deliberate companion upgrade.** Check support in the pinned toolkit, change the exact reference or central version, review startup and validation changes and [regenerate only affected locks](#create-and-maintain-the-locks). Old paired toolkit pins still require their own package. If verification reports an undeclared package, choose a supporting toolkit or a declared package. For source, hash or DLL differences, preserve evidence, compare the release and NuGet downloads, then repeat the locked restore with an isolated cache. Never edit the policy in the application or accept a new hash to silence verification.

The [optional setup diagnostic](github-setup-check.md) can be pinned independently. Run the full consumer check locally against the selected checkout before merging, or dispatch the verification caller on the upgrade branch when available. Confirm normal application tests, validator behavior if enabled and real readiness integration in the consumer. After review, follow the normal DEV release and [acceptance procedure](iis-verification.md) before Production.

When upgrading from before beta.23, coordinate the [runner cutover](github-setup.md#migrate-repository-runners). Earlier pins require their original label-based routing. No consumer routing settings are needed.

For [private compatibility](github-setup.md#private-repository-compatibility), remove consumer conditions that skip unprotected refs. Conventional build, publication, routing, deployment and commissioning read the opt-in directly. Custom producers must also map the repository variable in the step that invokes `New-ClcApplicationPackage.ps1`, as in the [prequalified example](examples/shared-prequalified-build.yml).

```yaml
env:
  CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID: ${{ vars.CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID }}
```

The shared publication, routing and deployment jobs independently check the repository and source. A producer cannot grant them an exemption. Synthetic consumer verification needs no opt-in or GitHub settings access.

The host records, package and consumer contracts (4), toolkit format (4), readiness and validation (2) remain compatible. Use the matching distribution verifier, which recognizes the compatibility file and shared tag parser in the module inventory. No record reset or repeat commissioning is required for an existing managed target.
