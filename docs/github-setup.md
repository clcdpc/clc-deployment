# GitHub setup

## 1. Restrict GitHub Actions

Set the default workflow permission to read repository contents. Allow the pinned actions and reusable workflows, including checkout and artifact upload. Grant the tagged caller the permissions shown in the [release example](examples/shared-conventional-build.yml), including OIDC for the shared jobs and contents write only for publication. The called workflow cannot elevate the caller's token. Review workflow and configuration changes as privileged code. Pin reusable workflow and action revisions. Protect the privileged runner with runner access restrictions that exclude arbitrary branches, pull requests and untrusted workflows. Restrict release actors using repository or organization policies. Keep build and test jobs on GitHub-hosted runners.

### Private repository compatibility

Keep branch and tag protection wherever available. When GitHub licensing prevents enforcement in a private consumer, an administrator can accept the missing master protection and release tag creation, update and deletion restrictions. First review who can change Actions variables, workflows and application code, push tags or use privileged runners. Trust every such contributor with releases and runner access. Private visibility alone cannot isolate a runner.

1. Read the consumer's numeric ID with `gh api repos/OWNER/REPO --jq .id`.
2. In the consumer's **Settings → Secrets and variables → Actions → Variables**, set the repository variable `CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID` to that exact decimal ID. Reserve this name for repository scope. GitHub's `vars` context supplies an effective value without its scope.
3. Keep the [target environments](#4-create-deployment-environments), runner restrictions, immutable Releases and all available protections. No deployment reviewer or additional token is required. Follow the [consumer upgrade steps](shared-release-orchestration.md#upgrade-a-pin).

When GitHub reports an unprotected master, the workflow compares the opt-in to the [Actions repository ID](https://docs.github.com/en/actions/reference/workflows-and-actions/variables) and reads [current repository metadata](https://docs.github.com/en/rest/repos/repos#get-a-repository) with its existing token. Both the ID and full name must match Actions, with Boolean `private: true` and visibility `private`. Missing evidence, API failures and public or internal visibility cannot grant the exception. The administrator confirms the licensing limitation. Deployment does not query plan or ruleset APIs.

Restore the rules in sections 2 and 3 and delete the variable to return to strict operation. Check for inherited definitions and start a new run. The toolkit still requires a master dispatch for commissioning, current tag and source identity for all channels and master ancestry for Production. Native tag permissions are administered in GitHub. The workflow checks the tag's commit. Review effective actor policy in GitHub.

## 2. Protect release tags

Restrict release tag creation to release operators or authorized workflows. Protect published tags from update or deletion. Verify effective bypass lists and overlapping rulesets. Enable [immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases) in the consumer repository before publication.

## 3. Protect master

Use status checks and branch protections on master. Stable production releases require master ancestry even under the [private exception](#private-repository-compatibility). Authorized DEV tags may select unmerged commits.

## 4. Create deployment environments

Create `<application-id>-dev` and `<application-id>-production` for both commissioning and tagged releases. Set `CLC_RUNTIME_ACCOUNT` to each target's expected IIS account name. Optionally set `CLC_HTTPS_BINDINGS` to that target's binding JSON array with installed certificate thumbprints. Define both variables exclusively in the target environments. Enter the runtime credentials directly in IIS Manager after GitHub initialization. [Commissioning options](contracts.md#host-initialization) · [Pool identity setup](setup-guide.md#complete-application-provisioning)

Remove every repository and organization definition of both variables, including empty definitions. The hosted admission job rejects a dispatch if either variable resolves to a nonempty value in its GitHub `vars` context, including a value made up of whitespace. GitHub applies scope precedence, so an empty repository definition can mask an organization definition. A successful admission confirms only that the job saw no nonempty value for either variable. Check both broader scopes in GitHub settings to confirm removal. [GitHub variable precedence](https://docs.github.com/en/actions/reference/workflows-and-actions/variables#configuration-variable-precedence)

Ensure **Deployment branches and tags** uses selected branches and tags for commissioning from master and the target's authorized release tags. For DEV, allow branch `master` and tag pattern `v*.*.*-dev.*`. For Production allow branch `master` and a tag rule covering stable versions. A glob such as `v*.*.*` also matches prereleases. The shared workflow independently routes only stable versions to Production and admits commissioning only from master. [GitHub deployment branches and tags](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags)

Preview, Initialize, and Validate use `deployment: false` to read target variables while keeping GitHub deployment history for application releases. Find commissioning evidence in the workflow run, its summary, and the protected local host records. [GitHub environments without deployments](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/control-deployments#using-environments-without-deployments)

## 5. Register deployment runners

Use one organization runner service on each [prepared Windows server](setup-guide.md). All authorized applications on a server share its elevated deployment account. Give each application a unique ID, dedicated site, pool and separate least-privilege IIS identity. Protect the service directory, workspace, release inputs and deployment records. [Windows host access](contracts.md#runtime-access-policy)

| Channel | Organization runner group | Consumer environment and target |
| --- | --- | --- |
| DEV | `clc-deployment-dev` | `<application-id>-dev` |
| Production | `clc-deployment-production` | `<application-id>-production` |

1. In **Organization Settings → Actions → Runner groups**, create the two groups with **Selected repositories**. Maintain independent allowlists through [clc-github-policies](https://github.com/clcdpc/clc-github-policies). Approve each application repository separately for each server it needs. DEV access grants no Production access. The [same-organization reusable workflows](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations) use the caller's access.
2. Review all eligible workflows before granting access. An authorized repository can run elevated code on a persistent server shared with other applications. Keep native **Restrict actors** active across workflows and events for trusted operators. Protect workflow changes and release inputs. Use group workflow restrictions where supported and practical, including both pinned shared workflows that define the privileged jobs. Check these restrictions again on pin changes. CLC requires no mandatory deployment reviewers.
3. In **Organization Settings → Actions → Runners**, [register a Windows x64 runner](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners) on each server. Verify the download digest, use the temporary token locally and select its intended group during registration. Install as a service under the approved deployment identity. Keep the default labels. No custom label, runner name or routing variable belongs in the consumer. Keep specialized test runners separate.
4. Confirm the executable, service account, elevated access and running state. Verify Git and stable x64 PowerShell 7.6.6 or later within 7.x on the service PATH and check [outbound connectivity](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#communication). Restart the idle service after PATH changes. Audit each group for exactly its intended online runner.
5. Dispatch read-only **Preview** from master for each authorized channel. Verify the actual runner, machine, shell, target and environment before any mutation. For a managed installation follow with **Validate**. If queued, check the caller allowlist, public eligibility, workflow restrictions, environment rules and service status. A busy online runner can finish its current job first. Investigate additional members before proceeding because [group routing](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/choose-the-runner-for-a-job) can select any member.

GitHub's [self-hosted group guide](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) lists Free organizations and selected repository access. Check workflow restrictions separately against the available plan. GitHub recommends private repositories. For a public caller, explicitly enable public access on its group only after blocking untrusted contributions, including fork PRs, from reaching the service. Review other workflows for generic self-hosted selectors that could also reach this runner. The shared workflows' admission checks protect only their own jobs.

### Migrate repository runners

1. Inventory callers, pins, pending jobs and retries per server. Coordinate all consumers sharing that server. Earlier pins still select application labels. Keep their original runners available until the coordinated maintenance window, or defer cutover if any consumer still needs regular use of them.
2. Freeze release tags, dispatches and reruns. Drain running jobs and resolve queued work, failed deployments and pending recovery before stopping old services. Record the old registrations, service identities and pin set. Preserve IIS, host records and backups.
3. Disable the old registrations before enabling the organization service. Never add legacy application labels to it. Apply the reviewed group allowlists and [upgrade consumer pins and locks](shared-release-orchestration.md#upgrade-a-pin) together while releases remain paused. Remove any old `runner_group` argument to the setup checker.
4. Audit access and run Preview, then Validate on managed targets. Resume authorized releases after verification, DEV first. Retire old registrations after accounting for older retry paths. For a required old-pin retry or reversal, freeze again, drain and disable shared execution first, restore the matching legacy service and pins under change control, and verify routing before resuming. Rerunning an old workflow retains its original routing.

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity once in `.clc/release.json` and pin the caller to its shared revision. The job checks the `master` workflow and repository policy before scheduling the self-hosted runner. Preview, Initialize and Validate use the release job's target environment and concurrency group. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
