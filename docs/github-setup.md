# GitHub setup

## Onboard an IIS application

CLC uses [clc-github-policies](https://github.com/clcdpc/clc-github-policies#readme) to provision GitHub controls. Other administrators can configure the same controls directly using sections 1–6. Neither commissioning nor release workflows call the policy tool.

1. Choose the consumer repository, unique application ID and authorized channels. Add an `IisDeployment` entry to the [policy inventory](https://github.com/clcdpc/clc-github-policies/blob/master/inventory.json) with `Repository` and `ApplicationName`. Use `DevOnly: true` to withhold Production access.
2. Review `TagCreator` and `RequiredChecks` for this repository. Run a representative PR before requiring new checks. For scoped Actions policies, make the actual producer path available in `.clc/release.json` on `master`. Review workflow code and public or fork exposure before granting runner access.
3. [Audit and preview](#policy-commands) the repository. Resolve conflicts and incomplete reads. Apply only approved changes, then re-audit master, required checks, both tag rulesets, environment refs, actor restrictions, any [private opt-in](#private-repository-compatibility) and [release immutability](#2-protect-release-tags).
4. Reconcile [runner group access](#5-register-deployment-runners) from the complete inventory. Configure [target variables](#4-create-deployment-environments) and [prepare the host](setup-guide.md). Install a shared runner only for a new server. Re-audit after registration.
5. [Verify the consumer](shared-release-orchestration.md#verify-a-consumer), including immutable pins, dependency locks and application-specific gates. Run the [read-only GitHub diagnostic](github-setup-check.md) per channel. Resolve findings and verify anything the token cannot inspect.
6. Dispatch **Preview** from `master` and check the actual machine, runner, environment and target. For a new target, **Initialize**, [complete host provisioning](setup-guide.md#complete-application-provisioning), then **Validate**. For an initialized target with missing bindings or an unassigned certificate use [ConfigureHttps](setup-guide.md#enable-https-on-a-managed-host) when requested by Preview. If assignment is deferred, [provision the certificate](setup-guide.md#provision-a-deferred-certificate) before validation. For a compliant managed target go directly to **Validate**. [Adoption](setup-guide.md#adopt-an-existing-host) is a separate decision for existing unmanaged resources.
7. Run a controlled [DEV release](deployment.md), verify [live acceptance and recovery](iis-verification.md), then proceed with Production only when authorized.

### Policy commands

Run from a reviewed policy checkout with PowerShell 7 and an authenticated GitHub CLI. Replace the example repository. Review each preview before running its write command. Apply repository and organization changes separately.

```powershell
$policy = './scripts/Set-ClcRepositoryPolicy.ps1'
$app = @{ Inventory = './inventory.json'; Repository = 'clcdpc/clc-api' }
& $policy @app -DiscoverChecks
& $policy @app -Audit
& $policy @app                         # Read-only preview
& $policy @app -Apply -Confirm         # Approved repository changes
& $policy @app -Audit -PassThru

$groups = @{ Inventory = './inventory.json'; Area = 'RunnerGroups' }
& $policy @groups -Audit
& $policy @groups
& $policy @groups -Apply -Confirm      # Approved changes across both groups
& $policy @groups -Audit
```

The [IIS profile](https://github.com/clcdpc/clc-github-policies#iis-repository-setup-for-clcdeployment-beta23) covers `Branch`, `Tags`, `Environments`, `Actions`, `PrivateDeployment` and `ImmutableReleases`, including for DEV-only applications. For a focused audit use `& $policy @app -Area Actions -Audit` or `& $policy @app -Area PrivateDeployment,ImmutableReleases -Audit`. Keep the same `-Area` selection for preview, approved apply and verification.

An audit can report drift or manual work even when reads succeed. See [permissions and results](https://github.com/clcdpc/clc-github-policies#audit-preview-and-apply) and [group reconciliation](https://github.com/clcdpc/clc-github-policies#audit-and-reconcile). Never place policy administration credentials in consumer workflows.

## 1. Restrict GitHub Actions

Set the default workflow permission to read repository contents. Allow the pinned actions and reusable workflows, including checkout and artifact upload. Grant the tagged caller the permissions shown in the [release example](examples/shared-conventional-build.yml), including OIDC for the shared jobs and contents write only for publication. The called workflow cannot elevate the caller's token. Review workflow and configuration changes as privileged code. Pin reusable workflow and action revisions. Protect the privileged runner with runner access restrictions that exclude arbitrary branches, pull requests and untrusted workflows. Restrict release actors using repository or organization policies. Keep build and test jobs on GitHub-hosted runners.

Keep an active **Restrict actors** policy across all workflows. Policy automation can create it when absent. Existing GitHub policies remain authoritative and allowlists can differ by repository. Review changes at the owning repository or organization. At least one trusted human release operator needs write access, permission to create version tags and admission through every applicable actor rule. Allow tag `push` for release and `workflow_dispatch` for commissioning. Recheck inherited and scoped policies.

### Private repository compatibility

Keep branch and tag protection wherever available. When GitHub licensing prevents enforcement in a private consumer, an administrator can accept the missing master protection and release tag creation, update and deletion restrictions. First review who can change Actions variables, workflows and application code, push tags or use privileged runners. Trust every such contributor with releases and runner access. Private visibility alone cannot isolate a runner.

The policy audit recognizes an explicit licensing denial on each private ruleset read. **Exempt** records missing enforcement. A generic denial is unresolved. With both branch and tag exemptions and verified unprotected `master`, [PrivateDeployment](https://github.com/clcdpc/clc-github-policies#privatedeployment) can create or correct the repository variable `CLC_ALLOW_UNPROTECTED_PRIVATE_REPOSITORY_ID` using the exact decimal repository ID. Review this trust decision before applying. No ID belongs in inventory.

For independent provisioning, obtain the ID with `gh api repos/OWNER/REPO --jq .id` and set the variable under **Settings → Secrets and variables → Actions → Variables**. Reserve the name for repository scope. GitHub's `vars` context supplies an effective value without its scope. Keep the [target environments](#4-create-deployment-environments), runner restrictions, immutable releases and every available protection. No extra deployment token is required.

When GitHub reports an unprotected master, the workflow compares the opt-in to the [Actions repository ID](https://docs.github.com/en/actions/reference/workflows-and-actions/variables) and reads [current repository metadata](https://docs.github.com/en/rest/repos/repos#get-a-repository) with its existing token. Both the ID and full name must match Actions, with Boolean `private: true` and visibility `private`. Missing evidence, API failures and public or internal visibility cannot grant the exception. The administrator confirms the licensing limitation. Deployment does not query plan or ruleset APIs.

Restore the rules in sections 2 and 3 and delete the variable to return to strict operation. Check for inherited definitions and start a new run. The toolkit still requires a master dispatch for commissioning, current tag and source identity for all channels and master ancestry for Production. Native tag permissions are administered in GitHub. The workflow checks the tag's commit. Review effective actor policy in GitHub.

## 2. Protect release tags

Restrict `v*` creation to approved release operators or authorized workflows. Independently block updates, force pushes and deletion without creator bypass. Review inherited rules and overlapping scopes.

[ImmutableReleases](https://github.com/clcdpc/clc-github-policies#immutablereleases) accepts owner enforcement and can enable disabled repository settings on approved apply. For independent provisioning, enable [immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases) under **Settings → General → Releases** or verify owner enforcement before publication. This applies to private repositories and prereleases too. Enabling it later cannot repair a mutable publication.

## 3. Protect master

Require successful CI checks on `master` and block force pushes and deletion without broad bypass. Stable production releases require master ancestry even under the [private exception](#private-repository-compatibility). Authorized DEV tags may select unmerged commits.

## 4. Create deployment environments

Use `<application-id>-dev` and, when authorized, `<application-id>-production` for commissioning and tagged releases. Policy automation provisions environments and selected refs. CLC requires no deployment reviewers. Review existing gates and timers separately because they can pause unattended releases.

Administrators set `CLC_RUNTIME_ACCOUNT` to each target's expected IIS account name and optionally choose `CLC_HOSTNAME` or `CLC_HTTPS_BINDINGS` for [standard or explicit HTTPS](setup-guide.md#choose-https-settings). Define these variables exclusively in the target environments. Enter runtime credentials directly in IIS Manager after GitHub initialization. [Commissioning options](contracts.md#host-initialization) · [Pool identity setup](setup-guide.md#complete-application-provisioning)

Remove every repository and organization definition of these variables, including empty definitions. The hosted admission job rejects a dispatch if any of them resolves to a nonempty value in its GitHub `vars` context, including a value made up of whitespace. GitHub applies scope precedence, so an empty repository definition can mask an organization definition. A successful admission confirms only that the job saw no nonempty value for these settings. Hosted release routing also rejects broader `CLC_HOSTNAME` values before selecting a privileged runner. Check both broader scopes in GitHub settings to confirm removal. [GitHub variable precedence](https://docs.github.com/en/actions/reference/workflows-and-actions/variables#configuration-variable-precedence)

Ensure **Deployment branches and tags** uses selected branches and tags for commissioning from master and the target's authorized release tags. For DEV, allow branch `master` and tag pattern `v*.*.*-dev.*`. For Production allow branch `master` and a tag rule covering stable versions. A glob such as `v*.*.*` also matches prereleases. The shared workflow independently routes only stable versions to Production and admits commissioning only from master. [GitHub deployment branches and tags](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags)

Preview, Initialize, ConfigureHttps and Validate use `deployment: false` to read target variables while keeping GitHub deployment history for application releases. Find commissioning evidence in the workflow run, its summary, and the protected local host records. [GitHub environments without deployments](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/control-deployments#using-environments-without-deployments)

## 5. Register deployment runners

Use one organization runner service on each [prepared Windows server](setup-guide.md). All authorized applications on a server share its elevated deployment account. Give each application a unique ID, dedicated site, pool and separate least-privilege IIS identity. Protect the service directory, workspace, release inputs and deployment records. [Windows host access](contracts.md#runtime-access-policy)

| Channel | Organization runner group | Consumer environment and target |
| --- | --- | --- |
| DEV | `clc-deployment-dev` | `<application-id>-dev` |
| Production | `clc-deployment-production` | `<application-id>-production` |

1. Verify **Selected repositories** in **Organization Settings → Actions → Runner groups** against the full [policy inventory](#policy-commands). Reconcile each group's exact membership independently. Resolve unmanaged members manually. DEV access grants no Production access. The [same-organization reusable workflows](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations) use the caller's access.
2. Review all eligible workflows before granting access. An authorized repository can run elevated code on a persistent server shared with other applications. Protect workflow changes and release inputs. Use group workflow restrictions where supported and practical. Allow the exact pinned revisions of `application-release.yml` and `application-initialize.yml` that define the privileged jobs. Recheck these restrictions on pin changes.
3. Reuse the server's runner. On a new server, [register a Windows x64 runner](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners) under **Organization Settings → Actions → Runners**. Verify the download digest, use the temporary token locally and select the intended group. Install as a service under the approved deployment identity. Keep the default labels. No custom label, runner name or routing variable belongs in the consumer. Keep specialized test runners separate.
4. Confirm the executable, service account, elevated access and running state. Verify Git and stable x64 PowerShell 7.6.6 or later within 7.x on the service PATH and check [outbound connectivity](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#communication). Restart the idle service after PATH changes. Audit each group for exactly its intended online runner.

If a job queues, check the caller allowlist, public eligibility, workflow restrictions, environment rules and service status. A busy online runner can finish its current job first. Investigate additional members because [group routing](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/choose-the-runner-for-a-job) can select any member. [GitHub-hosted larger runners](https://docs.github.com/en/actions/concepts/runners/larger-runners) are unnecessary and unavailable on Free.

GitHub's [self-hosted group guide](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) lists Free organizations and selected repository access. Check workflow restrictions separately against the available plan. GitHub recommends private repositories. For a public caller, explicitly enable public access on its group only after blocking untrusted contributions, including fork PRs, from reaching the service. Review other workflows for generic self-hosted selectors that could also reach this runner. The shared workflows' admission checks protect only their own jobs.

### Migrate repository runners

1. Inventory callers, pins, pending jobs and retries per server. Coordinate all consumers sharing that server. Earlier pins still select application labels. Keep their original runners available until the coordinated maintenance window, or defer cutover if any consumer still needs regular use of them.
2. Freeze release tags, dispatches and reruns. Drain running jobs and resolve queued work, failed deployments and pending recovery before stopping old services. Record the old registrations, service identities and pin set. Preserve IIS, host records and backups.
3. Disable the old registrations before enabling the organization service. Never add legacy application labels to it. Apply the reviewed group allowlists and [upgrade consumer pins and locks](shared-release-orchestration.md#upgrade-a-pin) together while releases remain paused. Remove any old `runner_group` argument to the setup checker.
4. Audit access and run Preview, then Validate on managed targets. Resume authorized releases after verification, DEV first. Retire old registrations after accounting for older retry paths. For a required old-pin retry or reversal, freeze again, drain and disable shared execution first, restore the matching legacy service and pins under change control, and verify routing before resuming. Rerunning an old workflow retains its original routing.

## 6. Configure the release workflow

Copy the commissioning example to `.github/workflows/initialize-deployment.yml`. Set the expected repository and application identity once in `.clc/release.json` and pin the caller to its shared revision. The job checks the `master` workflow and repository policy before scheduling the self-hosted runner. Preview, Initialize, ConfigureHttps and Validate use the release job's target environment and concurrency group. Routine dispatch uses just the target and operation. [Shared release chain](shared-release-orchestration.md) · [Commissioning workflow example](examples/shared-host-commissioning.yml)

The optional diagnostic reports GitHub settings. The server and application owners coordinate permission and scope for live IIS acceptance on an isolated target. [GitHub setup diagnostic](github-setup-check.md) · [IIS acceptance](iis-verification.md)
