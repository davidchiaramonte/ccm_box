# Deployment profile: Box

> [!IMPORTANT]
> Box-specific. This file lives only in the Box fork (`ccm_box`) and must not go into the open-source toolkit. Values here are proposals: confirm each one with the user before using it, and never treat this file as approval to act.

**Start from:** `terraform/environments/box-prod.tfvars.template`. Copy it to `terraform/environments/box-prod.tfvars`; `*.tfvars` is git-ignored. Use `box-prod` as the file stem for the skills' files (`box-prod.summary.md`, `box-prod.tfplan`).

**Environment:** `pd` (production). Box's earlier testing ran in a Google sandbox, not in a Box project.

## Known values

| Setting | Box value | Source and notes |
| :--- | :--- | :--- |
| `environment` / `instance_id` | `pd` / `""` | One billing account, so the dataset is `ccm_toolkit` and the service account `gsvc-ccm-toolkit` |
| `region` / `location` | `us-central1` / `US` | The billing export dataset is in `US` (confirm with preflight) |
| `raw_billing_project_id` | `box-prod-pcloud-dwh-global` | Box's billing data warehouse project |
| `raw_billing_dataset_name` | `gcp_billing` | |
| `raw_billing_table_name` | `gcp_billing_export_v1_00CAC5_15E646_D9FCCE` | **Standard** usage cost export for billing account `00CAC5-15E646-D9FCCE`. Chosen in the calibration workbook (2026-12-16) because it's fewer bytes than the detailed export. The detailed export in the same dataset is used separately by the alerting toolkit's utilization module |
| `default_start_date` | `2024-12-01` | 24 months, agreed 2026-12-16. 13 months was Box's minimum; the export goes back to 2018-11. Dry-run the first full refresh (preflight) and tell the user the size |
| `time_zone` | `America/Los_Angeles` | |
| Schedules | compile `45 2 * * *`, run `0 3 * * *` | 02:45 and 03:00 Pacific |
| `post_pipeline_procedures` | `["<project>.anomaly_detection.sp_run_daily_alerting"]` | Daily anomaly alerts right after each run (tracker B8). Fill in the project. Until the alerting toolkit is deployed, the hook logs `FAILED` in `process_msg` without failing the run |
| `deletion_protection` | `true` | |
| `dataform_git_default_branch` / `dataform_workspace_name` | `production_release` / `production-release` | |
| `dataform_git_host_public_key` | github.com ed25519 key (in the template) | Confirm the fingerprint against GitHub's published fingerprints |

## Open items (ask; don't guess)

| Item | What's needed | Tracker |
| :--- | :--- | :--- |
| Target project | `project_id`: the Box project that hosts the toolkit (still `your-production-project-id` in the template, which Terraform rejects) | — |
| Git repository | `dataform_git_remote_url`: Box's copy of this repository (the template has a placeholder that Terraform rejects). Someone with admin rights adds the deploy key with write access | — |
| Recommender export | Box's export already exists in `box-prod-pcloud-dwh-global.gcp_billing` (`recommendations_export`, `insights_export`), written by the transfer `recommender-bq-datatransfer` (Recommender V1, daily 16:00 UTC, US). **Disabled; last refreshed 2026-08-30** (Box, 2026-12-30); Box is re-enabling it, ideally after moving it to a service account (ccm-core-troubleshoot, Exports). Don't create a second export. Keep `recommendations_project_id` / `recommendations_dataset_name` blank: they fall back to `gcp_billing`. Turn on `enable_recommendations` once `check_exports.py` shows the export live. `box-prod-dp-corteza.recommendations` holds GKE autoscaler (VPA) tables, which are something else | B2 |
| Owner mapping | Project → service budget owner (SBO) → FinOps member, from Box (2026-12-30): `box-prod-dp-corteza.gcp.gcp_projects_all` (`project_id`, `service_integration_name`) → `mapping.service_cat_v` (`integration_name`, `service_budget_owner`; also `name`, `service_class`, `jira_project_key`) → `mapping.sbo_finops_mapping` (`sbo_name`, `finops_member`). Budget owners are people's names, or "Other". `recommendations_owner_mapping_table` needs `owner_email`, so ask where emails live before pointing it at a view of this join | — |
| IAM on the billing project | Can the deployer set IAM on `box-prod-pcloud-dwh-global`? If not: `manage_external_iam = false`, and a Box admin grants `roles/bigquery.dataViewer` on dataset `gcp_billing` to `gsvc-ccm-toolkit@<project>.iam.gserviceaccount.com` before the first run | — |
| Query cost limit | Does Box want a BigQuery cost cap for the full refresh? | Q7 |
| Code version | Pull the latest `ccm_box` before deploying | B1 |

