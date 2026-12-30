# Known issues and fixes (CCM toolkit)

Names below use `<p>` for the project, `<ds>` for the output dataset (`ccm_toolkit[_<instance_id>]`) and `<sa>` for the pipeline service account (`gsvc-ccm-toolkit[-<instance_id>]@<p>.iam.gserviceaccount.com`).

## Run lock

**Symptom.** The run halts in `00_init_pipeline` with: `Run N (started …) is still in progress. Halting execution. …`.

**Cause.** `billing_process` has a row with `process_end_time IS NULL`. The lock prevents overlapping runs. Since v1.1.0, an abandoned run is closed automatically as `FAILED`:
- **Right away** once its Dataform run has stopped, when the service account has BigQuery User (`bigquery.jobs.list`). The error comes from job history.
- **Otherwise** after `stale_run_timeout_minutes` (default 360).

**Confirm (read-only).**
1. In BigQuery → Dataform → workflow execution logs, check that no invocation is running.
2. Read the open row:

   ```sql
   SELECT process_id, process_start_time, process_status, failed_step, process_msg
   FROM `<p>.<ds>.billing_process` WHERE process_end_time IS NULL
   ```

**Fix (a change; ask first).**
- Wait for the automatic close, or run the `UPDATE` printed in the halt message:

  ```sql
  UPDATE `<p>.<ds>.billing_process`
  SET process_end_time = CURRENT_TIMESTAMP(), process_status = 'FAILED', process_msg = 'Closed manually'
  WHERE process_id = <N>
  ```

  Then rerun the pipeline.
- **Never close a run that's still executing.** Two overlapping runs can duplicate data.

## Failed runs

**Symptom.** `process_status = 'FAILED'`, `failed_step` set, `process_msg = 'FAILED at <step>: <error>'`.

**Cause.** The message has the BigQuery error. Common ones:
- the permission or location errors below
- quota or slot limits, or a deadline on a very large full refresh
- a schema change in the export (rare)

**Fix.** Fix the cause, then rerun. Since v1.1.0, the high-water mark comes from successful runs only, so the rerun reloads what the failed run touched with no gaps or duplicates.

## Git and compilation

**Symptoms.**
- The release config's last compilation shows errors.
- `run_pipeline.py` prints compilation errors.
- Dataform says it can't read from the remote.

**Causes and fixes.**

| Cause | Confirm | Fix |
| :--- | :--- | :--- |
| `workflow_settings.yaml` not pushed, or pushed to another branch | Compare the file in Git on `dataform_git_default_branch` with the local one Terraform wrote | Commit and push it to that branch (ask first) |
| Deploy key missing or read-only | Git host → deploy keys | Add the `dataform_git_public_deploy_key` output with **write access** |
| Wrong host public key | `ssh-keyscan -t ed25519 <host>` versus `dataform_git_host_public_key` | Update the tfvars, plan, apply (ask first) |
| Branch doesn't exist | The Git host's branch list, or `git ls-remote <url> <branch>` from a machine that can reach the host. Without Git access, the release config's compilation error names the missing branch | Create the branch from the default branch (it must contain the pipeline code), or change `dataform_git_default_branch` |
| SQLX error after a code change | The compilation error names the file | Fix the code, push, compile again |

## Permissions

**Symptom.** "Access Denied: Table <export>: User does not have permission…" in step 01 or the source view.

**Cause.** `<sa>` lacks BigQuery Data Viewer on the billing export: `manage_external_iam = false` and the admin grant wasn't made, or the export moved.

**Confirm.** Check IAM on the export dataset or project for `<sa>`.

**Fix.** Grant `roles/bigquery.dataViewer` on the export dataset or project. This is an IAM change outside the project: get an explicit yes, or ask the admin to make it.

**Recommendations.** The Recommender export also needs Data Viewer when it lives elsewhere.

## Location mismatch

**Symptom.** "Not found: Dataset <export dataset> was not found in location <X>".

**Cause.** `location` (the output dataset) differs from the export dataset's location.

**Fix.** Set `location` to the export's location. Changing the location of an existing dataset means a new dataset: plan it, get explicit approval for the replacement, then run a full refresh.

## Stale data

**Symptom.** The newest usage date stays put.

**Checks.**
1. Is the schedule on? (verify → Dataform.)
2. Is the last scheduled run failing?
3. Is the export itself current? (preflight → date range.)
4. If both crons are `null`, is the external trigger (CI or a scheduler) still running?

**Fix.** Follow whichever check fails.

## Data differences

