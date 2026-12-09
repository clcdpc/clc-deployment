# GitHub setup

## 1. Restrict GitHub Actions

Pin reusable workflow and action revisions. Protect the privileged runner with runner access restrictions that exclude arbitrary branches, pull requests and untrusted workflows. Restrict release actors using repository or organization policies. Keep build and test jobs on GitHub-hosted runners.

## 2. Protect release tags

Restrict release tag creation to release operators or authorized workflows. Protect published tags from update or deletion. Enable immutable releases for the consumer repository.

## 3. Protect master

Use status checks and branch protections on master. Stable production releases require protected master ancestry. Authorized DEV tags may select unmerged commits.

## 4. Create deployment environments

Create `<application-id>-dev` and `<application-id>-production` for both commissioning and tagged releases. Set `CLC_RUNTIME_ACCOUNT` to each target's expected IIS account name. Optionally set `CLC_HTTPS_BINDINGS` to that target's binding JSON array with installed certificate thumbprints. Define both variables exclusively in the target environments. Enter the runtime credentials directly in IIS Manager after GitHub initialization. [Commissioning options](contracts.md#consumer-release-configuration-contract-3) · [Pool identity setup](setup-guide.md#3-configure-the-stopped-site-and-pool)

Remove every repository and organization definition of both variables, including empty definitions. The hosted admission job rejects a dispatch if either variable resolves to a nonempty value in its GitHub `vars` context, including a value made up of whitespace. GitHub applies scope precedence, so an empty repository definition can mask an organization definition. A successful admission confirms only that the job saw no nonempty value for either variable. Check both broader scopes in GitHub settings to confirm removal. [GitHub variable precedence](https://docs.github.com/en/actions/reference/workflows-and-actions/variables#configuration-variable-precedence)

Keep **Deployment branches and tags** set to **No restriction** without deployment approval gates so authorized tags can deploy unattended. Protected tags, release admission, and actor restrictions govern release jobs. The commissioning workflow independently admits dispatches only from protected `master`. [GitHub deployment branches and tags](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags)

Preview, Initialize, and Validate use `deployment: false` to read target variables while keeping GitHub deployment history for application releases. Find commissioning evidence in the workflow run, its summary, and the protected local host records. [GitHub environments without deployments](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/control-deployments#using-environments-without-deployments)

### Migrate beta.14 commissioning

Previously released beta.14 workflow revisions retain their original routing and password behavior. For consumers that created `<application-id>-dev-commissioning` or `<application-id>-production-commissioning`, migrate each target as follows.

1. Remove `CLC_RUNTIME_PASSWORD` from GitHub environment secrets and any repository or organization secret locations used for commissioning.
2. Rotate the runtime account password if it may have been exposed through an unrestricted environment.
3. Set `CLC_RUNTIME_ACCOUNT` in the ordinary target environment and move any optional `CLC_HTTPS_BINDINGS` there.
4. Remove repository and organization definitions of both variables, including empty definitions.
5. Update the consumer commissioning workflow and its immutable toolkit pins to the simplified released version. Use `deployment: false` for the commissioning host job.
6. Verify **Preview** for a fresh host or **Validate** for an existing managed host. Confirm the ordinary target in the workflow run and check that deployment history continues to show tagged releases.
7. Remove the obsolete environments after every retained workflow that references them has migrated or been retired.

## 5. Register deployment runners

Use separate dedicated Windows servers and runner labels for DEV and Production. Restrict each privileged runner to its owning application repository and eligible workflows. Labels route jobs. Runner access settings control which workflows may reach the runner. Configure the expected IIS host according to the [setup guide](setup-guide.md).

Use an elevated deployment account and preferably a separate least-privilege IIS account. The infrastructure administrator protects the runner workspace, application configuration, release inputs and deployment records from untrusted changes. Windows grants and ownership remain under administrator control. [Windows host trust and access](contracts.md#runtime-access-policy)

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity in the hosted admission step and pin the toolkit checkout to the reviewed shared revision. The job admits the protected `master` workflow before scheduling the self-hosted runner. Preview, Initialize and Validate use the release job's target environment and concurrency group. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
