# Optional GitHub setup checker

The reusable checker is a read-only diagnostic for one-time setup. It runs on GitHub-hosted Windows and uses bounded, GET-only settings requests. Its diagnostic output shows configuration findings and omits sensitive request and response data. Routine releases rely on the repository's GitHub controls. [Reusable checker](../.github/workflows/check-github-setup.yml) · [Setup guide](setup-guide.md)

Pin the [manual diagnostic example](examples/check-github-setup.yml) to a reviewed commit. The reusable workflow pins its own checker source. To use capability detection with beta.23, update only the optional `check-github-setup.yml@<full-sha>` call to a revision containing the fix. Leave existing release and commissioning pins and application dependencies unchanged.

Supply `application_id`, optionally `channel` (DEV by default or Production), `integration_branch` (master by default) and `check_release_immutability` (true by default). The application and channel determine the environment. Only the channel selects the [organization runner group](github-setup.md#5-register-deployment-runners).

The seven default categories cover branch and tag protection, native Restrict actors, workflow trigger, environment, runner group and release immutability. Use the [Actions audit](github-setup.md#policy-commands) to verify all-workflow actor coverage, human eligibility and event access for tag pushes and commissioning. The environment check recognizes master and the DEV tag pattern `v*.*.*-dev.*` and requests review for additional custom patterns.

Each category reports CONFIGURED, NEEDS CONFIGURATION or CHECK MANUALLY. Confirmed discrepancies take precedence over incomplete evidence. The checker leaves actor policies and workflow code for separate review. Hidden bypass, denied reads, malformed responses and incomplete pagination can also require manual review. Keep any optional inspection token read-only and narrowly scoped.

## Runner group findings

The [group and member inventories](https://docs.github.com/en/rest/actions/self-hosted-runner-groups) must show selected access for the exact caller, public eligibility where needed and one online Windows runner with default `self-hosted`, `Windows` and `X64` labels. Busy still counts as online. An empty self-hosted list needs registration. Investigate extra runners, including any hosted capacity. Verify the physical host, service installation, identity and effective workflow access separately.

The checker reads the [organization](https://docs.github.com/en/rest/orgs/orgs#get-an-organization) once. A matching Free organization rules out [larger runners](https://docs.github.com/en/actions/concepts/runners/larger-runners). Otherwise the checker requests hosted inventory even without an advertised URL. With an unknown plan, only GitHub's explicit organization-wide unsupported response on the first hosted page (HTTP 404) also establishes non-applicability. Neither exception covers membership or self-hosted inventory.

If the plan is hidden, complete hosted inventory suffices. Generic 404s can conceal resources. For denied or incomplete reads, check authentication, rate limits and organization **Self-hosted runners** read access. GitHub Apps may lack **Organization plan** visibility. Keep consumer permissions unchanged. No PAT or new secret is required. Ask an administrator to [audit both groups](github-setup.md#policy-commands) or inspect the linked settings.

## Repository findings

The checker uses the [same private opt-in and current repository check](github-setup.md#private-repository-compatibility) as the workflows. It labels an unprotected master, an empty tag ruleset inventory or an explicit GitHub plan restriction on that inventory as an **accepted private repository exemption** under CHECK MANUALLY. These observations do not count as verified enforcement. Visible rulesets are still evaluated. Generic denials and incomplete evidence remain unresolved. A missing master remains a configuration error.

Commissioning shares the selected deployment environment. The checker evaluates that environment's unattended deployment policy and checks for a nonblank environment-scoped `CLC_RUNTIME_ACCOUNT` without displaying values. Insufficient access to the environment variables requires manual confirmation. Check broader scopes separately. If the environment inventory or protection settings are unavailable, confirm them in GitHub. [Deployment environments](github-setup.md#4-create-deployment-environments)

Tag protection distinguishes usable creation from immutability. A visible active creation restriction without tag-capable bypass reports NEEDS CONFIGURATION, including a proven overlapping blocker that another ruleset cannot override. Creator bypass of a combined creation/update/deletion ruleset requires independent immutability protection. Even when separate no-bypass update/deletion restrictions are visible, the checker reports CHECK MANUALLY for designated creators and effective permissions across all applicable rulesets. Complex or partially excluded scopes remain manual where coverage cannot be established. [Release tag setup](github-setup.md#2-protect-release-tags)

The Release immutability category accepts enabled settings, including owner enforcement. For a denial, 404 or conflicting settings, ask an administrator to [audit PrivateDeployment and ImmutableReleases](github-setup.md#policy-commands). The policy tool can corroborate a disabled-setting 404 with administration access. The checker leaves it unresolved. Enable [release immutability](github-setup.md#2-protect-release-tags) before publication if disabled. Disabling this diagnostic category or opting into private compatibility never waives the publisher's independent requirement for Boolean `immutable=true` on the actual Release.

## Outputs and verification

The outputs are `status`, `configured_count`, `needs_configuration_count` and `manual_count`. The summary supplies settings navigation and links for unresolved observations. The server and application owners coordinate permission and scope for live deployment and recovery verification. [IIS acceptance](iis-verification.md)

Run the mocked API tests, syntax, workflow YAML/actionlint and documentation-link checks with `tools/github-setup-check/tests/Test.ps1 -PesterManifestPath <verified-Pester.psd1> -ActionlintPath <verified-actionlint.exe>`. Dependencies remain pinned in the existing lock files. Offline tests do not establish actual IIS or independent-identity qualification.
