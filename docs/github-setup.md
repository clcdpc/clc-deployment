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

Use separate dedicated Windows servers and runner labels for DEV and Production. Restrict each privileged runner to its owning application repository and eligible workflows. Labels route jobs. Runner access settings control which workflows may reach the runner. Configure the expected IIS host according to the [setup guide](setup-guide.md).

1. In the application repository open **Settings → Actions → Runners → New self-hosted runner**. Select Windows x64. Follow GitHub's download and digest instructions in a dedicated directory on the prepared host. Use its temporary registration token locally and select service operation. [Runner registration](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners)
2. Use the machine name and add the target ID to the default `self-hosted`, `Windows` and `X64` labels. Only the intended server should match all four. Confirm service executable path, running state and Log On As account. Check the matching online, idle runner in GitHub.
3. Verify the service PATH resolves Git and stable x64 PowerShell 7.6.6 or later within 7.x. Restart the idle service after PATH changes. Confirm the actual machine and shell in Preview. Check outbound [runner connectivity](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#communication) before troubleshooting IIS.
4. Confirm the effective actor and workflow restrictions before enabling privileged use. Repository scope alone permits other eligible workflows in that repository. Keep untrusted PRs and arbitrary workflows away from the service. Use organization runner group restrictions where applicable.

Use an elevated deployment account and a separately managed least-privilege IIS account. The infrastructure administrator protects the runner workspace, application configuration, release inputs and deployment records from untrusted changes. Windows grants and ownership remain under administrator control. [Windows host trust and access](contracts.md#runtime-access-policy)

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity once in `.clc/release.json` and pin the caller to its shared revision. The job checks the `master` workflow and repository policy before scheduling the self-hosted runner. Preview, Initialize and Validate use the release job's target environment and concurrency group. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