## Decisions and reasons

- **Net cost = cost + all credits except promotions.** Based on Box's credits report (402 days: all credits except promotions came to 71% of gross, and never below 63% on any day). Agreed with Box and the toolkit maintainer on 2026-12-16. See `.agents/skills/ccm-core-context/references/decisions.md`.
- **Standard export for this pipeline.** It has fewer bytes to read every day. Per-resource cost (utilization views) comes from the detailed export in the alerting toolkit.
- **24 months of history.** Enough for yearly seasonality with margin. The export has more history, but an earlier start makes every full refresh larger.
- **Daily alerts are triggered by this pipeline.** That's the post-pipeline hook, not a fixed time, so alerts go out as soon as fresh data lands. The alerting toolkit's `daily_alert_schedule` is `null` for Box.

## After this deploy

Deploy the anomaly alerting toolkit (`ccm_box_alerting`) in the **same project**. It has its own Box profile with Slack, utilization and IAM details.

## Cost optimization SQL pack values

For `SQL Queries/Example - Cost Optimization Views/` (BigQuery only, no deploy). Agreed 2026-12-30 as the short-term path while the toolkits are being stood up. Box runs it and returns the results workbook. Values from Box (2026-12-30); confirm before running.

| Placeholder | Box value | Notes |
| :--- | :--- | :--- |
| `{{PROJECT_ID}}` | Ask | The Box project that holds the pack's dataset. The runner needs BigQuery Job User there and the right to create a dataset |
| `{{DATASET}}` | `cost_optimization` | |
| `{{LOCATION}}` | `US` | Every input below is in `US` |
| `{{TIME_ZONE}}` | `America/Los_Angeles` | Same as the CCM pipeline |
| `{{STANDARD_EXPORT}}` | `box-prod-pcloud-dwh-global.gcp_billing.gcp_billing_export_v1_00CAC5_15E646_D9FCCE` | |
| `{{DETAILED_EXPORT}}` | `box-prod-pcloud-dwh-global.gcp_billing.gcp_billing_export_resource_v1_00CAC5_15E646_D9FCCE` | |
| `{{RECOMMENDER_DATASET}}` | `box-prod-pcloud-dwh-global.gcp_billing` | Transfer `recommender-bq-datatransfer` is disabled (last refresh 2026-08-30): Recommender rows read `STALE` until it's re-enabled (tracker B2) |
| `{{ENV_LABEL_KEY}}` | Ask | Project label key for the environment, if Box has one. Without a matching label, `environment` falls back to `service_class` |
| `{{PROJECTS_TABLE}}` | `box-prod-dp-corteza.gcp.gcp_projects_all` | Owner path: `project_id` → `service_integration_name` |
| `{{SERVICE_CATALOG_TABLE}}` | `box-prod-dp-corteza.mapping.service_cat_v` | `integration_name` → `service_budget_owner` |
| `{{SBO_FINOPS_TABLE}}` | `box-prod-dp-corteza.mapping.sbo_finops_mapping` | `sbo_name` → `finops_member` (names, not emails) |
| `{{BIGTABLE_METRICS_TABLE}}` | `box-prod-dp-corteza.gcp.gcp_bigtable_t` | Confirm whether `cpu_load_hottest_node_high_granularity` is a daily mean or max (BT4) |
| `{{GKE_RECO_DAILY_TABLE}}` | `box-prod-dp-corteza.recommendations.gcp_gke_autoscaler_recommendations_daily` | Per-replica VPA recommendations (Prefect flow, ~13:45 UTC). No savings until current requests are available (G7) |
| `{{LOG_DATASET}}` | None yet | Box's logging team owns this. Leave file 05's section B commented |

**Run notes for Box:**

- Materialize the per-resource cost first (file 02, optional block, steps a and b). Box's detailed export is large, and the combined view reads it many times.
- The thresholds are generic defaults (in each view's `settings` CTE). Raise the networking ones for Box's scale (N10).
- Fill the results workbook with file 15 and share it back.
