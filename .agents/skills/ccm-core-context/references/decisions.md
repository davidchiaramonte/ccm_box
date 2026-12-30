# Design decisions (CCM toolkit)

Each entry gives the decision, why it was made, and the alternative. Entries marked *(maintainer)* were agreed with the toolkit's maintainer.

## Net cost = cost + all credits except promotions

`total_net_cost = total_cost + total_credits - total_promotion`, with 0 for `service_description = 'Invoice'`. It's defined only in `vw_gcp_billing_export_daily_summary` *(maintainer)*.

**Why.** Net cost should include every discount the customer actually gets:
- committed use discounts (resource-based and spend-based, including fee utilization offsets)
- sustained use discounts and negotiated discounts
- free tier and subscription benefits

Promotions are left out because large one-off credits, such as migration credits, can push a day's net cost to about zero. That distorts forecasts and anomaly alerts.

**Measured on one large customer over 402 days:**

| Formula | Result |
| :--- | :--- |
| Earlier upstream formula, `total_cost + total_fcud_legacy - total_promotion` | Subtracted the negative promotion amounts, **adding** them: 105% of gross overall, up to 173% on migration-credit days. Also missed resource CUDs (28% of gross) |
| All credits (`total_cost + total_credits`) | Below 10% of gross on 30 days |
| The chosen formula | 71% of gross; never below 63% on any day |

Promotions remain available in `total_promotion`.

**If it changes again.** It's a view change only. Afterwards, fully refresh `project_daily_spend` (it stores net cost) and retrain the anomaly model in the alerting toolkit.

## Incremental load by export partition, with an exclusive high-water mark

**Why.** The raw export is partitioned by export date (UTC), not usage date. Late usage and credits land in newer partitions. The pipeline:
- copies new export partitions
- repartitions them by `usage_start_date` in `time_zone`
- recomputes only the usage dates those partitions touched

This avoids full scans and expensive `MERGE`/`UPDATE` statements.

**How.**
- `max_source_date` is the first partition *not yet* loaded (exclusive), taken from **successful** runs only.
- Each run reloads the last loaded partition (a one-day overlap), so rows landing after midnight UTC are picked up without duplicates.

**Alternative.** Load only partitions whose `last_modified_time` changed, so the pipeline can run on any schedule. Planned for v2.0.0 *(maintainer)*.

## Run lock in `billing_process`

**Why.** Overlapping runs could load the same partitions twice.

**Before v1.1.0.** A run that failed without its own error handler, or was cancelled, left the lock set forever (upstream issue #6).

**Now.** The next run closes an abandoned run as `FAILED`:
- **right away** using BigQuery job history (needs BigQuery User for `bigquery.jobs.list`)
- **otherwise** after `stale_run_timeout_minutes` (default 360; keep it above the longest full refresh)

## One time-zone setting

`time_zone` drives both the schedules and the usage dates (written to `workflow_settings.yaml` as `billing_source_timezone`) *(maintainer)*.

**Why.** Two settings could disagree and shift dates.

**Cost.** Changing it means a full refresh.

## Default schedule: compile at 02:45, run at 03:00 local

**Why.** Export partitions keep receiving rows for about 1-3 hours after midnight UTC. In the Americas, 03:00 local is after that window, so the previous day is final.
- Both crons are in one tfvars block and are easy to turn off (`null`) when CI or another scheduler triggers runs *(maintainer)*.
- Before v1.1.0, the schedule was hard-coded to `null`, so Terraform deployments never ran on their own.

## History: `default_start_date`

At least 13 months, so forecasts and anomaly models see yearly seasonality; 24 months recommended.

**Trade-off.** An earlier date makes the first run, and each full refresh, scan more of the export. Dry-run it first (the deploy preflight does).

## Post-pipeline hook is generic and never fails the run

`post_pipeline_procedures` CALLs any list of procedures after the pipeline. It doesn't mention the alerting toolkit, so it fits the open-source repository *(maintainer)*.

**Why it can't fail the run.** The core load must succeed or fail on its own. A false alarm on a healthy load is worse than a logged hook failure *(maintainer)*. Outcomes go to `process_msg`.

**Why a hook at all.** Alerts run as soon as fresh data lands, whatever triggered the run, instead of at a fixed time that might come before the run finishes.

## Recommendations and Azure are off unless exactly "true"

**Why.** Before v1.1.0, a missing setting turned them on, which broke deployments without those exports. The Terraform default for `enable_recommendations` is `false`.

## Labels: generic keys only

Organization-specific label keys were removed. Google's GKE cost-allocation keys stay active, and a few commented-out examples show how to add yours *(maintainer)*.

**Changing keys** needs a full refresh, because incremental tables don't add columns.

## BigQuery User for the pipeline service account (optional)

**Why.** It gives `bigquery.jobs.list`, which lets step 00 close a failed run right away, with the failed step and error message.

**Without it.** The lock waits `stale_run_timeout_minutes`.

## Terraform writes `workflow_settings.yaml`

**Why.** It keeps one source of truth (the tfvars) for project, dataset, export, time zone, history and hook settings.

**Cost.** The file must be committed and pushed to the Git branch Dataform compiles from.

## External IAM is optional (`manage_external_iam`)

**Why.** In many organizations, the billing export project is locked down, and the deployer can't change its IAM. Terraform can't add a binding without permission to set the policy, even if the binding already exists.
- **`false`:** Terraform skips the cross-project grant, and an administrator makes it.
- **`true` (default):** keeps the old behavior.

## Exports: discover first; create only the Recommender export, and only when there's none

**Why discover.** Deployments assumed the exports existed where someone said they were. `check_exports.py` looks (organization-wide through Cloud Asset Inventory when allowed) and counts an export as live only if it was updated in the last 2 days, so a stale leftover is never picked.

**Billing export: guided, not automated.** There's no API or Terraform resource to turn it on, so the deploy skill stops with console steps. A first-time export backfills only the previous month (into a multi-region dataset), so a new deployment starts with about 2 months of history: deploy anyway, and keep daily anomaly alerts off until about 90 days.

**Recommender export: optional Terraform (`create_recommender_export`, off by default).**
- **Never a duplicate.** Two transfers into one dataset overwrite each other, and two exports duplicate the data, so discovery runs first and Terraform only writes to a dataset it creates.
- **Its own service account.** The transfer keeps running when people leave, and its one organization-level role (Recommender Exporter) is easy to audit. The role is granted by Terraform only with `manage_org_iam = true`; usually an organization admin runs the printed command. The transfer is created either way: its runs fail until the grant, then recover.
- **Two phases.** The first data arrives about 2 days after creation, with no history, so `enable_recommendations` stays off until `recommendations_export` has data (the verify skill says when).
- **Least privilege.** BigQuery Job User on the project and Data Editor on the export dataset are enough for the transfer (tested), rather than the BigQuery Admin the product docs suggest. Negotiated prices need `billing.resourceCosts.get`, which only broad roles contain, so it's a one-permission custom role, and only when asked for.
- **Enrollment by API call.** The provider version this repository allows doesn't have the enrollment resource (8.2+), so the deploy skill makes the one-time, repeat-safe call. Terraform can create the transfer without it; enrollment shows the data source in the console.
