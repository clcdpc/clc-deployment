# GitHub setup

## 1. Restrict GitHub Actions

Set the default workflow permission to read repository contents. Allow the pinned actions and reusable workflows, including checkout and artifact upload. Grant the tagged caller the permissions shown in the [release example](examples/shared-conventional-build.yml), including OIDC for the shared jobs and contents write only for publication. The called workflow cannot elevate the caller's token. Review workflow and configuration changes as privileged code. Pin reusable workflow and action revisions. Protect the privileged runner with runner access restrictions that exclude arbitrary branches, pull requests and untrusted workflows. Restrict release actors using repository or organization policies. Keep build and test jobs on GitHub-hosted runners.

## 2. Protect release tags

Restrict release tag creation to release operators or authorized workflows. Protect published tags from update or deletion. Verify effective bypass lists and overlapping rulesets. Enable [immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases) in the consumer repository before publication.

## 3. Protect master

Use status checks and branch protections on master. Stable production releases require protected master ancestry. Authorized DEV tags may select unmerged commits.

## 4. Create deployment environments

Create `<application-id>-dev` and `<application-id>-production` for both commissioning and tagged releases. Set `CLC_RUNTIME_ACCOUNT` to each target's expected IIS account name. Optionally set `CLC_HTTPS_BINDINGS` to that target's binding JSON array with installed certificate thumbprints. Define both variables exclusively in the target environments. Enter the runtime credentials directly in IIS Manager after GitHub initialization. [Commissioning options](contracts.md#host-initialization) · [Pool identity setup](setup-guide.md#complete-application-provisioning)

Remove every repository and organization definition of both variables, including empty definitions. The hosted admission job rejects a dispatch if either variable resolves to a nonempty value in its GitHub `vars` context, including a value made up of whitespace. GitHub applies scope precedence, so an empty repository definition can mask an organization definition. A successful admission confirms only that the job saw no nonempty value for either variable. Check both broader scopes in GitHub settings to confirm removal. [GitHub variable precedence](https://docs.github.com/en/actions/reference/workflows-and-actions/variables#configuration-variable-precedence)

Ensure **Deployment branches and tags** permits commissioning from protected master and the target's authorized release tags. For DEV, allow branch `master` and tag pattern `v*.*.*-dev.*`. For Production admit master and stable version tags. Protected tags, release admission, and actor restrictions govern release jobs. The commissioning workflow independently admits dispatches only from protected `master`. [GitHub deployment branches and tags](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags)

Preview, Initialize, and Validate use `deployment: false` to read target variables while keeping GitHub deployment history for application releases. Find commissioning evidence in the workflow run, its summary, and the protected local host records. [GitHub environments without deployments](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/control-deployments#using-environments-without-deployments)

## 5. Register deployment runners

Use separate dedicated Windows servers and runner labels for DEV and Production. Restrict each privileged runner to its owning application repository and eligible workflows. Labels route jobs. Runner access settings control which workflows may reach the runner. Configure the expected IIS host according to the [setup guide](setup-guide.md).

1. In the application repository open **Settings → Actions → Runners → New self-hosted runner**. Select Windows x64. Follow GitHub's download and digest instructions in a dedicated directory on the prepared host. Use its temporary registration token locally and select service operation. [Runner registration](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners)
2. Use the machine name and add the target ID to the default `self-hosted`, `Windows` and `X64` labels. Only the intended server should match all four. Confirm service executable path, running state and Log On As account. Check the matching online, idle runner in GitHub.
3. Verify the service PATH resolves Git and stable x64 PowerShell 7.6.6 or later within 7.x. Restart the idle service after PATH changes. Confirm the actual machine and shell in Preview. Check outbound [runner connectivity](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#communication) before troubleshooting IIS.
4. Confirm the effective actor and workflow restrictions before enabling privileged use. Repository scope alone permits other eligible workflows in that repository. Keep untrusted PRs and arbitrary workflows away from the service. Use organization runner group restrictions where applicable.

Use an elevated deployment account and a separately managed least-privilege IIS account. The infrastructure administrator protects the runner workspace, application configuration, release inputs and deployment records from untrusted changes. Windows grants and ownership remain under administrator control. [Windows host trust and access](contracts.md#runtime-access-policy)

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity once in `.clc/release.json` and pin the caller to its shared revision. The job admits the protected `master` workflow before scheduling the self-hosted runner. Preview, Initialize and Validate use the release job's target environment and concurrency group. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
