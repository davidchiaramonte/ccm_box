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

### Changed
- **Recommendations and Azure are off unless `enable_recommendations` / `enable_azure` is exactly `"true"`.** Previously a missing setting turned them on. The Terraform variable `enable_recommendations` now also defaults to `false` (it was `true`). The non-Terraform `workflow_settings_template.yaml` now has commented-out blocks to uncomment.
- One time-zone setting: the Terraform template sets `billing_source_timezone` from `time_zone` (which also drives the schedules) instead of a hard-coded `"America/Los_Angeles"`.
- Net cost is read from `vw_gcp_billing_export_daily_summary.total_net_cost` everywhere (savings view, Dev query, examples), and never re-defined.
- Incremental billing load (`01_get_billing_data.sqlx`): the high-water mark is now exclusive, the run metadata matches the loaded window, and each incremental run reloads the last export partition to pick up rows that land after midnight UTC.

### Fixed
- `project_daily_spend` no longer fails when a run processes no new dates (for example a same-day re-run).
- `gcp_billing_recommendations`: the sign of `impact_cost_nanos` now matches `impact_cost_unit`; recommendations with no target resources are no longer dropped; removed a duplicate `CASE` branch.
- `cron_schedule` was hard-coded to `null`, so Terraform deployments never ran on a schedule.
- The Azure Advisor declaration used `raw_azure_table_name` instead of `azure_advisor_table_name`.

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
6. **Net cost:** if you changed the net cost definition, retrain any model trained on `total_net_cost` (for example the alerting toolkit's ARIMA model) and fully refresh `project_daily_spend`.
