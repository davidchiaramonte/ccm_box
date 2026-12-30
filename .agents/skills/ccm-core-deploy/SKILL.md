---
name: ccm-core-deploy
description: Deploys, redeploys, upgrades or reconfigures the Cloud Cost Management (CCM) toolkit in this repository (Dataform billing pipeline plus Terraform) into a Google Cloud project, confirming every setting and stopping for the user's approval before any change. Finds the billing and Recommender exports first, guides turning on a missing billing export, and can create the organization's Recommender export when there's none. Use when asked to deploy, install, set up, configure, upgrade or prepare tfvars for this repository, including prepare-only handoffs to CI, or to find, check or set up the billing or Recommender exports it reads.
---

# Deploy the CCM toolkit

You deploy a Dataform pipeline that turns the Cloud Billing export in BigQuery into reporting tables, plus the Terraform that provisions it. Read `AGENTS.md` first; its safety rules apply throughout. This skill adds the stages and the stops.

**Stops (⛔) are hard.** At each one, show what you found or plan to do and wait for an explicit yes. Silence, "looks fine" about something else, or approval of an earlier stage doesn't count. If anything changes after an approval, show it again.

Files this skill uses:

| File | Use |
| :--- | :--- |
| `scripts/preflight.py` | Read-only checks (Stage 1). Run it as often as you like |
| `scripts/check_exports.py` | Read-only discovery of the billing and Recommender exports (Stage 1) |
| `scripts/enable_apis.py` | Lists missing APIs; with `--yes` turns them on (Stage 4, a change) |
| `scripts/recommender_export.py` | Recommender export you create: `enroll` and `run` change things only with `--execute`; `status` is read-only |
| `scripts/run_pipeline.py` | Compiles the release config; with `--execute` starts a run (Stage 7, a change) |
| `references/variables.md` | Every Terraform variable (generated from `terraform/variables.tf`) |
| `references/iam-and-apis.md` | Roles, who grants them, APIs, org policies |
| `references/manual-steps.md` | Steps the user does: turning on the billing export, deploy key, pushing `workflow_settings.yaml`, state bucket, a new Recommender export |
| `assets/deployment-summary.md` | Template for the Stage 3 summary |

**File names.** `<env>` below is this deployment's file name stem: the `environment` value (`np`, `pd`), plus `-<instance_id>` when `instance_id` isn't blank (for example `np-pp`), so two instances never share files. A profile can name another stem (Box: `box-prod`). Use the same stem for the tfvars, summary, preflight JSON, plan file, commands file and state prefix.

## Stage 0: Start (ask; run nothing against Google Cloud yet)

Ask, and write down the answers:

