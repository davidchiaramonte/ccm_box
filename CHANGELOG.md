# Changelog

All notable changes to this toolkit are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Versioning

Releases are Git tags named `vMAJOR.MINOR.PATCH` ([semantic versioning](https://semver.org/)), with release titles in the form `vX.Y.Z – YYYY-MM-DD`.

| Bump | When | Examples |
| :--- | :--- | :--- |
| **MAJOR** | A change that can break existing queries, dashboards or models | Renamed or removed output columns; a changed metric definition (such as net cost); a change that needs a full refresh |
| **MINOR** | New optional features or settings, backward compatible | A new optional view; a new variable with a default that keeps current behavior |
| **PATCH** | Bug fixes with no schema change | A filter fix; a comment or documentation fix |

Every release section lists **Added / Changed / Fixed / Removed** and ends with **Upgrade notes**: the exact steps for deployments on the previous version. The baseline before this changelog is tagged `v1.0.0`. **v2.0.0 is reserved** for the incremental pipeline that can run on any schedule (load only changed export partitions); until then, releases are v1.x and any breaking changes are spelled out in the upgrade notes.

## [Unreleased] – proposed v1.1.0

### Added
- Terraform variables `dataform_release_cron_schedule` (default `45 2 * * *`) and `dataform_workflow_cron_schedule` (default `0 3 * * *`), interpreted in `time_zone`. Set both to `null` to turn scheduling off.
- Optional recommendation settings `recommendations_project`, `recommendations_dataset` and `recommendations_owner_mapping_table` (Terraform: `recommendations_project_id`, `recommendations_dataset_name`, `recommendations_owner_mapping_table`). Blank values keep the previous behavior.
- Optional views `vw_active_recommendations` and `vw_recommendation_savings_vs_spend` (only when recommendations are enabled).
- Optional post-pipeline hook: `post_pipeline_procedures` lists BigQuery procedures to CALL as soon as the pipeline finishes (action `99_post_pipeline_hooks`, disabled when blank). A failing procedure never fails the run: each outcome (OK / FAILED) is logged to the run's `process_msg`, and the action itself completes successfully.
- New columns in `gcp_billing_recommendations`: `project_number`, `impact_cost_amount`, `estimated_monthly_savings`.
- `SQL Queries/` examples: Metadata Enrichment and Cost Nowcast (not part of the pipeline).
- `SQL Queries/` example: Cost Optimization Views. BigQuery-only views over the billing exports and the Recommender export: per-service cost views and rules for networking (8 rules), Compute Engine, commitments, Bigtable, GKE, Cloud Storage, Cloud Logging, Pub/Sub, Spanner and Dataflow, one combined findings view (`vw_co_recommendations`, whose first 28 columns match the alerting toolkit's `vw_util_recommendations`), an hourly network spike table function, and audit queries for a results workbook. Not part of the pipeline.
- Run status in `billing_process`: new columns `process_status` (`RUNNING`, `SUCCEEDED`, `FAILED`) and `failed_step` (the Dataform action that failed, when known). Failed runs record `FAILED at <step>: <error>` in `process_msg`.
- Terraform variable `stale_run_timeout_minutes` (default 360; `workflow_settings.yaml`: `stale_run_timeout_minutes`), see Fixed.
- Terraform variable `default_start_date` (default `2024-08-01`, the previous hard-coded value): the earliest usage date loaded by a full refresh. Use at least 13 months of history so forecasts and anomaly models can see yearly seasonality; 24 months is recommended if your export goes back that far.
- Agent skills for AI coding agents (open Agent Skills format), so an agent can deploy the toolkit with approval stops before any change: `AGENTS.md`; skills in `.agents/skills/` (`ccm-core-deploy`, `ccm-core-verify`, `ccm-core-troubleshoot`, `ccm-core-context`) with read-only `preflight.py` and `verify.py` scripts and `run_pipeline.py` (compile, and run only with `--execute`); pointer files for Claude Code (`CLAUDE.md`, `.claude/skills/`) and Gemini CLI (`GEMINI.md`); `tools/gen_variable_reference.py` (variable reference generated from `variables.tf`) and `tools/sync_skill_pointers.py`.
- Terraform variable `manage_external_iam` (default `true`, the current behavior). Set it to `false` when an administrator grants BigQuery Data Viewer on the billing export instead of Terraform, for example when the deployer can't change IAM on the billing project.
- Terraform validation for `project_id`, `environment`, `instance_id`, `region`, `location`, `time_zone`, both cron schedules, `post_pipeline_procedures`, `raw_billing_*` and `dataform_git_remote_url`. Template placeholders (`your-…`, `XXXXXX`, `your-org`) now fail at plan time instead of deploying to the wrong place.
- `required_version = ">= 1.3.0"` for Terraform.
- **Export discovery and an optional Recommender export.** `.agents/skills/ccm-core-deploy/scripts/check_exports.py` (read-only) finds the billing exports (standard and detailed: billing account, location, data range, live or stale) and the Recommender export (tables, transfers, last runs, duplicates), organization-wide through Cloud Asset Inventory when the account has Cloud Asset Viewer, otherwise in named projects. When there's no Recommender export to reuse, `create_recommender_export = true` creates one (`terraform/recommender_export.tf`): a dataset, a service account and a daily BigQuery Data Transfer Service transfer for `organization_id`. New variables: `create_recommender_export`, `organization_id`, `recommender_export_project_id`, `recommender_export_dataset`, `recommender_export_location`, `manage_org_iam` (Terraform grants Recommender Exporter on the organization), `recommender_export_negotiated_prices` and `recommender_export_billing_account_id`. New outputs: `recommender_export`, `recommender_export_admin_commands`. `scripts/recommender_export.py` enrolls the data source, shows the transfer's runs and tables, and starts a run. The verify skill reports the export's data and when to switch on `enable_recommendations`, and the days of billing history.

### Changed
- **Recommendations and Azure are off unless `enable_recommendations` / `enable_azure` is exactly `"true"`.** Previously a missing setting turned them on. The Terraform variable `enable_recommendations` now also defaults to `false` (it was `true`). The non-Terraform `workflow_settings_template.yaml` now has commented-out blocks to uncomment.
- One time-zone setting: the Terraform template sets `billing_source_timezone` from `time_zone` (which also drives the schedules) instead of a hard-coded `"America/Los_Angeles"`.
- Net cost is read from `vw_gcp_billing_export_daily_summary.total_net_cost` everywhere (savings view, Dev query, examples), and never re-defined.
- **Net cost definition (breaking):** `total_net_cost` is now cost + all credits except promotions (`total_cost + total_credits - total_promotion`). The previous definition, `total_cost + total_fcud_legacy - total_promotion`, subtracted the (negative) promotion amounts, which added them on top of cost, and left out resource-based CUDs, fee utilization offsets, SUDs and negotiated discounts. Promotions stay out of net cost because large one-off credits can push daily net cost to about zero and distort forecasts and anomaly alerts; they remain available in `total_promotion`. The Cost Nowcast example uses the same definition.
- Incremental billing load (`01_get_billing_data.sqlx`): the high-water mark is now exclusive, the run metadata matches the loaded window, and each incremental run reloads the last export partition to pick up rows that land after midnight UTC.
- The Dataform workspace bootstrap step calls `gcloud` from `PATH` (it called `/usr/bin/gcloud`), so `terraform apply` works on macOS and Windows as well as Linux and Cloud Shell.
- **`instance_id` is now required.** It defaulted to `"np"`, while the alerting toolkit's default was blank, so two deployments left on their defaults didn't match. Use `""` when there's one billing export.

### Fixed
- **A failed or cancelled run no longer blocks all later runs** (upstream issue #6). A run that failed in a step without its own error handler left `process_end_time` NULL, so every later run halted with "An active process was found". Now `00_init_pipeline` closes such a run as `FAILED` first: right away once its Dataform run has stopped (no job of that workflow invocation running for 5 minutes), with the failed step and error message taken from BigQuery job history; or, if job history can't be read, once it is older than `stale_run_timeout_minutes`. A run that is really still running keeps the lock, and the halt message now says how to close a run by hand.
- **Re-runs after a failure no longer skip or duplicate data.** Failed runs used to count as finished, so the next run started after their high-water mark and the dates they loaded were never rebuilt downstream. The high-water mark now comes from successful runs only, and the incremental load deletes everything from the reload partition on (not just one partition) before reloading, so partitions a failed run already loaded aren't duplicated.
- Step 04 no longer marks the run finished before `project_daily_spend` (which runs in parallel) has completed; `99_end_pipeline` now waits for both. Previously `project_daily_spend` could miss the active run and skip that day's dates.
- `project_daily_spend` no longer fails when a run processes no new dates (for example a same-day re-run).
- `gcp_billing_recommendations`: the sign of `impact_cost_nanos` now matches `impact_cost_unit`; recommendations with no target resources are no longer dropped; removed a duplicate `CASE` branch.
- `cron_schedule` was hard-coded to `null`, so Terraform deployments never ran on a schedule.
- The Azure Advisor declaration used `raw_azure_table_name` instead of `azure_advisor_table_name`.
- The billing export source view had a hard-coded partition filter (`2024-08-01`), so a `default_start_date` earlier than that silently loaded less history. The filter now follows `default_start_date`.
- In a new project, Terraform could grant roles to the Dataform service agent before the agent existed, and create the repository before those grants were in place. The grants now reference the service identity, and the 30-second IAM wait covers them.
- `terraform destroy` failed with "Repository contains workspaces": the repository's `FORCE` deletion policy doesn't cover workspaces. The destroy now deletes the toolkit's development workspace first (other workspaces must be deleted by hand). The workspace bootstrap also says when the workspace already exists, instead of printing the deploy-key warning.
- `tools/agent_gcp.py`: BigQuery queries from the skills' scripts could fail with a read timeout, because the HTTP timeout (60 s) equaled BigQuery's wait. The HTTP timeout is now two minutes longer than the wait, and longer queries are polled.

### Removed
- Organization-specific label and tag columns in the label, project-label and tag tables. Add your own keys in `03_build_labels.sqlx`, `03_build_project_labels.sqlx` and `03_build_tags.sqlx`.
- **Renamed** `gcp_billing_recommendations.impact_duraction_seconds` → `impact_duration_seconds` (typo fix).

### Upgrade notes (from v1.0.0)
1. **Renamed column:** update queries and dashboards from `impact_duraction_seconds` to `impact_duration_seconds`. Or, for one release, create a compatibility view:
   ```sql
   CREATE OR REPLACE VIEW `<project>.<dataset>.gcp_billing_recommendations_compat` AS
   SELECT *, impact_duration_seconds AS impact_duraction_seconds
   FROM `<project>.<dataset>.gcp_billing_recommendations`;
   ```
2. **Full refresh once:** run the Dataform workflow once with "Run with full refresh". Older run logs store the high-water mark as inclusive, and a full refresh rebuilds every table under the new incremental logic.
3. **Schedules:** Terraform deployments now run daily at 03:00 in `time_zone`. If you trigger runs yourself (CI/CD, Data Transfer Service), set both cron values to `null` in your `.tfvars` file before `terraform apply`. If you deploy the anomaly alerting toolkit, schedule its daily trigger after the pipeline run.
4. **Recommendations / Azure:** if you used either without setting `enable_recommendations: "true"` / `enable_azure: "true"` (or, with Terraform, relied on the old `enable_recommendations = true` default), set it explicitly now. They are off otherwise.
5. **Time zone:** usage dates now follow `time_zone`. If your `time_zone` isn't `America/Los_Angeles`, the next `terraform apply` switches usage dates from Pacific time to `time_zone`. Run a full refresh afterwards, or set `time_zone = "America/Los_Angeles"` to keep the previous behavior.
6. **Net cost:** the definition changed (see Changed). Run a full refresh of `project_daily_spend` (it stores `total_net_cost`) and retrain any model trained on `total_net_cost` (for example the alerting toolkit's ARIMA model). Dashboards and reports that show net cost will show lower values from the next run. If you need the previous numbers for a transition period, compare with `total_cost + total_fcud_legacy - total_promotion` from `gcp_billing_export_daily_summary`.
7. **Run status:** the next run adds `process_status` and `failed_step` to `billing_process` (older rows stay NULL). With Terraform, `terraform apply` grants the Dataform service account BigQuery User (for `bigquery.jobs.list`), which lets a failed run be closed right away; without it, a failed run is closed after `stale_run_timeout_minutes`. If a run is stuck open today, the first run of this version closes it once it is older than that timeout (or close it by hand with the `UPDATE` in the halt message). Queries that treat `process_end_time IS NOT NULL` as success should use `process_status = 'SUCCEEDED'`.
8. **Validation:** `terraform plan` now rejects placeholder values left from the templates, an `environment` longer than 8 characters or not lowercase, and an `instance_id` with characters other than a-z, 0-9 and `_` (at most 12). Fix the tfvars if the plan reports one.
9. **External IAM:** the billing export grant moves to `google_project_iam_member.dataform_source_billing_read[0]` (a `moved` block; the plan shows a move, not a destroy). Set `manage_external_iam = false` only if an administrator manages that grant.
10. **`instance_id`:** if your tfvars doesn't set it, add `instance_id = "np"` (the old default) to keep your resource names. Otherwise `terraform plan` stops with "No value for required variable".
11. **Recommender export:** nothing to do. `create_recommender_export` defaults to `false`, and blank `recommendations_*` values still fall back to the billing export's project and dataset unless it's `true`.
