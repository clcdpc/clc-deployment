# Toolkit and companion releases

## Preparing v0.1.0-beta.28

This **toolkit-only candidate** changes the managed root to `clc-apps\<application-id>`. It keeps beta.26 administrator-managed permissions, host v3, state v2 and the existing deployment and recovery operations. No new companion is needed. Use the full commit from the eventual protected release for the [coordinated consumer upgrade](shared-release-orchestration.md#upgrade-a-pin). Do not use a candidate or predict the merge SHA.

| Published companion | Reviewed source in clcdpc/clc-deployment | Package evidence |
| --- | --- | --- |
| [0.1.0-beta.25](https://github.com/clcdpc/clc-deployment/releases/tag/v0.1.0-beta.25) | `92f4c59ec5a749cfe24cc56b8f05e00ed22530b0` | [NuGet.org](https://www.nuget.org/packages/Clc.Deployment.AspNetCore/0.1.0-beta.25) |
| [0.1.0-beta.26](https://github.com/clcdpc/clc-deployment/releases/tag/v0.1.0-beta.26) | `eaf018b06cad0a8d077de34bad6c777300befd27` | [NuGet.org](https://www.nuget.org/packages/Clc.Deployment.AspNetCore/0.1.0-beta.26) |

Beta.25 introduced the nested storage layout. Beta.26 removed ongoing ACL enforcement. Both releases paired a toolkit and a package. [Beta.27](https://github.com/clcdpc/clc-deployment/releases/tag/v0.1.0-beta.27) decoupled the releases and retained the previous `clc` layout. Keep flat and previous nested installations on compatible pins through [coordinated migration](programdata-migration.md). Keep the [API identity transition](programdata-migration.md#clc-api) separate. Real-host and consumer acceptance for this candidate are **NOT RUN**.

## Choose the component

| Change | Release |
| --- | --- |
| Filesystem permissions, ProgramData migration, IIS bindings or certificate selection | Toolkit only |
| Runner configuration, rollback, deployment scripts or shared workflows | Toolkit only |
| Application startup, readiness endpoint or application validator implementation | Companion |
| Packaged MSBuild targets, metadata analyzer or other application build assets | Companion |
| Incompatible shared protocol or metadata change | Coordinated, companion first |

The [release plan](../tools/release-plan.json) approves one component and one exact version per reviewed commit. The tag must agree. Both tag families stay under the existing `v*` protections and use [build-test-publish.yaml](../.github/workflows/build-test-publish.yaml). Separate tags allow the components to reuse the same numeric version without a shared release or an artificial change to either implementation.

| Plan | Protected tag | GitHub assets in addition to `release-manifest.json` |
| --- | --- | --- |
| `{"component":"toolkit","version":"0.1.0-beta.28"}` | `v0.1.0-beta.28` | `Clc.Deployment-0.1.0-beta.28.zip` |
| `{"component":"companion","version":"1.2.3"}` (example) | `v-companion-1.2.3` | `Clc.Deployment.AspNetCore.1.2.3.nupkg` |

Use three numeric components within System.Version bounds, optionally with dot-separated SemVer prerelease identifiers. No leading zeroes on numeric components, build metadata or floating versions. Leave `VERSION` and the source module manifest at the untagged development fallback. The ZIP builder stamps only the output module. A Git checkout records its source module version and exact commit. The .NET development default is `0.0.0-local`. Only the companion route packs a publishable package from the approved version and tag commit.

## Review compatibility

The pinned toolkit owns [compatibility.json](../src/Clc.Deployment/compatibility.json). Every entry names a specific release, source, original GitHub SHA-256, signed NuGet SHA-256, NuGet content SHA-512 and runtime DLL SHA-256. The [reader](../tools/Distribution.Common.ps1) checks exact fields, unique identities and supported protocols. Neither a version range nor an application setting can grant support.

1. To add a version, wait for an immutable GitHub release **and** a downloadable signed package. Match the tag target, producer run and attempt, source commit, package ID, file name and original SHA-256 to the release manifest. A package upload or new companion plan alone confers no support.
2. Download the GitHub asset and NuGet.org flat-container package separately to fresh storage. Use `Get-FileHash` for each SHA-256. Run `dotnet nuget verify <signed.nupkg> --all` with the pinned SDK. Compare its content hash to the original package's Base64 SHA-512 in the manifest. Hash `lib/net10.0/Clc.Deployment.AspNetCore.dll` from the verified package. Check the repository and commit in the nuspec.
3. Submit the entry with a toolkit plan. [Published qualification](testing.md#consumer-examples) compares all non-signature entries, validates both digests and exercises every listed version. NuGet.org adds `.signature.p7s`, so the two raw package digests differ. A new signature requires fresh review of the signed digest. Never replace a failed download with a local pack.
4. To retire support, identify affected consumers, document a supported transition, remove the exact entry and requalify the remaining matrix. Update examples that use the retired version. Older immutable pins retain their original policy.

## Publish and verify

After review and merge, verify the [release controls](#release-authorization) and successful checks on the actual protected `master` commit. Confirm the intended tag is unused and, for a companion, the NuGet version is unused. An authorized operator pushes only the matching tag at that commit. The hosted build checks the exact clean source, tag and plan. PRs exercise unreleased companion source and the published matrix independently. Release builds test the bytes they retain.

- **Toolkit** qualifies every published companion before building, verifying and extracting the ZIP. Its publication job retains the GitHub environment and has only `contents: write`. No NuGet login, publishing key, OIDC grant or package push occurs.
- **Companion** tests the exact pack from an isolated feed with a locked restore and application metadata checks. Only the companion publisher uses NuGet trusted publishing. It stages the tested assets in a verified GitHub draft before pushing. It requires a downloadable, signature-verified package with matching contents and NuGet content hash before completing the draft.
- **Coordinated changes** use two reviewed releases. First publish the companion with the implementation and tests it needs. Then add the verified identity and any toolkit-side support, qualify the combination, and release the toolkit. Retain the old protocol through the transition or explicitly retire unsupported combinations. Consumers can then change both pins in one reviewed upgrade.

Format 2 of the **component release manifest** identifies the selected component, tag, version, commit, producer and single asset. A toolkit includes its inventories and the qualified compatibility declaration. A companion includes NuGet identity and original content hash. No manifest authorizes deployment. Application metadata and toolkit distribution remain format 4. For historical paired format 1 bundles and earlier ZIP inventories use the verifier at that release commit. The matrix reads the paired companion evidence directly.

Verify the immutable release's exact asset set against the same-run artifact and manifest digest, including tag, commit and producer attempt. From the clean tagged checkout run `tools/Test-SharedReleaseArtifacts.ps1` with `-RepositoryRoot`, `-BundleRoot`, `-Tag`, `-SourceCommit`, `-ProducerRunId`, `-ProducerRunAttempt`, `-ArtifactName` and `-ExpectedManifestSha256` from the trusted foundation job. Use the [distribution verifier](installation.md) for installation. Check companion downloads as above.

## Retry without replacement

Rerun the failed **publication job** with the original foundation artifact. Its identity includes the original attempt. The publisher repeats preflight, checks existing asset names, lengths and SHA-256, resumes compatible drafts and preserves complete immutable releases. It never replaces an asset or rebuilds a package. A full rebuild can produce different bytes or a new producer manifest and cannot overwrite the prior identity.

After submission, indexing can take longer than the bounded wait. Leave the draft in place and retry after signing and indexing. A rejected push or duplicate is acceptable only after download and verification. Stop for unexpected assets, changed contents, incomplete published releases, missing immutability evidence or expired evidence. Preserve the records for investigation. If correction requires different bytes, approve a fresh version. Never move a tag, delete a version or use `--skip-duplicate` as proof.

## Using v0.1.0-beta.23

Beta.23 moves deployment and commissioning to [two shared organization runner groups](github-setup.md#5-register-deployment-runners). Coordinate the [runner migration](github-setup.md#migrate-repository-runners) with clc-github-policies and consumer owners. The setup diagnostic now derives the group and drops the optional group input. Beta.22 private compatibility and contract 4 remain in place. Existing pins keep their previous routing. [Upgrade instructions](shared-release-orchestration.md#upgrade-a-pin)

The [published release](https://github.com/clcdpc/clc-deployment/releases/tag/v0.1.0-beta.23) uses `a981e65ca4c9791a372d33523b3138974541c8f6`. Existing beta.23 consumers can update the [optional diagnostic](github-setup-check.md) independently.

## Release authorization

**One authorized release operator is sufficient** for either component. CLC does not require a second person's approval. Organizations may optionally add independent GitHub environment reviewers, prevent self-review or disable administrator bypass of environment approvals.

Before pushing either tag, verify these required controls.

- Review changes to the release workflow, version and build metadata through pull requests to protected `master`. Keep immutable GitHub releases enabled.
- Restrict creation of `refs/tags/v*` to authorized release operators. Separately block updates, force pushes and deletion with no bypass, including for tag creators.
- Restrict the shared `nuget-production` environment to **tags** matching `v*`, with no branch access. This covers both `v<version>` and `v-companion-<version>`. The workflow checks the exact tag, source commit and [release plan](../tools/release-plan.json).
- Verify the [NuGet publication controls](#nuget-publication-controls) below. Only the companion publisher requests a NuGet key.

The [NuGetPackage profile](https://github.com/clcdpc/clc-github-policies/blob/303f2dd0e13b5ef71507fe067f29c7e6e1874dd8/profiles/nuget-package.json) specifies the environment restriction. From the `clc-github-policies` checkout, run this read-only audit in PowerShell 7 with an authenticated GitHub CLI.

```powershell
./scripts/Set-ClcRepositoryPolicy.ps1 -Repository clcdpc/clc-deployment -Profile NuGetPackage -Area Environments -Audit
```

Expect `Compliant` (exit 0). Exit 1 indicates drift or a conflict. Exit 2 means the audit could not verify the settings. Resolve either result and repeat the audit before publication. This command checks only environment refs. Verify the tag rulesets separately. The publication workflow does not configure these settings.

## NuGet publication controls

The workflow defaults to `contents: read`. Both tag-only jobs have `contents: write`. Only the companion publisher has `id-token: write`. The pinned `NuGet/login` action uses [trusted publishing](https://learn.microsoft.com/en-us/nuget/nuget-org/trusted-publishing) to exchange GitHub OIDC for a short-lived publishing key for the package push. The workflow pattern follows the organization's [`clcdpc/rest-client` package workflow at a fixed revision](https://github.com/clcdpc/rest-client/blob/acfd54fd513a7033e8742bcf98ece5f9ad0bc082/.github/workflows/build-test-publish.yaml).

- Confirm the organization owns and controls the `Clc.Deployment.AspNetCore` NuGet package ID and has assigned its maintainers.
- Verify NuGet.org trusted publishing for `clcdpc/clc-deployment`, workflow file `build-test-publish.yaml` (NuGet's policy form takes the filename without `.github/workflows/`), and the `nuget-production` GitHub environment. The workflow uses NuGet profile `mfields` and needs no username secret or durable API key.

The current repository, toolkit source and companion package use the MIT License, matching the companion package expression. The previously published `0.1.0-beta.2` artifacts came from the predecessor repository and remain licensed under AGPL-3.0-only; their source revision is not part of this repository. Consumer teams own acceptance for their applications. Live acceptance for this candidate remains **NOT RUN**. [MIT License](../LICENSE) · [IIS acceptance](iis-verification.md)

## Publication conflicts and time limits

Asset names must match exactly, including case. Application releases require `release.zip`. Each new component release requires exactly its two assets. A draft can resume with missing assets. An unexpected or duplicate name, including `Release.zip`, stops publication even when the bytes match. Preserve the release and inspect its assets. For an immutable release with a conflicting name, issue a new authorized tag for the corrected release.

After a tag lookup misses, the publisher requests up to 100 releases per page until it finds the exact tag or exhausts the collection. It continues when GitHub advertises a next page, including after a short page. The lookup has no fixed release-count limit. All requests, redirects and response reads in one lookup share a five-minute deadline. Each JSON response is limited to 4 MiB. If a page fails, repeats or times out, retry after inspecting the release. The publisher requires a completed lookup before creating a draft.

Each existing release asset has a separate five-minute download deadline, including redirects. Application requests also have a 60-second limit to receive headers per request. SHA-256 verification reads 64 KiB at a time and requires the exact verified length, up to 1 GiB per application asset or 256 MiB per toolkit asset.