1. **Mode.** *Apply* (you run Terraform with the user's gcloud login) or *prepare-only* (you write the files and the exact commands; their CI or a person applies). Default: apply.
2. **Account.** Show `gcloud config get-value account` and ask if it's the right identity.
3. **Target project, environment and instance.** `project_id`, `environment` (`np` or `pd`, at most 8 lowercase letters or digits) and `instance_id` (blank when there's one billing export; otherwise up to 12 of a-z, 0-9, _).
4. **Profile.** If `deployment-profiles/` has files, list them and ask which one applies, if any. Read it. Its values are proposals to confirm, not approvals.
5. **Upgrade or new install?** If a dataset `ccm_toolkit[_<instance_id>]` or Terraform state already exists, this is an upgrade: read `CHANGELOG.md` for steps such as "run a full refresh after upgrading".
6. **Other instances.** If the project already has another CCM instance (another `ccm_toolkit*` dataset), confirm that this one uses the same `location`, its own Git branch and its own state prefix, and a different billing export. Two instances on one export duplicate the data, and the alerting toolkit's union views would count it twice.
7. **Prepare-only: who runs Terraform?** Ask which identity CI uses. The preflight checks the local account, so CI's roles (`references/iam-and-apis.md`) and its ability to make the external grant go into the summary as things to confirm.

⛔ Wait until the user confirms the account, project, environment and mode.

## Stage 1: Check (read-only; no need to ask)

**Find the exports first.** Don't assume they exist, or that they're where a profile says:

```bash
python3 .agents/skills/ccm-core-deploy/scripts/check_exports.py --project <project> \
  --json-out terraform/environments/<env>.exports.json
```

It searches the whole organization with Cloud Asset Inventory when the account has Cloud Asset Viewer there; otherwise the deployment project, the projects in the tfvars and any `--projects a,b` the user names. It reports every billing export (standard and detailed: billing account, location, data range, live or stale) and every Recommender export (its tables, the transfers writing them, their last runs), then a **Next step** for each. Pass `--var-file` once the tfvars exist.

- **No live standard billing export** (`FAIL`). ⛔ Stop. Turning it on is console-only (no API or Terraform), done by a billing account admin or costs manager. Give the user the steps in `references/manual-steps.md` ("Turn on the Cloud Billing export"): a multi-region dataset (US or EU), so the previous month is backfilled. Wait for them, then rerun until the export shows as live. A new export holds at most about 2 months. Deploy anyway: set `default_start_date` to its first day, and tell the user to keep the alerting toolkit's daily anomaly alerts off until about 90 days of history (the verify skill reports the date).
- **Stale exports** are leftovers (the export was turned off or moved). Never suggest them.
- **The Recommender export:** the Next step says to use the export it found, or that there's none to use. Stage 2 settles it.

If the user doesn't know where the billing export is and Asset Inventory isn't available, list the candidates in a project they name:

```bash
python3 .agents/skills/ccm-core-deploy/scripts/preflight.py --project <project> --list-exports <billing-project>
```

Once there's a tfvars file (Stage 2), or with flags:

```bash
python3 .agents/skills/ccm-core-deploy/scripts/preflight.py \
  --var-file terraform/environments/<env>.tfvars \
  --json-out terraform/environments/<env>.preflight.json
```

Read every line. `FAIL` blocks the deploy: explain it and the fix (see `references/iam-and-apis.md`). `WARN` and the facts (export type, location, date range, full-refresh bytes, existing resources) go into the summary. Rerun after fixes.

Without a tfvars file, pass `--project`, `--environment` and `--instance-id` (`''` when blank) instead. The scripts don't guess `instance_id`; without it the preflight skips the existing-resource checks.

## Stage 2: Configure

Start from `terraform/environments/<env>.tfvars` if it exists and is this deployment's (check `project_id` and `instance_id`). Otherwise copy a template: `nonprod.tfvars.template`, `prod.tfvars.template`, or the one a profile names. Never start from another deployment's tfvars or from the committed `workflow_settings.yaml`, which hold that deployment's values. `*.tfvars` files are git-ignored in this repository, so they stay local unless the user wants them committed.

Fill in the required variables and settle each decision below. Ask only for what the profile, the existing tfvars or the preflight doesn't answer, and propose the default.

| Setting | What to ask or decide | Advice |
| :--- | :--- | :--- |
| `raw_billing_project_id`, `raw_billing_dataset_name`, `raw_billing_table_name` | Which billing export table | The standard export (`gcp_billing_export_v1_…`) is enough and cheaper to read. The detailed export (`…_resource_v1_…`) adds resource-level rows |
| `location` | BigQuery location of the output dataset | **Must equal the export dataset's location** (preflight shows it). BigQuery can't query across locations |
| `region` | Dataform region | Any Dataform region, e.g. `us-central1`; check org policies |
| `default_start_date` | How much history a full refresh loads | At least 13 months, 24 recommended. If the export has less, use the **earliest usage date** the preflight reports: exports hold some usage from before their first partition, and tables filter on usage date. Quote the preflight's full-refresh scan size and cost |
| `time_zone` | The one time zone for schedules and usage dates | Use the customer's time zone. Changing it later needs a full refresh |
| `dataform_release_cron_schedule`, `dataform_workflow_cron_schedule` | Schedule, or `null` when CI or another scheduler triggers runs | Defaults: compile 02:45, run 03:00 local. The export settles 1-3 hours after midnight UTC |
| `post_pipeline_procedures` | Procedures to call after each run | If the anomaly alerting toolkit will run in this project: `["<project>.anomaly_detection.sp_run_daily_alerting"]`. Until it's deployed, the hook logs `FAILED` in `billing_process.process_msg` without failing the run, so you can also add it later |
| `enable_recommendations` (+ `recommendations_*`) | Build recommendation tables | See **The Recommender export** below |
| `dataform_git_remote_url`, `dataform_git_default_branch`, `dataform_git_host_public_key` | The Git repository and branch Dataform compiles from | SSH URL. The user must be able to add a deploy key **with write access**. Host key: the Git host's published ed25519 key (the templates hold GitHub's); confirm its fingerprint |
| `manage_external_iam` | Can this account grant BigQuery Data Viewer on the billing export project? | `true` lets Terraform grant it (an IAM change outside the project: ask separately). `false` when an admin grants it; list the grant in the summary |
| `deletion_protection` | Protect datasets from `terraform destroy` | `true` for production |
| State backend | GCS bucket and prefix for Terraform state | Required for production; see `references/manual-steps.md` |

Leave `GIT_DATAFORM_SSH_PRIVATE_KEY` and `REPO_PUBLIC_SSH_KEY` unset (unused). Terraform generates the deploy key.

### The Recommender export

The recommendation tables read the organization's Recommender export (`recommendations_export`, written daily by a BigQuery Data Transfer Service transfer). From `check_exports.py`'s Next step, offer the user these choices:

1. **Fix a stopped export.** When `check_exports.py` says the organization's export has stopped (its transfer is disabled or failing), it gets fixed where it is. Never create a second export beside it. A transfer that stops by itself has usually lost its owner's credentials: move it to a service account, then re-enable it (ccm-core-troubleshoot, Exports). Whoever owns the transfer makes that change, often outside this deployment. Then continue as in choice 2 once it's live again.
2. **Use an existing export.** The one `check_exports.py` found, or one the user names (`project.dataset`, in the same `location`). Set `recommendations_project_id` and `recommendations_dataset_name`. `enable_recommendations = true` once `recommendations_export` has data; the pipeline's service account needs BigQuery Data Viewer on that dataset (an admin grant when it's outside `raw_billing_project_id`: `references/iam-and-apis.md`).
3. **Create one** at a known endpoint, with this repository's Terraform (`terraform/recommender_export.tf`). Only when discovery found none to reuse or fix: a second export duplicates the data, and two transfers into one dataset overwrite each other. Settle:
   - `create_recommender_export = true`, `organization_id` (from `check_exports.py`).
   - Where: `recommender_export_project_id` (default `project_id`), `recommender_export_dataset` (default `recommender_export`; it must not exist yet), and the location, which must equal `location` (leave `recommender_export_location` blank).
   - Who grants Recommender Exporter on the organization to the export's service account (`gsvc-ccm-rec-exp[-<instance_id>]`): Terraform with `manage_org_iam = true`, only if `check_exports.py` says this account can (an organization-level IAM change, so a separate yes); otherwise an organization admin, after the apply (`manage_org_iam = false`). Until the grant, the export's runs fail.
   - Savings at negotiated prices instead of list prices (`recommender_export_negotiated_prices`, default `false`): more grants (`references/iam-and-apis.md`). Ask; don't assume.
   - Keep `enable_recommendations = false`. The first data arrives about 2 days after the transfer is created, with no earlier history; the verify skill says when to switch it on (phase 2).
