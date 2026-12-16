# Shared GitHub Actions Runner Deployment — Operations Handbook

This is the single source of truth for coding agents working in this repository.
`CLAUDE.md` is a three-line pointer that imports this file, so Claude Code
discovery keeps working — put content here, never there.

This deployment is shared across multiple projects. Jobs route to OS- and architecture-specific fleets via GitHub labels (`linux` + `arm64` / `x64`, or `windows` + `x64`).

## Deployment Info

- **Deployment dir**: `deployments/shared-runners/`
- **AWS Region**: us-east-1
- **Terraform state**: S3 backend, key = `github-runner/terraform.tfstate`
- **Backend init**: `terraform init -backend-config="bucket=<state-bucket>"` — pass **only** `bucket`, **never** `dynamodb_table` (see "State Locking" below)
- **Terraform module**: `modules/multi-runner` (manages both arm64 and amd64 fleets behind a single GitHub App webhook)

### State Locking

**This deployment uses a pure S3 backend with no DynamoDB locking.** `scripts/01-create-tf-backend.sh` historically declared a lock-table creation step, but the DynamoDB table never actually existed — the state file lives only in S3.

Consequences:
- ✅ Single-operator deployment works fine — only one writer
- ⚠️ Concurrent `terraform apply` from multiple operators or machines has no lock protection and may overwrite state
- ⚠️ `terraform init -backend-config="dynamodb_table=..."` fails with `ResourceNotFoundException` because the table doesn't exist

If concurrency protection is needed later:
- **Preferred**: upgrade to Terraform 1.10+ and switch to S3 native locking (`use_lockfile = true`) — zero extra resources
- **Alternative**: run `01-create-tf-backend.sh` (the DynamoDB creation logic is already there) to create the lock table, then pass `dynamodb_table=...` on init

The deployment / migration scripts (`03-deploy.sh`, `04-migrate-to-multi-runner.sh`) intentionally pass only `bucket` on init. Don't set `TF_STATE_LOCK_TABLE` in `.deploy.env`.

## Fleet Layout

| Fleet | Architecture | Instance types | Max | AMI filter | Purpose |
|-------|--------------|----------------|----:|-----------|---------|
| `linux-arm64` | arm64 | `c8g.2xlarge` (Graviton4) | 10 | `github-runner-ubuntu-resolute-arm64-*` | General CI |
| `linux-amd64` | x64 | `c7a.4xlarge` / `c7i.4xlarge` / `m7a.4xlarge` | 5 | `github-runner-ubuntu-resolute-amd64-*` | GPU container image builds (no GPU on the runner host itself) |
| `windows-x64` | x64 | `c7i.2xlarge` / `c7a.2xlarge` / `m7i.2xlarge` / `c6i.2xlarge` | 2 | Amazon `Windows_Server-2022-English-Full-ECS_Optimized-*` (module default) | Windows-native builds and tests (MSVC); see "Windows fleet" |
| `windows-x64-release` | x64 | same as `windows-x64` | 1 | same as `windows-x64` | Release builds, **ephemeral** (one fresh instance per job); see "Windows fleet" |

Shared config across the two Linux fleets: persistent runners, 15-min idle timeout, Spot with `price-capacity-optimized` allocation, 60 GB encrypted gp3 root, SSM enabled, no userdata, runner binary pre-installed in the AMI. The Windows fleet shares the persistent/Spot/SSM settings but differs on image, userdata, timeouts and disk; see "Windows fleet".

## Workflow Configuration

Pick the architecture each job needs and write the matching `runs-on`:

```yaml
# arm64 (general CI)
runs-on: [self-hosted, linux, arm64]

# amd64 (e.g. building GPU container images)
runs-on: [self-hosted, linux, x64]

# Windows x64 (MSVC builds, Windows-only tests)
runs-on: [self-hosted, windows, x64]

# Windows x64 release builds: a fresh ephemeral instance per job
runs-on: [self-hosted, windows-x64-release]
```

Always name the OS. An unqualified `[self-hosted, x64]` matches both
`linux-amd64` and `windows-x64`; the dispatcher's `first` queue selection sends it
to `linux-amd64` (fleets sort by key), but GitHub may still hand it to an idle
Windows runner already registered to the same repository.

