# Terraform variables (generated)

Generated from `terraform/variables.tf` by `tools/gen_variable_reference.py`. Don't edit this file by hand: after changing variables, run `python3 tools/gen_variable_reference.py` from the repository root (`--check` reports drift).

Defaults are the Terraform defaults; an environment `.tfvars` file may override them. A variable marked **required** has no default and must be set in the `.tfvars` file.

**40 variables.** Required: `project_id`, `environment`, `instance_id`, `raw_billing_project_id`, `raw_billing_dataset_name`, `raw_billing_table_name`.

## DATAFORM CORE VARIABLES WITH DEFAULTS

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `project_id` | `string` | **required** | The target GCP Project ID where Dataform is provisioned | validated |
| `environment` | `string` | **required** | The environment suffix (e.g., np for non-prod, pd for prod) | validated |
| `instance_id` | `string` | **required** | Required. Suffix that keeps pipeline instances apart, one per billing export: dataset ccm_toolkit_<instance_id>, service account gsvc-ccm-toolkit-<instance_id> and so on. Use "" when there's one billing export. It used to default to "np": a deployment that never set it must now set instance_id = "np" to keep its resource names. | validated |
| `region` | `string` | `"us-central1"` | The primary region for Dataform repository | validated |
| `location` | `string` | `"US"` | The location for the BigQuery billing dataset. Must be the same location as the billing export dataset. | validated |
| `deletion_protection` | `bool` | `true` | Enable/Disable deletion protection for BigQuery datasets |  |
| `enable_dataform_repo` | `bool` | `true` | Conditional flag to enable/disable the creation of the GCP Dataform Repository |  |
| `time_zone` | `string` | `"America/Los_Angeles"` | Customer time zone (IANA name): the ONE time-zone setting. Used for the Dataform schedules and for usage dates in the pipeline tables (written to workflow_settings.yaml as billing_source_timezone). Changing it on an existing deployment requires a full refresh. | validated |
| `dataform_release_cron_schedule` | `string` | `"45 2 * * *"` | Cron (in var.time_zone) for compiling the Dataform release config from Git. Must run before dataform_workflow_cron_schedule. Set to null to turn off scheduled compilation (for example when runs are triggered from CI/CD or BigQuery Data Transfer Service). | nullable, validated |
| `dataform_workflow_cron_schedule` | `string` | `"0 3 * * *"` | Cron (in var.time_zone) for the daily CCM pipeline run. Set to null to turn off scheduling (for example when runs are triggered from CI/CD or BigQuery Data Transfer Service); the pipeline then only runs when invoked. If the anomaly alerting toolkit is deployed, schedule its daily alert trigger after this run finishes. | nullable, validated |
| `post_pipeline_procedures` | `list(string)` | `[]` | Optional list of fully-qualified BigQuery procedures (project.dataset.procedure, no arguments) to CALL, in order, as soon as the pipeline finishes. Empty = nothing runs. The Dataform service account needs permission to run them. | validated |
| `stale_run_timeout_minutes` | `number` | `360` | Run lock: a run left open in the billing_process log (failed or cancelled without closing it) is closed as FAILED by the next run as soon as its Dataform run has stopped, using BigQuery job history. When job history can't be read, it is closed once it is older than this many minutes. Keep it above your longest full-refresh run. | validated |
| `default_start_date` | `string` | `"2024-08-01"` | Earliest usage date (YYYY-MM-DD) that a full refresh loads (workflow_settings.yaml: default_start_date). Use at least 13 months of history so forecasts and anomaly models can see yearly seasonality; 24 months is recommended if your billing export goes back that far. An earlier date means a larger (more expensive) full refresh: dry-run 01_get_billing_data first. | validated |
| `raw_billing_project_id` | `string` | **required** | The external GCP Project ID where the raw billing export table is hosted (needed to grant Dataform read access) | validated |
| `raw_billing_dataset_name` | `string` | **required** | The external BigQuery dataset name containing raw billing exports (used for compilation overrides) | validated |
| `raw_billing_table_name` | `string` | **required** | The external BigQuery table name containing raw billing exports (used for compilation overrides) | validated |
| `manage_external_iam` | `bool` | `true` | Grant the pipeline service account BigQuery Data Viewer on raw_billing_project_id (a project outside project_id). Set to false when an administrator grants it instead (roles/bigquery.dataViewer on the billing export dataset or project), for example when the deployer can't change IAM on the billing project. |  |
| `recommendations_table_name` | `string` | `"recommendations_export"` | The external BigQuery table name containing recommendations exports |  |
| `recommendations_project_id` | `string` | `""` | Project hosting the Recommender BigQuery export. Leave blank to use raw_billing_project_id, or the export this deployment creates (create_recommender_export). The Dataform service account needs BigQuery Data Viewer on this dataset. |  |
| `recommendations_dataset_name` | `string` | `""` | Dataset hosting the Recommender BigQuery export. Leave blank to use raw_billing_dataset_name, or recommender_export_dataset when create_recommender_export = true. |  |
| `recommendations_owner_mapping_table` | `string` | `""` | Optional fully-qualified table (project.dataset.table) with columns project_id, owner_email, department_name used to assign recommendation owners (e.g. the anomaly alerting toolkit's project_owner_mapping). Leave blank to skip owner enrichment. |  |
| `raw_azure_table_name` | `string` | `"azure_costs"` | The external BigQuery table name containing raw Azure billing exports |  |
| `raw_azure_dataset` | `string` | `"azure_billing"` | The external BigQuery dataset name containing raw Azure billing exports |  |
| `azure_advisor_table_name` | `string` | `"azure_advisor"` | The external BigQuery table name containing Azure Advisor exports |  |
| `enable_recommendations` | `bool` | `false` | Optional: build the recommendation tables and views from the Recommender BigQuery export. Off by default; nothing else in the pipeline depends on it. Set to true only once the export has data (recommendations_table_name / recommendations_project_id / recommendations_dataset_name, or the export from create_recommender_export, whose first data arrives about 2 days after it's created). |  |
| `enable_azure` | `bool` | `false` | Flag to enable or disable processing of Azure costs |  |

## RECOMMENDER EXPORT (OPTIONAL)

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `create_recommender_export` | `bool` | `false` | Create the organization's Recommender export to BigQuery (terraform/recommender_export.tf): a dataset, a service account and a daily BigQuery Data Transfer Service transfer in recommender_export_project_id. Only when the deploy skill's check_exports.py finds no export to reuse: a second export duplicates the data. The first data arrives about 2 days after the transfer is created, with no earlier history, so keep enable_recommendations = false until then. With recommendations_project_id and recommendations_dataset_name blank, the pipeline reads this export. |  |
| `organization_id` | `string` | `""` | Numeric ID of the organization whose recommendations and insights the export covers. Required when create_recommender_export = true (check_exports.py prints it). | validated |
| `recommender_export_project_id` | `string` | `""` | Project for the Recommender export's dataset, transfer and service account. Blank = project_id. | validated |
| `recommender_export_dataset` | `string` | `"recommender_export"` | Dataset the export writes to (recommendations_export, insights_export). Terraform creates it, and the apply fails if it already exists: never point a second transfer at an existing export. | validated |
| `recommender_export_location` | `string` | `""` | BigQuery location of the export's dataset and transfer. Blank = location, which it must equal: the pipeline joins the export with its own tables. |  |
| `manage_org_iam` | `bool` | `false` | Let Terraform grant the Recommender export's service account its organization-level roles: Recommender Exporter, and with recommender_export_negotiated_prices a one-permission custom role (billing.resourceCosts.get) plus Billing Account Viewer on recommender_export_billing_account_id. Needs a deployer who can change organization (and billing account) IAM. When false, an administrator runs the commands in the recommender_export_admin_commands output; until then the export's runs fail. |  |
| `recommender_export_negotiated_prices` | `bool` | `false` | Report Recommender savings at your negotiated prices instead of list prices. The export's service account then also needs billing.resourceCosts.get on the projects (a custom organization role) and Billing Account Viewer on recommender_export_billing_account_id. |  |
| `recommender_export_billing_account_id` | `string` | `""` | Billing account (XXXXXX-XXXXXX-XXXXXX) whose negotiated prices the export uses. Required when recommender_export_negotiated_prices = true. | validated |

## DATAFORM GIT REMOTE MIRROR VARS

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `dataform_git_remote_url` | `string` | `""` | The Git remote repository URL (e.g., git@github.com:org/repo.git). Required when enable_dataform_repo is true. | validated |
| `dataform_git_default_branch` | `string` | `"main"` | The target branch for the Git remote repository mirror |  |
| `dataform_git_host_public_key` | `string` | `""` | The public SSH host key string for your Git provider to prevent man-in-the-middle attacks. |  |
| `dataform_workspace_name` | `string` | `"ccm-toolkit-main"` | The developer workspace branch name to provision natively in the Dataform repository |  |

## SENSITIVE/CREDENTIAL VARIABLES

| Variable | Type | Default | Description | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `GIT_DATAFORM_SSH_PRIVATE_KEY` | `string` | `""` | Unused: Terraform generates the Dataform deploy key. Kept so older tfvars files still load; leave unset. | sensitive |
| `REPO_PUBLIC_SSH_KEY` | `string` | `""` | Unused: Terraform generates the Dataform deploy key. Kept so older tfvars files still load; leave unset. | sensitive |
