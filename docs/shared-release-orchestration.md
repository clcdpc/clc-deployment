# Shared GitHub release workflow

Use a protected `master`, protected version tags, and restricted release actors. Pin the reusable workflows and `orchestration.sharedRevision` to the exact same toolkit commit in the consumer. Set up the ordinary target environments and runners. [GitHub setup](github-setup.md)

## Qualify and release

Use the [conventional build](examples/shared-conventional-build.yml) or a [prequalified package](examples/shared-prequalified-build.yml). Configure `.clc/release.json` with consumer contract 4, toolkit package contract 4, the producer workflow and job, and the expected DEV runtime environment. Set `validateConfiguration` to true only if the application implements the optional command. [Example configuration](examples/shared-release.json)

The tagged consumer workflow calls `application-release.yml` after its required qualification and successful package upload. The reusable workflow handles publication, routing and deployment:

1. The GitHub-hosted publication job verifies the protected tag and source, qualified producer job, artifact digest, package digest and compiled identity. It publishes the exact `release.zip` to an immutable GitHub Release. The producer uses the documented GitHub Actions artifact API media type.
2. The GitHub-hosted routing job reads the published asset metadata and compares its digest with the successful publication job's output. It selects the target from the protected consumer configuration and release channel.
3. The dedicated target job checks the same configuration and release digest, downloads `release.zip` from the GitHub Release, and invokes the pinned toolkit with the verified archive and identity. Both the GitHub target queue and the target lock serialize deployment and commissioning as applicable.

The publication digest flows between jobs inside the same pinned reusable workflow. The platform's OIDC job identity binds the caller, run and toolkit revision. Production also requires the stable tag commit to be in protected `master` history. Under the repository's release authorization, the workflow receives its GitHub token and selects the target without checking out consumer code on the elevated runner. Only package code that completed qualification can run as an optional validator or be installed. [Workflow example](examples/shared-application-deploy.yml)

| Tag | Result |
| --- | --- |
| `v1.2.3-dev.1` | Publish and deploy to `<application>-dev`, using the configured runtime environment. |
| `v1.2.3` | Publish and deploy to `<application>-production`, using Production. |
| `v1.2.3-beta.1` or `v1.2.3-rc.1` | Publish the verified artifact. |

Rerun the failed deployment job after correcting a download or preparation error. The job reuses the completed publication's digest and downloads from the immutable GitHub Release, including after the original Actions artifact expires. Re-running publication itself requires its qualified producer artifact.

## Host commissioning

Use [the commissioning example](examples/shared-host-commissioning.yml) for Preview, Initialize and Validate. Dispatch from protected `master`. Select the ordinary target environment and ensure its branch and tag rules admit both commissioning and authorized releases. The target environment supplies `CLC_RUNTIME_ACCOUNT` and any explicit `CLC_HTTPS_BINDINGS` from its own scope.

## SSRS Web adoption

Prepare the separate consumer PR only after both `v0.1.0-beta.20` and the exact companion package are published. Branch from protected `clcdpc/ssrs-web:master` as `codex/adopt-simplified-clc-deployment` and target `master`.

1. Pin `application-release.yml` and the commissioning checkout to the published toolkit commit. Update `orchestration.sharedRevision` and both contract values to 4. Replace the separate deployment workflow call with the combined release workflow. Preserve SSRS qualification and package upload, use `-ApplicationEntryPoint SsrsPortal.dll`, and opt in with `"validateConfiguration": true`.
2. Update the exact companion package reference and affected dependency locks. Update the compatibility assertions and examples together. Keep the current Clc.Configuration and Clc.Logging versions.
3. Replace the companion validator adapter with the optional read-only callback and use readiness version 2. Use `Portal.Diagnostics.ShowDetailsInBrowser.MustBeFalse` or an equivalent nonsecret code for the known setting. Keep the external loader and application startup validation, including the runtime worker's existing user-scope DPAPI key validation. Default the key path to `<application root>\Keys`, keep the application Data Protection name, and retire the deployment-owned key and revision settings from the consumer. Existing configuration containing retired settings should still load. Leave legitimate explicit application key paths under application control.
4. Verify the locked package, configuration without the retired settings, malformed Production settings, exact readiness, and the existing startup security behavior. Open the consumer PR and record actual acceptance results.

### DEVWEB fresh-state handoff

The `v0.1.0-dev.2` attempt `420d3c6a-f481-4786-a756-c49a37068a4f` stopped at application validation before replacement or IIS activation. There is no successful managed receipt. [Previous workflow run](https://github.com/clcdpc/ssrs-web/actions/runs/48789282843)

After publication and consumer adoption, perform this sequence during the approved DEVWEB maintenance window.

1. Confirm no deployment is running and verify that `C:\ProgramData\clc-ssrs-web\Application` is empty or otherwise in the expected intact pre-installation state.
2. Archive `C:\ProgramData\clc-ssrs-web\Deployment` outside the application root. Retain evidence and preserve `Config`, `Keys`, `Logs`, and other persistent data. Preserve the IIS site and pool `ssrs-web`, credentials, bindings, certificates and permissions.
3. Initialize fresh records with the official toolkit. Preview first, then initialize and validate with the same values.

   ```powershell
   $hostInputs = @{
       ApplicationId = 'ssrs-web'
       TargetId = 'ssrs-web-dev'
       ExpectedRuntimeAccount = 'clcdpc\ssrs-web'
       RuntimeEnvironment = 'Production'
   }
   Initialize-ClcDeploymentHost -Operation Preview @hostInputs -AdoptExisting
   Initialize-ClcDeploymentHost -Operation Initialize @hostInputs -AdoptExisting
   Test-ClcDeploymentHost @hostInputs
   ```

4. Set `Portal.Diagnostics.ShowDetailsInBrowser` to `false` in the authoritative external configuration for Production startup. Check application prerequisites and complete the read-only Validate.
5. After authorization, use environment `ssrs-web-dev` with the new DEV tag `v0.1.0-dev.3`. Preserve the existing `v0.1.0-dev.1` and `v0.1.0-dev.2` releases and tags. Verify application acceptance and persistent key access under the real runtime account.

This handoff awaits release publication. Live reset and deployment are **NOT RUN**.