**Small reconciliation differences on recent days.** Rows can land in the export after midnight UTC. Each incremental run reloads the last export partition, so they appear on the next run. Look again after the next run.

**Persistent differences or duplicate `pk` rows.** Usually a deployment upgraded from v1.0.0 without a full refresh: older run logs store the high-water mark as inclusive. Fix with one full refresh (`run_pipeline.py --execute --full-refresh`; ask first, since it reads the export from `default_start_date`).

**Totals don't match the console's billing reports.** Check:
- **Net cost.** `total_net_cost` = cost + all credits except promotions, which differs from "cost after credits".
- **Time zone.** Usage dates are in `time_zone`, not UTC.
- **Settling.** The last 1-2 days are still changing.

## Partition filter

**Symptom.** "Cannot query over table … without a filter over column(s) 'usage_start_date' …".

**Cause.** `usage_partitioned_billing_export` requires a partition filter.

**Fix.** Add `WHERE usage_start_date >= …` (or between) to the query. Don't remove the requirement: it prevents expensive full scans.

## Terraform

| Error | Cause | Fix |
| :--- | :--- | :--- |
| `Error 409: Already exists` (dataset, service account, secret, repository) | The resource was created earlier outside this state | Use the existing state (the GCS backend or the original checkout). Otherwise `terraform import` the resource; ask first, and plan afterwards to confirm no destroy |
| `SERVICE_DISABLED` / `API has not been used in project` right after enabling | API propagation | Wait 1-2 minutes, then plan and apply again |
| `cloudresourcemanager.googleapis.com` disabled | Terraform reads the project number through it | Enable it (a change; ask): `gcloud services enable cloudresourcemanager.googleapis.com --project <p>` |
| `WARNING: the Dataform development workspace … was not created` | Expected on a first apply: the workspace needs Git access, and the deploy key only exists after this apply | Optional; runs don't need it. After adding the deploy key, create it in the console, or with `terraform apply -replace='null_resource.dataform_workspace_bootstrap[0]' -var-file=environments/<env>.tfvars` (plan and ask first) |
| Workspace bootstrap step fails, or `gcloud: not found` | The `null_resource.dataform_workspace_bootstrap` step calls the Dataform API with `GOOGLE_OAUTH_ACCESS_TOKEN`, or gcloud on PATH | Install gcloud, or export `GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token)` |
| `Error 403` creating IAM members on the billing project | The deployer can't set IAM there | Set `manage_external_iam = false` and ask the admin for the grant (see Permissions) |
| Validation error: "… looks like a placeholder …" | A template value is still in the tfvars | Replace it with the real value |
| Token expired mid-apply (`oauth2: token expired`) | `GOOGLE_OAUTH_ACCESS_TOKEN` is valid for about an hour | Export a new token and rerun `terraform apply` with a new plan |
| `Error acquiring the state lock` | Another apply is running, or a crashed one left a lock | Check no one else is applying. Then `terraform force-unlock <id>` (a change; ask first) |
| `Error 400: Repository contains workspaces` on destroy | The repository's `FORCE` deletion policy covers compilation results and workflow invocations, not workspaces. The destroy deletes the toolkit's own workspace first, but not workspaces created by hand, or the toolkit's own when its bootstrap resource is already out of state | List the workspaces: `curl -H "Authorization: Bearer $(gcloud auth print-access-token)" https://dataform.googleapis.com/v1beta1/<repository>/workspaces`. Check each for uncommitted work (`…/workspaces/<name>:fetchFileGitStatuses`, `…:fetchGitAheadBehind?remoteBranch=<branch>`). Delete them after a yes (`curl -X DELETE …/workspaces/<name>`), then plan the destroy again and apply |
| `Error 409: Already Exists: Dataset <p>:recommender_export` (`create_recommender_export = true`) | The dataset exists outside this state: another instance's export, or one made by hand | Don't import it. Point `recommendations_project_id` / `recommendations_dataset_name` at it if it's a live export (`check_exports.py`), or pick another `recommender_export_dataset` |
| `Error 403` creating `google_organization_iam_member` or the custom role (`manage_org_iam = true`) | The deployer can't change organization IAM | Set `manage_org_iam = false`, plan and apply, and give the organization admin `recommender_export_admin_commands` |

## Exports

**No live billing export.** `check_exports.py` reports `FAIL no live standard billing export found`, or only stale ones.
- **Cause.** The export was never turned on, was turned off, now writes to another dataset, or lives in a project the search didn't cover.
- **Fix.** Ask the user where it should be and rerun with `--projects <billing project>`; an organization-wide search needs Cloud Asset Viewer on the organization. If there's none, a billing account admin turns it on in the console (`ccm-core-deploy`, `references/manual-steps.md`). There's no API for it.