Each fleet has `exactMatch=true` on its label matcher, so a job's labels must match the fleet's labels exactly — jobs cannot leak across architectures.

## Repository Allow List

The dispatcher only accepts jobs from repositories in `repository_allow_list`
(`deployments/shared-runners/variables.tf`, passed to the module as
`repository_white_list`, read by the dispatcher lambda as
`REPOSITORY_ALLOW_LIST`). An event from any other repository is answered with a
403 and never reaches a scale-up queue. Two entry forms:

- `owner/*` — every repository of that owner, owner compared without case. This
  form is **fork-local** (`isRepositoryAllowed()` in
  `lambdas/functions/webhook/src/runners/dispatch.ts`); upstream only matches
  full names. Keep it, and its tests in `dispatch.test.ts`, when rebasing.
- `owner/repo` — that one repository, matched exactly, as upstream does.

Why it exists: the GitHub App's installations decide which repositories send
`workflow_job` events, and the deployment used to accept all of them (empty
list). That is only safe while the App is private and installed on one account.
The list makes the pool's own decision explicit, so a new installation on
another account — for example once the App is made installable by other
accounts — gets no runners until its owner is listed here.

To add an owner, change the variable's default (not a `-var`: `03-deploy.sh` does
not pass it) and apply. The plan changes only the dispatcher lambda's
environment. The validation rejects an empty list, which would accept everyone.

Check rejections in the dispatcher log:

```sql
fields @timestamp, @message
| filter @message like /unauthorized repository/
| sort @timestamp desc
```

(log group `/aws/lambda/<prefix>-dispatch-to-runner`).

## Passing Terraform Variables

Variables aren't stored in `tfvars` files; they're passed at runtime. Existing values can be pulled from state:

```bash
# Extract the GitHub App key (for plan/apply)
KEY_B64=$(terraform state pull | python3 -c "
import json,sys
state = json.load(sys.stdin)
for r in state.get('resources', []):
    if r.get('type') == 'aws_ssm_parameter':
        for inst in r.get('instances', []):
            if 'github_app_key_base64' in inst.get('attributes',{}).get('name',''):
                print(inst['attributes']['value'], end='')
")

terraform plan \
  -var="github_app_id=<APP_ID>" \
  -var="github_app_key_base64=$KEY_B64" \
  -var="vpc_id=<VPC_ID>" \
  -var='subnet_ids=["<SUBNET_1>","<SUBNET_2>","<SUBNET_3>"]' \
  -out=tfplan

terraform apply tfplan
```

## Migrating From a Legacy Single-Fleet Deployment

History: this deployment originally used the top-level `../../` module wrapper, which only supported a single arm64 fleet. It was later switched to `modules/multi-runner` to host both arm64 and amd64 fleets.

The module switch forces Terraform to destroy and recreate every resource, because resource paths and naming change shape. Two approaches:

