# GitHub setup

## 1. Restrict GitHub Actions

Pin reusable workflow and action revisions. Protect the privileged runner with runner access restrictions that exclude arbitrary branches, pull requests and untrusted workflows. Restrict release actors using repository or organization policies. Keep build and test jobs on GitHub-hosted runners.

## 2. Protect release tags

Restrict release tag creation to release operators or authorized workflows. Protect published tags from update or deletion. Enable immutable releases for the consumer repository.

## 3. Protect master

Use status checks and branch protections on master. Stable production releases require protected master ancestry. Authorized DEV tags may select unmerged commits.

## 4. Create deployment environments

Create separate DEV and Production environments. Set the nonsecret `CLC_RUNTIME_ACCOUNT` variable to each target's expected IIS account name. For automated HTTPS, set `CLC_HTTPS_BINDINGS` to the target's binding JSON array, including the thumbprint of an installed certificate for each hostname. For automated SpecificUser commissioning, place the matching password in the protected environment secret `CLC_RUNTIME_PASSWORD`. Keep secret access limited to trusted workflows and eligible targets. Configure the environments to allow eligible tagged releases to deploy unattended. [Commissioning options](contracts.md#consumer-release-configuration-contract-3)

## 5. Register deployment runners

Use separate dedicated Windows servers and runner labels for DEV and Production. Restrict each privileged runner to its owning application repository and eligible workflows. Labels route jobs. Runner access settings control which workflows may reach the runner. Configure the expected IIS host according to the [setup guide](setup-guide.md).

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity in the hosted admission step and pin the toolkit checkout to the reviewed shared revision. The job admits the protected `master` workflow before scheduling the self-hosted runner and uses the same target concurrency group as deployment. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