**A new export has only a few weeks of data.** A first-time export backfills the previous month into a multi-region dataset (US or EU), and nothing into a regional one. History can't be backfilled further. Set `default_start_date` to the earliest usage date the preflight reports, and keep daily anomaly alerts off until about 90 days (the verify skill reports the date).

**Recommender export runs fail with `User does not have required permission 'recommender.resources.export'`.**
- **Cause.** The identity the transfer runs as lacks Recommender Exporter on the organization. For an export this repository created, the organization grant (`manage_org_iam = false`) hasn't been made yet, or was removed. A new grant takes a minute or two to apply.
- **Confirm.** `scripts/recommender_export.py status` (deploy skill) prints the run's messages.
- **Fix.** The organization admin runs `recommender_export_admin_commands` (`terraform output`). The next daily run then succeeds. To recover a failed day, re-run it (a change; ask first): `scripts/recommender_export.py run --date <YYYY-MM-DD> --execute`; that's what the message's "triggering a backfill for this date" means.

**A run stays `PENDING` for a day: "Transfer deferred due to source data not being available".** Normal. Each run exports one date, and the service waits until that date's data is ready, about 2 days after it. A run for today is rescheduled to about a day later.

**A Recommender transfer is disabled** (`check_exports.py`: `disabled`, newest data weeks or months old; the console shows no next run).
- **Cause.** Someone turned it off, or, more often, the Data Transfer Service disabled it after its owner's credentials stopped working (the person who created it left or lost access).
- **Fix** (a change, by whoever can manage the transfer; ask first). Don't create a second export: fix this one.
  1. Move it to a service account in the transfer's project: `bq update --transfer_config --update_credentials --service_account_name=<name>@<project>.iam.gserviceaccount.com projects/<project>/locations/<location>/transferConfigs/<id>`. The service account needs Recommender Exporter on the organization, BigQuery Data Editor on the dataset and BigQuery Job User on the project. Whoever runs the command needs permission to act as it.
  2. Re-enable it: BigQuery → Data transfers → the transfer → Enable transfer.
  3. Each day's data lands about two days later. Every day is a full snapshot, so the gap doesn't affect current recommendations; Schedule backfill can fill recent days (dates after the organization opted in).
- The pipeline reads the same dataset again as soon as it's fresh. Switch on `enable_recommendations` then, if it was off.

**Two transfers write to one dataset.** `check_exports.py` warns: they overwrite each other's tables. Keep one; delete the other in BigQuery → Data transfers (a change; ask first, and check who owns it).

**Only `insights_export`, no `recommendations_export`.** The export runs, but the organization had no recommendations at its last run (common in new or small organizations: some recommenders need weeks of usage). Keep `enable_recommendations = false`; the verify skill shows when `recommendations_export` appears.

**`enable_recommendations = true` but `recommendations_export` is missing.** The recommendation steps fail. Set it to `false` until the export has data, then apply and push `workflow_settings.yaml`.

**Enrollment fails** (`recommender_export.py enroll`). With `SERVICE_DISABLED`, turn on `bigquerydatatransfer.googleapis.com` first (`enable_apis.py`). With `403`, the deployer needs to manage transfers in the export project (BigQuery Admin or Owner). Enrollment only shows the data source in the console; Terraform can create the transfer without it.

**Organization-wide search unavailable.** `check_exports.py` says Cloud Asset Viewer is missing, or the Cloud Asset API is off. It then searches only the named projects. Ask for `roles/cloudasset.viewer` on the organization, turn on `cloudasset.googleapis.com` in the deployment project (a change; ask), or pass `--projects`.

## Post-pipeline hook

**Symptom.** `process_msg` contains `<procedure>: FAILED …`. The run itself succeeds.

**Causes.**
- The procedure doesn't exist yet. For example, `sp_run_daily_alerting` before the alerting toolkit is deployed.
- `<sa>` can't call it. The alerting Terraform grants Data Viewer on `anomaly_detection` and Connection User on the alert connection.
- The procedure itself failed.

**Fix.**
- Deploy the alerting toolkit, or remove the procedure from `post_pipeline_procedures`. Either way, apply and push `workflow_settings.yaml`.
- For a failure inside the procedure, read its own logs. For the alerting toolkit, that's the alerting repository's troubleshoot skill.