**Option A: destroy + recreate (recommended, low risk)**
- Webhook URL changes (the GitHub App webhook URL is auto-synced by `modules/webhook-github-app`'s local-exec)
- SQS / Lambda / IAM are all recreated with `-linux-arm64` / `-linux-amd64` suffixes
- Run inside a maintenance window
- ~5–10 min of queued jobs while the new stack comes up

**Option B: `terraform state mv` (high risk, not recommended)**
- multi-runner resources live under `module.runners.module.runners["linux-arm64"].*`; legacy ones live under `module.runners.*`
- Even if `state mv` succeeds, the SQS naming change still triggers destroy + create
- Not worth the risk of corrupting state

Option A walkthrough is in `scripts/04-migrate-to-multi-runner.sh`. The script restores the legacy `main.tf` for the destroy phase, switches to the current `main.tf` for apply, and verifies via JWT-signed `GET /app/hook/config` that the GitHub App webhook URL synced correctly.

## Changes to `feat/multi-runners` go through a pull request

**Direct pushes to `feat/multi-runners` get almost no CI.** Every quality gate
this fork inherits from upstream fires on `pull_request`, and the few that also
fire on `push` are pinned to `main`:

| Workflow | `push` trigger | `pull_request` trigger |
|---|---|---|
| `terraform.yml` (fmt, validate, tflint) | `main` only | yes, paths `**/*.tf`, `**/*.hcl` |
| `lambda.yml` (build, lint, test) | none | yes, paths `lambdas/**` |
| `ami-release-checks.yml` | none | yes, paths `deployments/shared-runners/**`, `images/**`, `lambdas/**`, … |
| `zizmor.yml`, `packer-build.yml` | `main` only | yes |
| `codeql.yml` | `main`, `develop`, `v1` | yes |
| `ovs.yml` (OSV scanner), `semantic-check.yml` | none | yes, unfiltered |
| `update-docs.yml` | any branch | n/a |

`feat/multi-runners` is this fork's **default** branch but is not named `main`,
so a direct push triggers only CodeQL and the docs regeneration. Everything
else — Terraform validation, the Lambda test suite, the AMI release checks — is
skipped silently.

A ruleset (`feat/multi-runners requires a pull request`, repo ruleset id in the
GitHub UI) enforces this. Notes on how it is configured and why:

- **Rule: `pull_request`, 0 required approvals.** A single operator cannot
  approve their own PR, so requiring an approval would deadlock every change.
- **Bypass: repository admin, always.** This keeps break-glass pushes possible
  and, more importantly, keeps the force-push that an upstream rebase needs
  working. The ruleset is a speed bump, not a wall — the process is the control.
- **No `non_fast_forward` rule** on purpose, for that same rebase force-push.
- **No required status checks** on purpose. Most workflows are path-filtered, so
  marking them required would block a docs-only PR forever on a check that never
  runs. Read the checks on the PR instead; only `ovs.yml` and
  `semantic-check.yml` run unconditionally.
- **The docs bot has no bypass and cannot be given one.** `update-docs.yml`'s
  `Generate TF docs (forks)` step pushes straight to the branch with
  `GITHUB_TOKEN`, and GitHub rejects an `Integration` bypass actor on a
  user-owned repository. This is fine in the normal flow: the bot regenerates
  docs on the *feature* branch (unprotected), so by merge time there is no diff
  left and its post-merge run pushes nothing. If docs drift does survive a
  merge, the `Update docs` run fails loudly with a rejected push — harmless, but
  fix the docs on a follow-up PR rather than pushing directly.

Rebasing onto a new upstream release still force-pushes `feat/multi-runners`
directly; that is expected and the admin bypass covers it.

## Webhook 网关授权

The webhook route (`POST /webhook` on the HTTP API) carries a Lambda authorizer
so the route is not left with `AuthorizationType=NONE`. **It always allows.**

**A Lambda authorizer cannot verify the GitHub HMAC.** No API Gateway authorizer
payload format carries the request body — neither `1.0` nor `2.0`, for REST or
HTTP APIs — and GitHub computes the signature over that body. Signature
verification therefore lives, and must stay, in the webhook lambda:
`verifySignature()` in `lambdas/functions/webhook/src/webhook/index.ts`, which
rejects an invalid signature with a 401. **Do not remove that check on the
assumption the gateway performs it.** Anyone who wants a real cryptographic gate
at the edge has to put a high-entropy token in the webhook URL itself (GitHub
allows no custom headers) and validate it in the authorizer.

Pieces:
- `lambdas/functions/webhook/src/lambda.ts` → `githubWebhookAuthorizer`, and
  `src/authorizer/` for the origin-signal extraction. It returns
  `{ isAuthorized: true }` unconditionally, calls no AWS API, reads no
  parameter, and swallows its own logging errors, so it has no failure mode. It
  logs the signals it can see (signature header shape, event type, hook
  installation target, user agent, source IP) purely for observability.
- `deployments/shared-runners/webhook-authorizer.tf` → the lambda (same
  `webhook.zip` artifact, different handler export), its log group, a
  logs-only IAM role, the `aws_apigatewayv2_authorizer`, and the attachment.
- `deployments/shared-runners/scripts/webhook-authorizer.sh` →
  `attach` / `verify` / `detach`, with `webhook-authorizer.test.sh` alongside.

Two configuration details that are load-bearing:
- **`identity_sources = []`.** With an identity source configured, API Gateway
  answers 401 *without invoking the lambda* whenever that header is absent. An
  empty list keeps every request on the lambda, which always allows.
- **`authorizer_result_ttl_in_seconds = 0`.** Caching needs an identity source
  to key on, so it stays off.

### Why attachment happens outside Terraform

`modules/webhook/main.tf` deliberately sets
`ignore_changes = [authorizer_id, authorization_type, authorization_scopes]` on
the route (upstream PR #4000, "Enable authorizer assignment to webhook"). The
reason is a dependency cycle: the authorizer needs the API id, which the module
creates, while the route needs the authorizer id. Upstream left external
assignment as the escape hatch, and this deployment uses it — a `terraform_data`
resource calls `webhook-authorizer.sh attach`, which is `apigatewayv2
update-route`. That keeps `modules/` free of fork-local changes, so rebasing onto
upstream stays trivial.

Consequences to know:
- `update-route` is an **in-place** update. The route is never recreated, so no
  404 window opens and no `workflow_job.queued` event is lost. (GitHub does not
  redeliver, so a lost queued event leaves a job hanging with no runner.)
- The attach step verifies itself: it re-reads the route, then POSTs an unsigned
  request to the live endpoint. A `403` means API Gateway is denying, so the
  script restores `AuthorizationType=NONE` and fails the apply.
- The attachment is not visible in `terraform plan`. If someone detaches the
  authorizer by hand, the next apply re-attaches it; until then the route falls
  back to its pre-change behaviour, which is availability-safe.

Verification, rollback and the Logs Insights query are in
`deployments/shared-runners/RUNBOOK.md` "Step 5a".

## Architecture Notes

### How `runners_maximum_count` works

`runners_maximum_count` is enforced in the scale-up Lambda (`lambdas/functions/control-plane/src/scale-runners/scale-up.ts`):
- On every scale-up invocation, the Lambda queries the current EC2 runner count
- New runners created = `Math.min(requested, maximumRunners - currentCount)`
- `scale_up_reserved_concurrent_executions` defaults to 1, so only one Lambda instance executes at a time, avoiding race conditions

### Persistent runner scale-down

- The scale-down Lambda runs every minute
- Runners idle for more than `minimum_running_time_in_minutes` (15 min) are terminated
- During traffic bursts, runners pile up to the cap and only get reclaimed once the burst dies down

### Spot allocation strategy

- Use `price-capacity-optimized` instead of `lowest-price`: AWS-recommended; balances price against interruption rate
- arm64 fleet uses a single instance type (`c8g.2xlarge` — Graviton4 is available in all five us-east-1 AZs)
- amd64 fleet uses a multi-pool list (`c7a.4xlarge` / `c7i.4xlarge` / `m7a.4xlarge`); the allocator picks whichever pool has best capacity at the time of launch
- For higher availability, set `enable_on_demand_failover_for_errors` to fall back to on-demand when spot fails

### Per-project usage tracking

Don't tag the EC2 instances with `Project=...` — a single runner serves jobs from many repos in its lifetime, so instance-level project tags can't accurately attribute usage.

**Use CloudWatch Logs Insights against the webhook Lambda log instead, not CloudWatch Metrics.** The upstream Lambdas don't emit `repository` as a metric dimension (only as EMF metadata, which can't be aggregated in Metrics Explorer). The webhook Lambda does log full repo / job / action / conclusion on every `workflow_job` event, which is enough for usage and cost attribution.

Log group: `/aws/lambda/<prefix>-webhook` (e.g. `gh-runner-webhook`)

Each line includes a nested `github` object with these queryable fields:
- `github.repository` — `owner/repo`
- `github.action` — `queued` / `in_progress` / `completed`
- `github.name` — workflow job name
- `github.conclusion` — `success` / `failure` / `skipped` / `cancelled` (only set when `action = completed`)
- `github.started_at` / `github.completed_at` — ISO timestamps
- `github.workflowJobId` — unique per job; useful for joining queued + completed events

Example: count events by repo and action

```sql
fields @timestamp, github.repository as repo, github.action as action
| filter ispresent(github.repository)
| stats count() as events by repo, action
| sort events desc
```

Example: wall-clock job time per repo, derived from `@timestamp` differences between the queued and completed events for the same `workflowJobId` (Logs Insights can't math on ISO strings directly):

```sql
fields @timestamp, github.repository as repo, github.workflowJobId as job_id
| filter ispresent(job_id) and ispresent(repo)
| stats min(@timestamp) as first_at,
        max(@timestamp) as last_at,
        (max(@timestamp) - min(@timestamp)) / 1000 as wall_sec,
        count() as events
        by repo, job_id
| filter events >= 2
| stats count() as jobs,
        sum(wall_sec) as total_wall_sec,
        avg(wall_sec) as avg_wall_sec
        by repo
| sort total_wall_sec desc
```

`wall_sec` is GitHub's wall-clock view — it includes runner queue time. For pure compute time, key the same query off `action` events instead.

If you eventually want a true Metrics Explorer dashboard with a `Repository` dimension, you'll need to fork the Lambda code and add a `createSingleMetric('ScaleUp', ..., { Repository: '...' })` call in `scale-up.ts`. That's out of scope for this deployment.

## AMI Build

Two Packer directories, structurally aligned (Ubuntu 26.04 LTS "Resolute Raccoon"):

- `images/ubuntu-resolute-arm64/` — arm64, builder instance `t4g.large`
- `images/ubuntu-resolute/` — amd64, builder instance `t3.large`

Each directory has a `shared.pkrvars.hcl` for build-time inputs (force-added past `images/.gitignore` which excludes `*.pkrvars.hcl`; nothing sensitive lives there).

Build script accepts an architecture switch:

```bash
cd deployments/shared-runners
ARCH=arm64 ./scripts/02-build-ami.sh
ARCH=amd64 ./scripts/02-build-ami.sh
```

This script is break-glass/manual and does not create a managed release.
Normal builds are dispatched by `.github/workflows/ami-release.yml`: every
Monday at `02:37 UTC`, or manually for `all`, `amd64`, or `arm64`. Each
architecture uses a private Session Manager builder and validates the final
AMI on a separate SSM-managed On-Demand instance.

AMI security/freshness baseline (both architectures must satisfy):
- **IMDSv2-only**: Packer source has `imds_support = "v2.0"` so the resulting AMI registers IMDSv2-only. The Packer builder instance also has `metadata_options { http_tokens = "required" }` because AWS accounts with `httpTokensEnforced` reject any IMDSv1 launch
- **Latest patches**: `apt-get -y upgrade` (with `force-confdef` + `force-confold`) at build time
- **Base AMI**: Canonical `ubuntu-pro-server/images/hvm-ssd-gp3/ubuntu-resolute-26.04-{arm64,amd64}-pro-server-*`
- **Empty apt index**: the build ends with `apt-get clean && rm -rf /var/lib/apt/lists/*` so the AMI never ships a stale package index. The index frozen at bake time ages with the image and points at package versions Ubuntu's archive rotates out each point-release; a consumer that runs `apt-get install <pkg>.deb` without a preceding `apt-get update` would otherwise 404 on a rotated dependency. Clearing the lists forces the runner's first apt op to fetch a fresh index. (Consumers should still `apt-get update` before installing.)
- **cloud-init degraded tolerance**: the first provisioner runs `cloud-init status --wait || [ $? -eq 2 ]` — exit 2 means cloud-init finished in a degraded (recoverable) state, common on a fresh 26.04 first boot; only exit 1 (crash) fails the build.
- Runner binary pre-installed (`enable_runner_binaries_syncer = false`)
- No userdata at boot (`enable_userdata = false`)
- **SSM Agent from the base image**: the agent is the `amazon-ssm-agent` snap that
  ships in Canonical's image; the build adds no check of its own. A broken agent
  still cannot reach a release: Packer reaches the builder through Session Manager
  (`ssh_interface = "session_manager"`), and `validate-release-ami.sh` runs its
  checks on the validator with `ssm send-command`, so either step fails first.

Toolchain shared by both architectures: Node.js 24, Bun, Playwright Chromium, Docker CE, AWS CLI v2, GitHub CLI (`gh`), CloudWatch Agent. The amd64 AMI also includes the latest Google Chrome Stable release available when the image is built.

### Patch Manager on Ubuntu 26.04

These hosts are patched by the weekly AMI rebuild (`apt-get upgrade` at bake
time) and by scale-down recycling instances; Patch Manager is not used. Do not
add a Patch Manager scan to boot or make one an AMI release gate without first
running a passing probe against the current active AMI:

- **2026-08-27 probe**: `AWS-RunPatchBaseline` `Scan` against the active amd64
  AMI (Ubuntu 26.04, Python 3.14.4, SSM Agent 3.3.4793.0). The agent registered
  and the scan refreshed apt metadata and upgraded `python3-apt`, then
  `GetDeployablePatchSnapshotForInstance` returned `UnsupportedOperatingSystem`,
  `PatchLinux` exited 146, and no patch compliance data was written.
- **AWS documentation as of 2026-12-16**: the Patch Manager prerequisites list
  Ubuntu Server 26.04 LTS as supported, but still require Python 3.0–3.12 on
  Ubuntu, and 26.04 ships 3.14. Whether a scan now succeeds is unverified.

A probe's `Scan` is not read-only: it runs `apt-get update` and may upgrade
`python3-apt`. Run it on an instance that is not serving a job, because it can
hold the dpkg lock a job's `apt-get` needs.

### Rolling out a new AMI

Terraform owns the six active/previous/recovery parameter resources and ignores
their values. Recovery is an internal durable compensation-protection channel,
not an operator-selectable release. The release workflows own value changes:

- `ami-promote.yml` validates an exact passed build attempt, writes
  `(active, previous, recovery) = (candidate, old-active, old-previous)`, and
  verifies the resolved Launch Template.
- `ami-rollback.yml` stores old active in recovery, then restores
  `active = previous` for one architecture.
- Both use per-architecture non-cancelling concurrency and compensate failed
  writes through read-back.
- Auto-promotion defaults off independently for amd64 and arm64.

The housekeeper deletes unreferenced managed AMIs strictly older than seven days
every Monday at `08:37 UTC`. Active, previous, recovery and resolved Launch
Template images stay protected. The dry-run gate was reviewed and cleared on
2026-08-27, and `ami_housekeeper_dry_run` now **defaults to `false`** in
`deployments/shared-runners/variables.tf`.

**The default has to carry that decision, not a `-var` on the command line.**
`scripts/03-deploy.sh` does not pass `ami_housekeeper_dry_run`, so a `true`
default would silently return the housekeeper to dry-run on the next routine
deploy. To pause cleanup, edit the default.

**Break-glass AMIs are outside the housekeeper's reach.** It filters on
`tag:ghr:managed = runner-ami-release`, and its IAM policy conditions
`ec2:DeregisterImage` / `ec2:DeleteSnapshot` on that same tag. Images built by
`scripts/02-build-ami.sh` (name form `…-YYYYMMDDHHMM` instead of
`…-<run-id>.<attempt>`) carry no such tag, so they accumulate until an operator
removes them by hand. Five of them were purged on 2026-08-27. If you use the
break-glass path, clean up after it.

`ec2:DeregisterImage` is eventually consistent: `describe-images` can still
resolve a just-deregistered AMI. Poll until it stops resolving before deleting
its snapshot, otherwise a registered AMI can end up with no backing snapshot.

See `deployments/shared-runners/RUNBOOK.md` for GitHub variable setup,
promotion, rollback, monitoring and cleanup gates.

After apply, **already-running spot instances keep the old AMI** (root volume was baked at launch). They get replaced when scale-down recycles them after `minimum_running_time_in_minutes` (15 min) of idle. To roll faster, terminate idle ones manually — but **don't terminate `busy=true` runners** unless you mean to kill the in-flight job. Use the GitHub App JWT to check `busy` per runner before terminating; the dispatcher pattern is in this file's history (search for `app/installations` + `actions/runners`).

GitHub keeps an entry per runner indefinitely after the EC2 instance dies; you'll see `status=offline` ghosts in the runners list. SSM housekeeper Lambda or a periodic GitHub-side cleanup is needed to prune them — out of scope here.

### Workspace hygiene hook

Both AMIs ship a job-started hook at `/opt/actions-runner/hooks/job-started.sh` (source: `images/hooks/job-started.sh`). It's wired in via `ACTIONS_RUNNER_HOOK_JOB_STARTED` in `/opt/actions-runner/.env`, so the runner agent runs it before every job.

What it does: wipes the contents of per-repo workdirs under `/opt/actions-runner/_work` (skips **every `_`-prefixed entry** — `_actions`, `_temp`, `_tool`, `_PipelineMapping`, `_update`, `_diag`, …; those are all runner-internal and never a repo workdir). This forces `actions/checkout@v4` to take its full-clone path on every job.

Why: when a workflow with `concurrency.cancel-in-progress: true` SIGTERMs an in-flight `actions/checkout` step, the leftover `_work/<repo>/<repo>/` can be in a state where `.git/index` is "consistent" with an empty working tree. The next job on the same persistent runner sees a workdir that `git clean -ffdx && git reset --hard HEAD && git checkout --force -B <branch>` all treat as already-clean — checkout returns success but the workdir stays empty. The first step that actually reads files (typically `npm ci`) fails with `ENOENT`. Short jobs that don't read the workdir succeed silently against an empty checkout, which is more dangerous than the loud failure.

**Two footguns the hook is hardened against** (both bit downstream on 2026-06-15 — see the spec):
1. **`_update` is runner-internal.** The runner self-update stages a new release (including `externals/node20/…`) under `_work/_update/`. The original fixed skip-list missed it, so the hook ran `find -delete` over residue the `ubuntu` user can't always unlink → `find` errored → under `set -e` the hook aborted → the runner **failed healthy jobs before any step ran**. The skip-list now matches `_*`, so the hook never touches it.
2. **Cleanup is best-effort, never fatal.** The per-workdir `find -delete` is wrapped so a delete failure (e.g. a root-owned file left by a Docker step) logs a warning to stderr and continues instead of failing the job. `find` still strips the corrupted `.git/index`, so checkout re-clones. Housekeeping must never fail a customer job.

There's a self-contained test for both at `images/hooks/job-started.test.sh` — run `bash images/hooks/job-started.test.sh` after any change to the hook.

**No opt-out by design.** A future operator who finds the hook "slowing things down" because every job re-clones should not strip it without re-reading `docs/superpowers/specs/2026-05-25-job-started-hook-design.md`. The most likely "I want to opt out for caching" case is exactly the case where the bug bites (long-lived persistent runner serving multiple jobs).

## Windows fleet

`windows-x64` runs on Amazon's own Windows Server 2022 image instead of a baked
AMI ("option A"). It was added for a downstream Rust project whose Windows
build and tests need the MSVC toolchain and a real Windows host; cross-compiling
from Linux covers the build but not the tests.

How an instance comes up (`modules/runners/templates/user-data.ps1`, with
`enable_userdata = true`):
1. Chocolatey, then `git` and `awscli` from Chocolatey, and the CloudWatch agent.
2. The runner zip from the fleet's binaries-syncer bucket
   (`enable_runner_binaries_syncer = true`; the Linux fleets have no syncer).
3. `local.windows_userdata_post_install` in `main.tf`: PowerShell 7 (`pwsh`,
   the default `run:` shell on Windows, which Windows Server lacks) from
   Chocolatey, then Visual Studio 2022 Build Tools with the `VCTools` workload
   (MSVC, Windows SDK) from Microsoft's bootstrapper after an Authenticode
   check. A failed install only warns, so the runner still registers and the job
   fails with a readable error instead.
4. `start-runner.ps1` registers the runner and starts it as a scheduled task.

Things that follow from that:
- **Cold start is about 8 minutes** from launch to a registered runner
  (measured 2026-12-15 on `c7a.2xlarge`). `runner_boot_time_in_minutes = 25`
  keeps scale-down from tagging a still-installing instance as an orphan; raise
  it if a slow download ever pushes boots past it.
  `minimum_running_time_in_minutes = 60` (counted from launch) leaves time to
  reuse the instance after its first job.
- **Job retry waits 900 s, not the Linux fleets' 180 s.** Job retry re-checks a
  queued job after the delay and launches another runner if it is still queued.
  At 180 s every Windows cold start launched a second, unused instance. 900 s is
  the module's maximum and longer than a cold start. If cold starts dominate, the next step
  is a baked Windows AMI ("option B"), which needs a Packer build reachable over
  Session Manager plus a third key in `ami-release.tf` and its workflows.
- **The image is not under the AMI release workflow.** No active/previous/
  recovery parameters, no promotion or rollback, and the housekeeper never sees
  it. The module resolves the newest Amazon image on each `terraform apply` and
  writes it to its own `ami_id` parameter, so Windows patches arrive with routine
  deploys.
- **Language toolchains belong to the workflows.** The host has git, the AWS
  CLI, PowerShell 7 and MSVC, nothing else: install rustup, Node and so on in
  the job, idempotently so a persistent runner keeps them.
- **No workspace hygiene hook** (`images/hooks/job-started.sh` is bash and lives
  in the Linux AMIs). `actions/checkout` handles a clean workdir on its own.
- **No container jobs.** GitHub supports `container:`, `services:` and Docker
  container actions only on Linux runners.
- **Windows Defender stays on**, which slows large builds. Excluding the work
  directory is a security trade-off to make deliberately, not a default.

### Release builds: `windows-x64-release`

The persistent `windows-x64` hosts run pull-request code with an elevated
account and live for an hour, so anything a job leaves behind (a dependency's
`build.rs`, a replaced tool) can reach the next job on the same instance. A
binary that gets published must not be built there. `windows-x64-release` is
the same image and post-install, with three differences:
- `enable_ephemeral_runners = true`: JIT-registered, one job, then the instance
  terminates itself. Nothing carries over between release builds.
- `runner_disable_default_labels = true` with labels
  `[self-hosted, windows-x64-release]` only. A release runner cannot take a
  `[self-hosted, windows, x64]` job, and a persistent runner cannot take a
  release job, in GitHub's runner assignment as well as in the dispatcher.
- The runner does not run as the `runner` account. Upstream starts it inline
  in the user-data PowerShell process, so it runs as the account EC2Launch v2
  runs user data as: the built-in local `Administrator` (`whoami` in a job
  printed `<host>\administrator`, 2026-12-15). See the exception below. It
  also inherits that process's environment, which is why the post-install
  step reloads `PATH` after installing PowerShell 7: without it, `shell: pwsh`
  steps fail with `pwsh: command not found`. Use it for builds, not for tests
  that depend on the account they run as: the downstream project keeps its
  release-time Windows tests on `windows-x64`, which produce no artifacts.

A workflow should select it through its own variable and fall back to
GitHub-hosted `windows-latest`, never to the persistent fleet, so that an unset
variable cannot quietly move a release build back onto a shared host.

### Approved exception: the runner runs elevated

`start-runner.ps1` (upstream) adds the runner account (`runner_run_as =
"runner"`) to `Administrators`, disables UAC and registers the runner task with
`RunLevel Highest`. This conflicts with the security baseline rule that
services must not run as Administrator. The repository owner approved an
exception on 2026-12-15, with no expiry date:
- **Why:** the downstream project's Windows tests register Task Scheduler tasks
  with an S4U logon, which Windows only allows from an elevated token; the
  non-elevated path needs an interactive desktop session that a server runner
  does not have. GitHub-hosted Windows runners run elevated for the same reason.
- **Scope:** both Windows fleets. On `windows-x64-release` the runner is
  ephemeral and upstream runs it inline in user data, as the built-in local
  `Administrator`; the instance is discarded after one job.
- **Compensating controls:** private repositories only (the shared-pool rule),
  repository-level runner registration so an instance serves one repository,
  the dispatcher's owner allow list, IMDSv2 required with hop limit 1, no
  secrets in user data (the registration token comes from SSM and is deleted
  after use), and Spot instances recycled by scale-down.
- The Linux fleets are not in this exception's scope, though their `ubuntu`
  account also has passwordless sudo and is in the `docker` group.

Do not "fix" this by patching `modules/runners/templates/start-runner.ps1`: keep
`modules/` free of fork-local changes. A non-elevated runner would need a
deployment-local `userdata_content` and would break those tests.

## Other Notes

- `runner_run_as = "ubuntu"`: Ubuntu AMIs use the `ubuntu` user, not `ec2-user`
- `delay_webhook_event = 30`: gives an idle runner 30 seconds to pick up a queued job before the scale-up Lambda decides to add capacity
- Runner EC2 tags: `ManagedBy = "github-actions-runner"`, `SharedInfra = "true"` — **no Project tag** (see "Per-project usage tracking" above)
- Clean up `tfplan` after deploys
- `.gitignore` already excludes `CLAUDE.local.md`, `*.local.*` (which also covers
  `AGENTS.local.md`), `tfplan`, `.terraform/`
