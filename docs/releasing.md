# Shared toolkit and companion releases

The repository uses one version for the PowerShell toolkit and `Clc.Deployment.AspNetCore`. See [Releases](https://github.com/clcdpc/clc-deployment/releases) for versions actually published from this clean-history repository. The release tag is authoritative: for example, `v0.1.0-beta.3` builds both artifacts as `0.1.0-beta.3`, and `v0.1.0` builds both as `0.1.0`. Do not edit `VERSION` or the source module manifest to release; they retain the untagged development fallback.

## Planned v0.1.0-beta.18

Limits IIS environment preflight to clear mismatches in ASP.NET Core environment selection. Accepts single selectors, inherited settings and pool overrides, and uses exact readiness to verify the running environment. Fresh commissioning supplies the preferred `ASPNETCORE_ENVIRONMENT` when requested. Existing pools retain their selectors, CLR and profile choices and the dedicated, one-worker in-process hosting contract. An existing beta.17 host can use read-only Validate with the reviewed pin after publication. The consumer and toolkit interfaces and record formats are compatible. [IIS hosting checks](contracts.md#iis-hosting-checks)

## v0.1.0-beta.17

Removes proactive IIS runtime effective-access checks and the modeled authorization context, including its Kerberos S4U requirement. Fresh initialization retains the recommended default ACLs. Preflight checks the deployment token and the configured pool identity. Startup and exact readiness exercise the actual worker. Existing supported initialized hosts can proceed directly to read-only Validate with their existing ACLs and records. Public commands, workflow inputs, distribution format 4, package contract 3 and companion validator and readiness contract 1 retain their existing interfaces. Release requires successful hosted qualification and separate authorization for merge and publication. [Runtime access contract](contracts.md#runtime-access-policy) · [SSRS Web adoption](shared-release-orchestration.md#ssrs-web-adoption)

## v0.1.0-beta.16

Accepted administrator-managed ACLs and ownership based on minimum effective access checks for deployment and IIS, and expanded deployment publication and backup checks.

## v0.1.0-beta.15

GitHub commissioning shares the ordinary DEV or Production deployment environment. Administrators enter the pool credentials locally. Direct PowerShell initialization supports optional `RuntimeCredential`. [Beta.14 migration](github-setup.md#migrate-beta14-commissioning)

## v0.1.0-beta.14

- Introduced automatic runtime ACL provisioning by SID and effective access checks.
- Configure the dedicated pool's runtime environment and optionally set its SpecificUser identity through IIS encrypted credential storage.
- Configure site authentication, in-process hosting and optional ANCM shutdown, pool lifecycle and preload settings.
- Optionally assign explicitly selected local certificates to one or more verified HTTPS bindings and provision a reviewed local external configuration file.
- Report planned settings and remaining actions. Matching repeats preserve existing managed hosts. The unbound-site state exception remains scoped to fresh initialization.
- Require native Windows Server 2022 Preview and Initialize with both the unbound regression probe and a fully commissioned HTTPS probe. Verify native configuration, both records, idempotence and scoped cleanup.

## Version identity

The accepted format is a bounded SemVer subset: three numeric core components that fit PowerShell's `System.Version`, optionally followed by dot-separated prerelease identifiers. Numeric components and numeric prerelease identifiers cannot have leading zeroes. Build metadata (`+...`) is not supported. A stable module manifest omits `PrivateData.PSData.Prerelease`; the module reports its core version without a trailing hyphen. A prerelease manifest stores only the prerelease portion in that field.

The tag verifier validates the version, clean checkout and exact tag target commit before building. The release builder passes that version to .NET packaging and packed-package tests and stamps the output PowerShell manifest without modifying the checkout. Untagged builds retain the development version.

The release bundle contains exactly:

| Output | Identity and checks |
| --- | --- |
| `Clc.Deployment-<version>.zip` | Toolkit source commit, module version, source/module inventories and SHA-256; the module manifest links to the root MIT license; verified and extracted for module smoke testing |
| `Clc.Deployment.AspNetCore.<version>.nupkg` | Package ID, version, `MIT`, repository URL and source commit; tested from an isolated local NuGet feed/cache using the actual packed bytes, including a second locked restore |
| `release-manifest.json` | Exact tag, commit, workflow run/attempt/job, artifact name, both SHA-256 values, NuGet content hash and honest `actualIis: NOT RUN` status |

The toolkit builder verifies committed source bytes before stamping the output manifest. Distribution verification checks every substantive module file against its source inventory and checks the generated manifest version against the expected release version. Source and output inventories retain their respective hashes. The package and toolkit are built once from the same clean tag commit. The tag workflow tests those exact bytes and passes them to the publication job; that job verifies the full bundle again and does not rebuild either artifact. Publication ends with the NuGet package and GitHub Release. Toolkit installation or version selection, application deployment, and server commissioning are separate operations. [Toolkit acquisition](installation.md) · [Server setup](setup-guide.md)

## Workflow and retry behavior

The [build-test-publish workflow](../.github/workflows/build-test-publish.yaml) builds the pull-request head or the exact push commit, including on reruns. Foundation checks the selected commit against HEAD before building and uses it in the candidate artifact name and toolkit metadata. Pull requests run on GitHub-hosted Windows Server 2022 with read-only repository permissions. A `v*` push validates exact tag/version/commit identity, runs the foundation suite, packs and tests the companion package, builds the toolkit, and verifies the extracted module manifest. The build job retains the exact three-file bundle as a same-run Actions artifact. A separate `nuget-production` job downloads that artifact, rechecks every identity and hash, and publishes it.

The publish job checks NuGet for the exact package version before pushing. Because NuGet.org repository-signs uploaded packages, it verifies the downloaded package identity and every non-signature ZIP entry against the locally tested package, allowing only the standard `.signature.p7s` entry to differ. A real identity or content difference is a hard failure; the workflow never uses `--skip-duplicate` or overwrites a NuGet version. After a successful push it reports `submitted-processing` and continues with the GitHub Release immediately. This means NuGet accepted the tested package, not that signing/indexing or download verification has finished. A rejected push succeeds only if the existing downloadable package matches; an unavailable pending version or content mismatch stops the run. Retry a pending duplicate after NuGet finishes processing. This comparison applies only to NuGet's repository-signed package; local workflow artifacts and GitHub Release assets continue to require exact SHA-256 matches. The publisher creates or resumes a draft GitHub Release, uploads only missing assets after checking all existing asset bytes, confirms the exact complete asset set, and only then publishes the draft. A rerun can skip a matching NuGet version and resume a compatible draft. A different package or release asset, an unexpected asset, or an incomplete already-published release requires operator inspection and is never replaced automatically. NuGet publication is immutable and cannot be rolled back by this workflow.

Application GitHub Releases use the same `Invoke-SharedReleaseGitHubPublication` primitive as this toolkit publisher. The application publication workflow verifies its own source, producer, artifact and package before calling that primitive. Both paths preserve completed releases, verify exact existing assets, resume compatible drafts and accept publication races only after verifying the winning identity and bytes. Snapshot builds retain Actions artifacts without creating a GitHub Release. For eligible application tags, the deployment job verifies the published release and deploys unattended. [Shared publisher](../tools/SharedReleasePublisher.Common.ps1) · [Application publication workflow](../.github/workflows/application-release.yml) · [Shared orchestration](shared-release-orchestration.md)

## NuGet publication controls

The repository-wide Actions permission is `contents: read`. Only the tag-only publish job has `contents: write` and `id-token: write`. NuGet's [trusted publishing](https://learn.microsoft.com/en-us/nuget/nuget-org/trusted-publishing) exchanges GitHub OIDC for a short-lived publishing key. The workflow passes it to the pinned `NuGet/login` action and the package push; it has no long-lived NuGet API key. The workflow pattern follows the organization's [`clcdpc/rest-client` package workflow at a fixed revision](https://github.com/clcdpc/rest-client/blob/acfd54fd513a7033e8742bcf98ece5f9ad0bc082/.github/workflows/build-test-publish.yaml).

Maintain these controls and verify them before publishing the toolkit and companion package.

- Confirm the organization owns and controls the `Clc.Deployment.AspNetCore` NuGet package ID and has assigned its maintainers.
- Configure NuGet.org trusted publishing for `clcdpc/clc-deployment`, workflow file `build-test-publish.yaml` (NuGet's policy form takes the filename without `.github/workflows/`), and the `nuget-production` GitHub environment. The workflow uses NuGet profile `mfields`, matching the other packages; no username secret or durable API key is needed.
- Create the exact GitHub `nuget-production` environment. Require an independent reviewer, prevent self-review and administrator bypass where available, and limit deployments to approved `v*` tags.
- Protect `v*` tags with a repository ruleset: restrict who may create them, prohibit updates/deletion, and apply the organization's required review/bypass policy. Require reviewed changes to the release workflow and version/build metadata on `master`.
- Verify the repository plan and organization policy support the required environment reviewers and tag rules. The workflow does not create or weaken these settings.

The current repository, toolkit source and companion package use the MIT License, matching the companion package expression. The previously published `0.1.0-beta.2` artifacts came from the predecessor repository and remain licensed under AGPL-3.0-only; their source revision is not part of this repository. Consumer teams own acceptance for their applications. SSRS Web integration and actual Windows Server 2022/IIS commissioning remain **NOT RUN**. [MIT License](../LICENSE) · [IIS acceptance](iis-verification.md)

## Publication conflicts and time limits

Asset names must match exactly, including case. Application releases require `release.zip`. Toolkit releases require the three names listed above. A draft can resume with missing assets. An unexpected or duplicate name, including `Release.zip`, stops publication even when the bytes match. Preserve the release and inspect its assets. For an immutable release with a conflicting name, issue a new authorized tag for the corrected release.

After a tag lookup misses, the publisher requests up to 100 releases per page until it finds the exact tag or exhausts the collection. It continues when GitHub advertises a next page, including after a short page. The lookup has no fixed release-count limit. All requests, redirects and response reads in one lookup share a five-minute deadline. Each JSON response is limited to 4 MiB. If a page fails, repeats or times out, retry after inspecting the release. The publisher requires a completed lookup before creating a draft.

Each existing release asset has a separate five-minute download deadline, including redirects. Application requests also have a 60-second limit to receive headers per request. SHA-256 verification reads 64 KiB at a time and requires the exact verified length, up to 1 GiB per application asset or 256 MiB per toolkit asset.
