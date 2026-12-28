# clc-deployment repository guidance

This repository owns the IIS deployment toolkit, its ASP.NET Core companion and shared GitHub
workflows. Before development or operational work, read the [README](README.md),
[contracts](docs/contracts.md), [deployment and recovery guide](docs/deployment.md),
[toolkit acquisition guide](docs/installation.md), [setup guide](docs/setup-guide.md) and
[IIS verification checklist](docs/iis-verification.md).

## Scope and implementation

Read the request, linked issues, approved decisions and relevant code. Identify what must change
and what must remain compatible. For substantive changes, map requirements to evidence in a short
acceptance matrix. Resolve material conflicts before changing the affected behavior. Preserve
unrelated work.

Keep one owner for each decision. Trace inputs through workflows, PowerShell, package metadata,
the companion and IIS where relevant. Fix shared causes across affected paths. If successive fixes
expose new failures in the same operation, reassess state ownership and ordering before adding
exceptions. Follow local conventions and use braces for control flow, including single statements.

Keep application policy in the consumer. Keep public commands, schemas, examples, documentation
and regression tests aligned. Check existing consumers against changed defaults and contracts.
Explain any required migration and how published versions remain usable. Changing SSRS Web or
other consumer repositories requires separate scope.

## Branches and delivery

- Fetch the current remote integration branch (normally `master`). Start a short-lived branch from
  its tip. Never implement directly on the integration branch. Use
  `codex/i<issue-number>-<short-description>` with the primary issue number, or
  `codex/<short-description>` for unnumbered work. Keep the existing branch and PR for follow-ups.
- For a batch, combine acceptance criteria and work sequentially in one checkout in the requested
  order or dependency order. Use parallel agents or separate implementation worktrees only on
  explicit request. Run focused checks after each change and check interactions along the way.
- Make logical commits. Review the full diff, fix defects and verify the combined result. Push and
  open or update the PR against its integration branch. Leave it open for separate review.
- Merging, creating tags, publishing releases, operating live IIS, managing identities and changing
  databases each require explicit authorization. Keep credentials and sensitive host data out of
  source, logs, artifacts and review evidence.

## Deployment safeguards

### Release identity and execution

- GitHub repository permissions, protected tags, protected `master` ancestry for Production and
  runner and workflow restrictions authorize releases. Keep qualification on hosted runners.
  Admit authorized operations before scheduling privileged runners. Keep target environments,
  runner selection and concurrency consistent between commissioning and deployment.
- Use an immutable toolkit checkout or verified versioned distribution. Verify the exact artifact
  bytes, producer run and attempt, application, target, source and tag against trusted workflow
  evidence. Archive metadata alone cannot establish authenticity. Publish the qualified bytes
  immutably and deploy the verified published package. Preserve retries from that publication.
- Keep elevated application validators optional, read-only, bounded and safe to run before startup.
  Return actionable diagnostics without secrets. Exercise runtime permissions through IIS startup,
  exact readiness and application acceptance.

### Host ownership and commissioning

- Support Windows Server 2022 x64, stable PowerShell 7.6.6 or later within 7.x, .NET 10 in-process
  IIS hosting and a dedicated site, root application and one-worker pool. Use native ProgramData
  with one `clc-<application-id>` root per server. Keep DEV and Production on separate servers.
- Keep Preview and Validate read-only. Fresh initialization provisions default ACLs, creates a
  stopped pool and disables automatic startup for the site and pool. Bind HTTPS only from explicit
  configuration and verify bound sites are stopped. Refuse unowned or partial installations during
  fresh initialization. Explicit adoption verifies the existing dedicated resources and preserves
  IIS settings, bindings, permissions and prior evidence.
- Assume a trusted, administrator-managed host. Verify required access for the deployment token.
  The administrator maintains runtime permissions, ownership, credentials, identity separation and
  protection of elevated inputs. Respect inherited settings and operational tuning.
- Keep preflight focused on safe deployment and clear, material configuration errors. Check readily
  available environment facts. Leave uncertain runtime behavior to application validation, startup
  and exact readiness. Establish operational need before expanding enforcement. Narrow or remove
  unjustified checks within scope. Keep fresh commissioning defaults separate from ongoing requirements.

### Replacement and recovery

Hold the target file lock across deployment and recovery state reads and mutations. Persist intent
before effects. Verify actual worker exit before replacing files. Protect persistent directories,
verify backups and reject unexpected paths and bytes. Require exact local HTTPS readiness for the
expected application, release, source commit and runtime environment before recording success.
Preserve failure evidence and unresolved attempts. Recovery is explicit and covers application files
only. Preserve first-install recovery, prior-release restore, repair-forward and release ordering.

## Regression evidence

Follow [qualification](docs/testing.md) and the checked-in workflows. Verify exact tool versions.
Scale local checks to the change and preserve required hosted gates.

- Reproduce confirmed defects before fixing them where feasible. Test the corrected behavior, a
  passing control and relevant failure paths. Check intermediate state, forbidden side effects,
  retries and retained evidence. Verify what remains on disk and in IIS after interrupted operations.
- For workflow changes, exercise the actual entry points and representative callers. Check allowed
  and rejected routes, permissions and outputs. For package changes, test the packed companion,
  conventional and prequalified builds, selected dependency locks and distribution reproducibility
  as applicable. Distinguish the files tested from any later rebuild.
- Use synthetic fixtures and isolated temporary storage. Keep native IIS mutation tests on the
  designated disposable hosted runner. Distinguish mocked behavior, real Windows filesystem tests,
  disposable IIS and live acceptance. Record real-host and consumer acceptance as NOT RUN until
  actually exercised. Never use a production target to fill a test gap.

## Independent review and PR closure audits

A request for a closure audit, follow-up closure audit or merge-readiness review of PR N invokes
this procedure. A PR number is sufficient. Keep reviews read-only unless explicitly authorized
otherwise. Preserve the checkout, isolate probes and keep feedback private unless asked to post it.

1. Fetch the published head and current target. Record their SHAs, merge base and revision actually
   tested, including any tested merge. Read the PR, issues, decisions, discussion and earlier findings.
2. Review every changed file and reassess every acceptance criterion on each pass. Trace callers,
   operational effects and failure paths. Check test fidelity and lost assertions. On follow-ups,
   verify earlier findings, interactions between fixes and previously passing behavior.
3. Separate functional conclusions from execution results. Reuse applicable evidence when its
   inputs and assumptions still hold. Run missing or invalidated checks and investigate credible
   concerns. Distinguish fresh results, inspected prior evidence, skips and unverified claims.
4. For each substantive finding, give severity, location, expected and actual behavior, evidence,
   baseline comparison, impact, cause and smallest credible correction. Reproduce where practical.
   Separate unrelated baseline defects and optional improvements. Flag material operational risks
   for an explicit maintainer decision.
5. Recheck the remote head and target before the verdict. Reconcile changes. Report candidate
   identities, acceptance results, evidence, limitations and remaining work in one verdict.

| Assessment | Ratings |
| --- | --- |
| Functional approval | GRANTED / WITHHELD |
| Hosted workflows, packaging, Windows and disposable IIS (report separately) | PASS / FAIL / NOT REQUIRED / UNVERIFIED |
| Live host and consumer acceptance (report separately) | PASS / FAIL / NOT RUN |
| Merge readiness | READY / NOT READY |

Withhold readiness for unmet requirements, material introduced or worsened regressions or missing
required qualification. Identify post-release acceptance separately. Do not block on unrelated
cleanup or count skipped checks as passes. Consolidate needed fixes into one follow-up Codex task
in a single fenced text block. Require a commit and push to the existing PR branch and leave it open.