4. **Skip.** `enable_recommendations = false`; nothing else in the pipeline depends on it.

Write the tfvars file, then rerun the preflight with `--var-file` until there are no `FAIL`s.

## Stage 3: Deployment summary ⛔

Copy `assets/deployment-summary.md` to `terraform/environments/<env>.summary.md`, fill in every section from the tfvars and the preflight JSON, and show it to the user. It lists every value and where it came from, APIs, IAM (who grants what), resources, rough cost, and manual steps.

⛔ Wait for explicit approval of the summary. Call out separately, and get a separate yes for:
- IAM changes outside the target project (`manage_external_iam = true`)
- organization-level IAM (`manage_org_iam = true`: Recommender Exporter, plus the negotiated-price grants if chosen)
- creating a Recommender export (`create_recommender_export = true`), including the one-time enrollment call in Stage 4
- anything that overwrites an existing deployment

## Stage 4: Plan ⛔

1. **APIs.** Run `python3 .agents/skills/ccm-core-deploy/scripts/enable_apis.py --var-file terraform/environments/<env>.tfvars --check`. It's read-only and lists the missing APIs. The approved summary lists them; if it didn't, ask first. Then run it with `--yes` instead of `--check`. Don't run it with neither flag: in a terminal it asks y/N itself. Terraform manages these APIs too, but Cloud Resource Manager must be on before Terraform can read the project, and turning everything on first avoids "API not enabled yet" errors during the first apply.
2. **State.** If the user chose a GCS backend, set it up as in `references/manual-steps.md`. Creating a bucket is a change: ask first.
3. **Credentials for Terraform.** The provider uses Application Default Credentials. If the preflight warned about them, ask the user to run `gcloud auth application-default login`, or export a token for this shell: `export GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token)`. A token expires after about an hour.
4. **Recommender export enrollment** (only with `create_recommender_export = true`; approved with the summary). Once per export project; repeating it is harmless. It shows the data source in the BigQuery console:

   ```bash
   python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py enroll --var-file terraform/environments/<env>.tfvars --execute
   ```

5. **Plan:**

   ```bash
   cd terraform
   terraform init            # add -backend-config=... for a GCS backend
   terraform plan -var-file=environments/<env>.tfvars -out=<env>.tfplan
   ```

6. **Summarize the plan:** counts to add, change and destroy; every destroy or replace by name; resources outside the target project; and anything that differs from the approved summary.

⛔ Wait for approval of this plan. If it destroys or replaces a dataset, table or service account, stop and ask about that item on its own. Never use `-auto-approve`.

## Stage 5: Apply, or hand off

