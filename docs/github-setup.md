# GitHub setup

## 1. Restrict GitHub Actions

Pin reusable workflow and action revisions. Protect the privileged runner with runner access restrictions that exclude arbitrary branches, pull requests and untrusted workflows. Restrict release actors using repository or organization policies. Keep build and test jobs on GitHub-hosted runners.

## 2. Protect release tags

Restrict release tag creation to release operators or authorized workflows. Protect published tags from update or deletion. Enable immutable releases for the consumer repository.

## 3. Protect master

Use status checks and branch protections on master. Stable production releases require protected master ancestry. Authorized DEV tags may select unmerged commits.

## 4. Create deployment environments

Create `<application-id>-dev` and `<application-id>-production` for tagged releases. Set the nonsecret `CLC_RUNTIME_ACCOUNT` variable to each target's expected IIS account name. Keep **Deployment branches and tags** set to **No restriction** with unattended deployment. Protected tags, release admission, and actor restrictions govern release jobs.

### Commissioning environments

For automated commissioning, manually create `<application-id>-dev-commissioning` and `<application-id>-production-commissioning` before dispatching the workflow. In each environment select **Selected branches and tags**, add a single **Branch** rule named `master`, and allow no tags. Protect `master` as described above. GitHub can create a referenced environment without deployment protection rules, so set the exact branch rule before adding a password. [GitHub deployment branches and tags](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags)

Set `CLC_RUNTIME_ACCOUNT` in each commissioning environment as well as its release environment. Set optional `CLC_HTTPS_BINDINGS` in the commissioning environment to that target's binding JSON array and installed certificate thumbprints. For optional password-based commissioning, store `CLC_RUNTIME_PASSWORD` exclusively in the matching protected commissioning environment. Keep the password out of release environments, repository and organization secrets, workflow inputs, and consumer configuration files. [Commissioning options](contracts.md#consumer-release-configuration-contract-3)

If a runtime password was previously put in an unrestricted release environment, remove it there, create and protect the commissioning environment, and rotate the password if prior exposure was possible. Store the appropriate replacement only in the protected commissioning environment.

## 5. Register deployment runners

Use separate dedicated Windows servers and runner labels for DEV and Production. Restrict each privileged runner to its owning application repository and eligible workflows. Labels route jobs. Runner access settings control which workflows may reach the runner. Configure the expected IIS host according to the [setup guide](setup-guide.md).

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity in the hosted admission step and pin the toolkit checkout to the reviewed shared revision. The job admits the protected `master` workflow before scheduling the self-hosted runner. It uses the commissioning environment and shares the release job's target and concurrency group. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
