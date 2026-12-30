# Manual steps (CCM toolkit)

These are things the user does, or that you do only after they say yes. Show the exact command and explain what it changes before running anything.

## Turn on the Cloud Billing export

When `check_exports.py` finds no live standard export. Only the console can do this (there's no API or Terraform), and it needs **Billing Account Administrator** or **Billing Account Costs Manager** on the billing account, plus **BigQuery User** on the project that will hold the data.

1. **Dataset.** In the project that should hold billing data (often a central FinOps or data project), create a BigQuery dataset in a **multi-region location (US or EU)**. A multi-region dataset gets the previous month backfilled when the export is first turned on; a regional dataset gets data only from that day. Use the same location as this deployment's `location`.
2. **Export.** Billing → choose the billing account → **Billing export** → **BigQuery export** → **Standard usage cost** → **Edit settings** → pick the project and dataset → **Save**. Turn on **Detailed usage cost** in the same place if the alerting toolkit's utilization module will be used (per-resource cost).
3. **Wait and check.** The first data usually arrives within hours; the backfill can take up to 5 days. Rerun `check_exports.py` until the export shows as live, then continue.

**History.** A new export holds at most about 2 months (the backfilled month plus the current one), and it can't be backfilled further. Deploy anyway, with `default_start_date` at the export's first usage date (the preflight reports it). Daily anomaly alerts need about 90 days of history and forecasts 13 months; the verify skill reports the days so far and the dates they're reached.

## Terraform state in a GCS bucket (recommended; required for production)

Both repositories default to local state. For a shared or production deployment, keep the state in a versioned bucket in the target project.

1. **Create the bucket.** This is a change: ask first. The user can also pick an existing bucket.

   ```bash
   gcloud storage buckets create gs://<project>-tfstate --project <project> \
     --location <location> --uniform-bucket-level-access --public-access-prevention
   gcloud storage buckets update gs://<project>-tfstate --versioning
   ```

2. **Point Terraform at it.** Create `terraform/backend.tf` (it's safe to commit; it holds no secrets):

   ```hcl
   terraform {
     backend "gcs" {}
   }
   ```

   Then initialize with the bucket and a prefix per repository and deployment. `<env>` is the deploy skill's file stem, which includes a non-blank `instance_id`, so two instances never share a prefix (sharing one would make the second plan replace the first):

   ```bash
   terraform init -backend-config="bucket=<project>-tfstate" -backend-config="prefix=ccm-core/<env>"
   ```

   The state holds the generated deploy key's private key (`tls_private_key`), so limit who can read the bucket.

3. **Existing local state?** `terraform init -migrate-state` copies it into the bucket. Ask first, and keep the local copy until a `terraform plan` shows no changes.

## Git deploy key for Dataform

Terraform generates an SSH key pair, stores the private key in Secret Manager (`ccm-dataform-git-ssh-key[-<instance_id>]`) and prints the public key as the output `dataform_git_public_deploy_key`.

The user adds the public key to the repository named in `dataform_git_remote_url`, **with write access**:

- **GitHub:** Settings → Deploy keys → Add deploy key → paste the key → tick "Allow write access".
- **With the GitHub CLI** (a change; ask first):

  ```bash
  terraform -chdir=terraform output -raw dataform_git_public_deploy_key > /tmp/ccm_deploy_key.pub
  gh repo deploy-key add /tmp/ccm_deploy_key.pub --repo <org>/<repo> --title "ccm-dataform-<env>" --allow-write
  ```

- **GitLab:** Settings → Repository → Deploy keys, with "Grant write permissions".

**Host public key.** Use the Git host's published SSH host key for `dataform_git_host_public_key`. The templates already hold GitHub's ed25519 key; GitHub also lists its keys in the `ssh_keys` field of https://api.github.com/meta. Check the fingerprint with `ssh-keygen -lf <file with the key>` against the host's published fingerprints (GitHub: "GitHub's SSH key fingerprints" in its docs). `ssh-keyscan` also works where your security policy allows it, but some corporate machines block it.

## Push `workflow_settings.yaml`

Terraform writes `workflow_settings.yaml` at the repository root from the tfvars. Dataform reads it from the Git branch, not from your disk. The copy already committed in the repository belongs to whichever deployment pushed it last; Terraform overwrites it locally on every apply.

**The branch.** `dataform_git_default_branch` must exist on the Git host and contain the pipeline code (`definitions/`, `includes/`). If it's new, create it from the default branch. If several deployments share one repository, each needs its own branch, because there's one `workflow_settings.yaml` per branch.

From a machine that can reach the Git host:

```bash
git diff workflow_settings.yaml          # show the user
git add workflow_settings.yaml
git commit -m "Configure Dataform workflow settings for <env>"
git push origin HEAD:<dataform_git_default_branch>   # a change: ask first
```

**No Git access from this machine** (for example a network that blocks the Git host): push through Dataform, which reaches the host with the deploy key. In the console: BigQuery → Dataform → the repository → a development workspace (create one once the deploy key is on the host) → open `workflow_settings.yaml` → paste the generated content → Commit → Push. The Dataform API's workspace `writeFile`, `commit` and `push` methods do the same.

**Prepare-only mode.** Terraform writes the file during apply, so in CI it lands on the runner and is lost unless CI commits it. Write it ahead instead, from a local plan:

```bash
cd terraform
terraform show -json <env>.tfplan | python3 -c 'import json,sys; p=json.load(sys.stdin); print(next(r["change"]["after"]["triggers"]["content"] for r in p["resource_changes"] if r["address"]=="null_resource.workflow_settings"))' > ../workflow_settings.yaml
```

Commit it on the deploy branch, and list the push to `dataform_git_default_branch` in `<env>.commands.md`. CI's apply then writes the same content, so there's no diff.

## First run and full refreshes

To compile only:

```bash
python3 .agents/skills/ccm-core-deploy/scripts/run_pipeline.py --var-file terraform/environments/<env>.tfvars
```

To run (ask first; the first run reads the export from `default_start_date`):

```bash
python3 .agents/skills/ccm-core-deploy/scripts/run_pipeline.py --var-file terraform/environments/<env>.tfvars --execute
```

- **Full refresh.** Add `--full-refresh` when `CHANGELOG.md` asks for one after an upgrade, after changing `time_zone`, or after changing `default_start_date`. It rebuilds the incremental tables.
- **In the console.** BigQuery → Dataform → repository → Release configurations → the release config → "Start execution" runs the same thing.

## Turning schedules off (runs triggered elsewhere)

Set both `dataform_release_cron_schedule` and `dataform_workflow_cron_schedule` to `null` and apply. Then something else (CI, Cloud Scheduler, Workflows, Composer) must compile and invoke the release config, as `run_pipeline.py` does.

## A new Recommender export (`create_recommender_export = true`)

1. **Enrollment** (Stage 4, before the plan; a change, approved with the summary). Once per export project, and repeat-safe:

   ```bash
   python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py enroll --var-file terraform/environments/<env>.tfvars --execute
   ```

2. **Organization grant.** With `manage_org_iam = true`, the apply makes it and waits two minutes before creating the transfer. Otherwise give the organization admin the commands from `terraform output recommender_export_admin_commands`. The transfer's runs fail until the grant.
3. **First data.** The transfer runs right after it's created, then every 24 hours. Each run exports one date, and the service defers it until that date's data is ready, about 2 days later; so the tables fill about 2 days after the transfer is created, with no earlier history. After an admin grant, re-run the days whose runs failed (a change; ask first), then check:

   ```bash
   python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py run --var-file terraform/environments/<env>.tfvars --date <YYYY-MM-DD> --execute
   python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py status --var-file terraform/environments/<env>.tfvars
   ```

   `--date` defaults to 2 days ago. Only dates since the organization's opt-in work, at most 30 days back.
4. **Phase 2.** When the verify skill (or `status`) reports that `recommendations_export` has data, propose `enable_recommendations = true`: plan, apply, push `workflow_settings.yaml`, then a pipeline run. `insights_export` can fill first: an organization with no recommendations yet has no `recommendations_export`.

**Negotiated prices** (`recommender_export_negotiated_prices = true`). The export's service account also needs `billing.resourceCosts.get` on the projects and `roles/billing.viewer` on the billing account. Only broad roles such as Viewer contain `billing.resourceCosts.get`, so Terraform (with `manage_org_iam = true`) creates a one-permission custom role on the organization; without it, `recommender_export_admin_commands` lists the `gcloud iam roles create` and binding commands for the admins. A deleted custom role keeps its ID reserved for a while, so a destroy followed by a re-create can need a new `instance_id` or an undelete.

## Removing the toolkit

1. **Destroy.** `terraform destroy -var-file=environments/<env>.tfvars` removes what Terraform created, including the billing-project grant when `manage_external_iam = true`. Ask first, and show the plan with `terraform plan -destroy` before that.
2. **Data.** With `deletion_protection = true`, the dataset's tables are kept. Destroying a dataset with data needs its own explicit yes.
3. **APIs.** These stay on.
4. **Outside Terraform state.** The summary's "Outside Terraform state" table lists them. The user removes the deploy key and any branch created for this deployment from the Git host. An admin removes the billing export grant if they made it (`manage_external_iam = false`), and the organization grants for a Recommender export if they made them (`manage_org_iam = false`). Delete a state bucket created for this deployment only after the destroy succeeds, and only with a yes.
5. **Recommender export.** If this deployment created it, the destroy removes the transfer, its service account and the dataset (the dataset's tables are kept under `deletion_protection = true`, so the destroy stops there until they're dealt with). Recommendations stop flowing into BigQuery for everyone who reads that export: check first.
6. **Workspaces.** The destroy deletes the toolkit's development workspace (`dataform_workspace_name`) before the repository; uncommitted changes in it are lost, so check first. Any other workspace blocks the repository's deletion (`Repository contains workspaces`): list them, check each for uncommitted changes, and delete them after a yes (`ccm-core-troubleshoot`, known issues).
7. **Plan files.** Delete `<env>.tfplan` and any destroy plan after applying them: they hold a copy of the state, including the deploy key.
