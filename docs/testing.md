# Qualification

The [foundation workflow](../.github/workflows/build-test-publish.yaml) selects the exact PR head or tag commit and provisions pinned PowerShell, Pester, and .NET. It runs the packed companion matrix, conventional and prequalified application package tests, the Windows foundation suite, and the toolkit distribution verification. The GitHub setup checker workflow runs its API fixtures and actionlint with the [pinned tools](../tools/github-setup-check/tests/actionlint.lock.json).

## Local Windows tests

Run the foundation under the exact pinned version of PowerShell and supply a verified Pester manifest.

```powershell
& tools/Test-Foundation.ps1 -PesterManifestPath $verifiedPesterManifest
```

The lifecycle suite uses real NTFS and simulated IIS. It covers the read-only deployment directory access check, effective hosting checks during Validate, validation and staging retries, target locking, external configuration updates, verified backups, replacement, shutdown when state is unreadable, prior-release restore, repair-forward, and release ordering. Archive tests also check the in-process hosting declaration. Windows process tests verify helper and child cleanup on exit, timeout, output overflow, and cancellation, including from inside a containing job. TLS tests use local test-owned peers and exercise certificate rejection, local address selection, and the expected readiness response.

Release fixtures exercise source and producer checks, transport media types and exact artifact digests, immutable publication, metadata-only routing, and retries from the published release. Run `tools/Test-ClcDeploymentAspNetCore.ps1` to validate the candidate package through an isolated NuGet restore and exact lock. Run `tools/Test-Candidate.ps1` from committed source to confirm distribution reproducibility and the exported API.

## Disposable IIS

The hosted Windows Server 2022 job installs the verified x64 .NET 10 Hosting Bundle. Only the disposable GitHub-hosted runner is authorized to run native Preview, create and adopt a dedicated HTTPS site, and deploy the fixture. It checks automatic certificate selection, fresh HTTP and SNI HTTPS, and reload of unassigned SNI without HTTP.sys registration. A manual-start simulation serves a synthetic HTTP challenge over loopback, assigns a trusted fixture certificate externally and stops IIS. Separate probes exercise ConfigureHttps assignment, missing bindings, idempotence, Validate before and after HTTP removal, canonical readiness and rejection of another name. No public DNS or ACME service is involved. It verifies IIS settings during adoption, first readiness and Validate with inherited in-process hosting, a correctable application error, a successful upgrade, and restore after an incomplete IIS configuration. It addresses a temporary local SMB share by an active local IPv4 address to check overlap rejection during Preview, Validate, deployment, and restore. The test verifies persistent-file preservation and cleans up its own share, site, pool, account and certificate. Local runs report this coverage as **NOT RUN**.

Use the [live IIS acceptance checklist](iis-verification.md) for the real worker, dependencies and client-facing route.

## Consumer examples

The packed consumer matrix runs a .NET 10 validator through the native launcher. It compares the original two-variable helper with the isolated validator, checks the machine and disposable Unicode configuration paths under synthetic parent settings, and verifies safe diagnostics. The disposable IIS upgrade also checks the installed files, IIS configuration, worker and deployment state after a rejected configuration.

Run `tests/Test-PackedCompanion.ps1 -DotnetPath $sdk.dotnetPath -OutputRoot $freshOutput -ToolsRoot $tools` on clean committed source. Choose a fresh output directory outside the checkout so the synthetic packages do not inherit the toolkit version from `Directory.Build.props`. Use the [consumer verification setup](shared-release-orchestration.md#verify-a-consumer) to provision these tools. The matrix restores an isolated candidate, tests manual metadata, local and strictly bound releases, exercises HTTP readiness, then installs the documented examples in a temporary consumer. It builds the referenced application and library, checks separate test results, reopens archives for all four routes, and verifies a custom prequalified publish. Both conventional and prequalified archives must retain the sanitized `config/example.json` byte for byte. The fixture uses its own Git commit and never publishes.

The companion build restores the [compiler analyzer](../src/Clc.Deployment.Metadata/Clc.Deployment.Metadata.csproj) from NuGet.org with its own lock. Its private Roslyn reference adds no application package dependencies. Only direct automatic web builds enable the packaged analyzer.

The packed matrix checks the generated metadata against source and MSBuild attributes and rejects a cleared application ID. It verifies the archived companion against the restored package, substitutes another packed DLL without changing the dependencies, and checks both ordinary and Windows-specific frameworks. Its prequalified fixture restores and publishes with a custom intermediate path, rejects an ordinary lock with an extra mock project and the same companion, and checks the manifest digest for explicit and project-specific locks. It also exercises the explicitly reported no-lock path.

The same-path fixture packs `Example.Support` 1.0.0 and 2.0.0 into the isolated feed. A locked release restore selects 2.0.0. The fixture checks the manifest digest and archived payload, then restores 1.0.0 into a different intermediate directory with the same lock path. Verification must reject the rewrite before creating a ZIP. A separate locked release restore confirms NU1004. The fixture also checks a changed request with the same resolved version, a byte-only change against the captured digest and unchanged release assets and publish files.

Private repository fixtures match Actions identity to simulated repository metadata and cover protected and unprotected master, visibility changes, tag movement, Production ancestry and artifact-only routing. The prequalified fixture checks the repository again at publication, routing and simulated deployment. The checker distinguishes licensing responses from other denials.

The caller fixtures mutate the documented mappings and run the hosted admission step against a simulated GitHub API, checking target and group outputs and their absence on rejection. Release fixtures verify DEV and Production groups and only a negative deploy flag for beta and RC. Setup fixtures exercise selected repository access, public eligibility, partial API visibility and ambiguous membership. The integration command must reject broken wiring, unreachable verification, branch-only release jobs, PR-only commissioning, skipped prerequisites and matrices on conventional calls before creating the output directory. Controls include protected-ref guards, additional prerequisites, a runtime condition with a review warning and a custom producer with its own project, conditions and tag filter. The documented caller must produce all four archives with `-Full`.

Run `tests/Test-ConventionalPackage.ps1 -DotnetPath $sdk.dotnetPath -Work $newDirectory` for locked restores, failed discovery and qualification, changed locks and prequalified compatibility. The foundation also exercises the admission function with dispatch contexts and the release entry points with recorded HTTP fixtures. Caller checks cannot establish a consumer's effective GitHub policies or live acceptance.