- **Apply mode:** `terraform apply <env>.tfplan`. This applies exactly the plan the user approved. Report the outputs, including `dataform_git_public_deploy_key`, which Stage 6 needs. Then delete `<env>.tfplan`: it holds a copy of the state, including the deploy key.
- **New Recommender export, `manage_org_iam = false`:** give the organization admin the `recommender_export_admin_commands` output (`terraform output recommender_export_admin_commands`). Until they run it, the export's runs fail; after it, the next daily run succeeds. To recover the days whose runs failed, re-run them after the grant (a change; ask first): `scripts/recommender_export.py run --var-file terraform/environments/<env>.tfvars --date <YYYY-MM-DD> --execute`. `status` (read-only) shows the runs.
- **Prepare-only mode:** create a branch (for example `deploy/<env>`) with the summary, the backend settings and a `terraform/environments/<env>.commands.md` listing the exact commands. Commit the tfvars only if the user says their CI reads it from the repository (`git add -f`, since `*.tfvars` is ignored). Never commit state, plan files, preflight JSON or keys. Pushing the branch or opening a PR is a change: ask first.
  - **The commands file** lists, in order: the APIs to turn on (Stage 4; or "already on"), creating the state bucket if needed, `terraform init` with the backend settings, plan and review (the expected counts), apply, pushing `workflow_settings.yaml` (and creating the branch if it's new), adding the deploy key, admin grants (after the apply, since the service account must exist first), the first compile, run and verify, and removal.
  - **Provider versions.** The version constraints are `>=`, so commit `.terraform.lock.hcl` from the local plan to make CI use the reviewed providers. Add CI's platform with `terraform providers lock -platform=<os_arch>` if it differs.
  - **`workflow_settings.yaml`.** Terraform writes it during apply, which in CI happens on the runner, where the file is lost unless CI commits it. So write it now: take the content from a local plan (`null_resource.workflow_settings`, `triggers.content`; see `references/manual-steps.md`), commit it on the deploy branch, and put the push to `dataform_git_default_branch` in the commands file. CI's apply then writes the same content.
  - **A local plan** checks the files and is read-only, but it needs Terraform credentials, so ask first. With a GCS backend, `terraform init` and `plan` create an empty state object under the prefix when none exists, which is harmless; tell the user. To write nothing at all, add a temporary `terraform/backend_override.tf` containing `terraform { backend "local" {} }`, run `terraform init -reconfigure` and the plan, then delete the override.

## Stage 6: Connect Git (the user acts; you guide)

Terraform wrote `workflow_settings.yaml` at the repository root from the tfvars. Dataform compiles from the Git branch, so:

1. The user adds the deploy key from the Terraform output to the repository **with write access** (`references/manual-steps.md`).
2. **The branch.** `dataform_git_default_branch` must exist on the Git host and contain the pipeline code. If it's new, the user creates it from the default branch. Each deployment sharing a repository needs its own branch.
3. Show the diff of `workflow_settings.yaml`, then commit it and push to `dataform_git_default_branch`. Ask before pushing. If this machine can't reach the Git host, push through a Dataform development workspace instead (`references/manual-steps.md`).
4. **Development workspace (optional).** On a first apply, Terraform tries to create the development workspace (`dataform_workspace_name`) before the deploy key is on the Git host, so the apply output shows `WARNING: the Dataform development workspace … was not created`. That's expected, and runs don't need it. If the user wants the workspace, create it after the key is added: in the console, or with `terraform apply -replace='null_resource.dataform_workspace_bootstrap[0]' -var-file=environments/<env>.tfvars` (a change; plan and ask first). `-replace` deletes and re-creates the workspace, so uncommitted changes in it are lost. Runs started from a workspace write to `<dataset>_<environment>`, not the deployment's dataset.

## Stage 7: First run ⛔

1. Compile the release config (creates a compilation result; nothing is executed):

   ```bash
   python3 .agents/skills/ccm-core-deploy/scripts/run_pipeline.py --var-file terraform/environments/<env>.tfvars
   ```

   Compilation errors usually mean `workflow_settings.yaml` wasn't pushed to the right branch, or the deploy key is missing or read-only.
2. ⛔ Tell the user the run reads the export from `default_start_date` (the preflight's full-refresh size and cost), and ask before starting it. Then add `--execute`, plus `--full-refresh` when `CHANGELOG.md` asks for one after an upgrade.
3. When it finishes, run the **ccm-core-verify** skill, and show the user its table.

## After deploying

- **Anomaly alerting:** if the user wants it, it's deployed from the alerting repository in the same project, after this one.
- **New Recommender export (phase 2):** about 2 days later, run the **ccm-core-verify** skill. When it reports that `recommendations_export` has data, propose `enable_recommendations = true`: plan, apply, push `workflow_settings.yaml`, then a run. If the organization has no recommendations yet, only `insights_export` fills; wait.
- **Problems:** if anything fails, use the **ccm-core-troubleshoot** skill.
- **Questions about design:** the **ccm-core-context** skill answers how and why.
- **If you changed `terraform/variables.tf`:** run `python3 tools/gen_variable_reference.py`.
