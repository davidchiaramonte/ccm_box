# Overview
> **Deploying with an AI coding agent** (Claude Code, Antigravity, Gemini CLI, Codex, Cursor)? Point it at [`AGENTS.md`](AGENTS.md). The skills in `.agents/skills/` run read-only preflight checks, write a deployment summary and show the Terraform plan, and stop for your approval before changing anything.

A SQL-based data engineering pipeline sourcing GCP Billing and Recommendations export table(s) in BigQuery to produce reporting-friendly summary tables from one or more billing accounts. Can be orchestrated 100% with Dataform scheduled Workflow/Release configurations, or call Dataform API to execute compilation and invocation via Composer/airflow, Cloud Run, Workflows, etc.

Output tables are designed to improve the analytics experience by reducing query costs and speeding up slow analysis, unlocking many queries unattainable by accounts with high activity. Also includes optional add-ons of anomaly detection with BQML, cloud run function to orchestrate alerting of anomalies to slack, email, etc with AI generated next steps, plus a suite of Looker Studio report templates. Core deployment in any FinOps related PSO project, but also useful outside the context of PSO.

This repository contains both the Dataform SQLX pipeline code and the Terraform module required to provision the Dataform environment in your GCP project.

# Goals
- No expensive matching rows/UPDATE operations. Always prune partitions. NO full table scans!
- Maintain a "report-friendly" GCP billing export, separate from the raw billing export
  - A similar schema to the raw export, but repartitioned and a generated PK
  - Perform insert-only operations from raw gcp billing export table as partitioned are available
- Process the minimum amount of usage_start_dates (partition column) when building the daily aggregate (reporting table)
  - Track the distinct usage_start_date values in raw PARTITIONDATES processed for each incremental run
  - Update daily aggregate table by deleting the incomplete/latest partition along with any that include usage_start_dates in the past. (Billing corrections, credits, etc.), then inserting the new updated partitions.

For more detailed design information, see the Pipeline and Dataform design docs.

# Implementation
Two pathways, with or without using Terraform

## Prerequisites

1.  **GCP Project**: A GCP project where you want to transform your billing data.
2.  **GCP Billing Export**: Access to a raw billing export table (standard or detailed) in BigQuery (can be in the same project or a different one). Not sure where it is, or whether it's still live? `python3 .agents/skills/ccm-core-deploy/scripts/check_exports.py --project <your project>` finds the billing and Recommender exports (organization-wide with Cloud Asset Viewer) and reports which are live. It's read-only.
3.  **Git Provider**: A public or private Git repository (e.g., GitHub, GitLab) hosting your clone/fork of this `ccm-toolkit` repository.
4.  **Permissions**: Your deployment user must have Owner or Editor access to the target GCP project to perform manual actions or to run Terraform.

## Implementation (without Terraform)

Two parts. First, getting this solution code into your dataform. Second, making it work for your project.
### Installing in Dataform
1. Clone or fork this repository to an online git service that you own (e.g. a new repository in your company's github org or a gitlab already networked to your GCP project). This will become the remote repository backing up your updates to this solution. If this is not possible, the instructions below will not apply (i.e. don't just make a local clone).
1. [Open Dataform](https://console.cloud.google.com/bigquery/dataform) and create a new repository. Use the default service account and select any region.
1. Grant the permission required when prompted.
1. Don't create a workspace yet - instead, go to Settings and "Connect with git"
1. Choose the SSH option, and paste the ssh address of your online repository, e.g. `git@github.com:your_org_name_here/cloud-cost-management-toolkit.git`
1. Set the branch with which Dataform will synchronize, e.g. main. The clone in dataform will have multiple branches (called workspaces), but all merges to the remote will occur in this one branch.
1. Configure the deploy key for your remote repository. This will first require generating a ssh public-private key pair either with [these generic instructions](https://pagely.com/quickstart/firehose/ssh/mac/generating-key-pairs/#:~:text=So%20you%20need%20to%20generate,new%20public%20key%20to%20Atomic.) or [this has some extra steps for each git provider](https://docs.cloud.google.com/dataform/docs/connect-repository?_gl=1*yjwu1r*_ga*NTE4ODkxOTgwLjE3NDcyNTE4NDU.*_ga_WH2QY8WWF5*czE3Njc4OTUxNzkkbzg1JGcxJHQxNzY3ODk3MDU0JGo0MyRsMCRoMA..#github) - note that there are some unnecessary next steps after key generation in these instructions.
1. Upload the private key to [Secret Manager](https://console.cloud.google.com/security/secret-manager) and select it as the Secret. You'll also need to grant the "Secret Accessor" role to the Dataform service account (or, if you used a SA other than default in step 1, athorize that SA) either in the "Permissions" tab of the secret itself, or directly in [IAM](https://console.cloud.google.com/iam-admin/iam)
1. Upload the public ssh key to the online repository as a deploy key. Be sure to enable write access.
1. For the "SSH public host key value" use the correct key for your online remote. For github, one option that works well is `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl` (see [github doc](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints)). Note, do not include "github.com" in this value

You should now be successfully connected to the remote, and all code will be copied to your project's dataform!

Next, create a seperate workspace for each collaborating developer. As other users push code from their workspace to the remote, your workspace will prompt you to pull those updates. 
- Each developer will need BigQuery Job User and Data Editor roles on the project
- Note these workspaces are local to dataform and will not have a copy in the remote. This seems to work fine in most cases. To interact with multiple remote branches, more than one dataform repository is needed and will duplicate the pipeline which is not desireable.

### Configuring for your project
These instructions assume your organization is already [exporting its billing data to BigQuery](https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery).
1. Rename template to workflow_settings.yaml in root directory.
1. Edit workflow_settings.yaml:
   1. Add a default (target) BigQuery project/dataset for Dataform's output tables and views
   1. Configure raw_billing_dataset, raw_billing_project and raw_billing_table_name with the location of your GCP billing export table setup via https://cloud.google.com/billing/docs/how-to/export-data-bigquery
1. Check the compiled version of full refresh for step 01_get_billing_data to estimate the cost of an initial load via dry run
   1. Adjust default_start_date in workflow_settings.yaml as needed (with Terraform: the `default_start_date` variable), it will be used for full refreshes. Use at least 13 months of history so forecasts and anomaly models can see yearly seasonality; 24 months is recommended if your export goes back that far.
1. Check the default definition of "net cost" in the [03_reporting_view.sqlx](definitions/output/03_reporting_view.sqlx) file: cost plus all credits except promotions, excluding invoice-level rows such as tax. All downstream use of net cost will leverage this definition. Alter it to conform to your organization's desire.
1. Update [03_build_labels.sqlx](definitions/output/03_build_labels.sqlx) to pivot your organization's label keys. This is done by changing the existing "WHERE" clause references to match your label keys. Add additional select clause references with the same format to pivot as many label keys as necessary. Do the same in the project labels and tags. System labels ought to be generic across GCP and can likely remain unchanged.
1. [Gmerril to revise this] Do something with the init tag

[Optional] If your organization has also enabled the [Recommendations Export](https://docs.cloud.google.com/recommender/docs/bq-export/export-recommendations-to-bq), then complete these additional steps.

Recommendations are **off by default** and nothing else in the pipeline depends on them. They stay off unless `enable_recommendations` is exactly `"true"`, so a missing setting means off.

1. In `workflow_settings.yaml`, uncomment the "Optional: Recommender export" block and set `recommendations_table_name` to your Recommendations export table (set up via https://cloud.google.com/recommender/docs/bq-export/export-recommendations-to-bq). With Terraform, set `enable_recommendations = true` and `recommendations_table_name` in your `.tfvars` file instead.
1. If the export lives somewhere other than the billing export's project/dataset, set `recommendations_project` / `recommendations_dataset` (Terraform: `recommendations_project_id` / `recommendations_dataset_name`). Blank values fall back to `raw_billing_project` / `raw_billing_dataset`. The Dataform service account needs BigQuery Data Viewer on that dataset.
1. Optionally set `recommendations_owner_mapping_table` (Terraform: same name) to a fully-qualified table with `project_id`, `owner_email`, `department_name` columns (for example, the anomaly alerting toolkit's `project_owner_mapping`) to attribute recommendations to owners.

**No Recommender export yet?** With Terraform, `create_recommender_export = true` creates one (`terraform/recommender_export.tf`): a dataset, a service account and a daily BigQuery Data Transfer Service transfer covering `organization_id`. Create one only when `check_exports.py` finds none to reuse; one per organization is enough. The service account needs Recommender Exporter on the organization: Terraform grants it with `manage_org_iam = true`, or an organization admin runs the commands in the `recommender_export_admin_commands` output. The first data arrives about 2 days later, with no earlier history, so leave `enable_recommendations = false` until `recommendations_export` has data, then switch it on. The `ccm-core-deploy` agent skill walks through all of it.

When enabled, the pipeline builds:

| Object | Purpose |
| :--- | :--- |
| `gcp_billing_recommendations` | Latest export snapshot, de-duplicated and flattened: parsed project/resource, friendly `service` and `recommendation_type`, action text and link, and `estimated_monthly_savings` (Google's projected savings normalized to a 30-day month). Includes all states. |
| `vw_active_recommendations` | `ACTIVE` recommendations only, with `project_id` resolved from billing data and optional owner/department. Shared foundation for reporting, digests, and alert enrichment. |
| `vw_recommendation_savings_vs_spend` | Per project/owner: active recommendation count, estimated monthly savings, trailing 30-day net spend, % of spend addressable, savings rank, and the top 5 recommendations. |

### Scheduling
By default, Terraform schedules a daily Git compile at 02:45 (`dataform_release_cron_schedule`) and a daily pipeline run at 03:00 (`dataform_workflow_cron_schedule`), both in `time_zone`.

**To change or turn off the schedule**, edit the "Scheduling & time zone" block in your environment `.tfvars` file and run `terraform apply`. It's one contiguous block in one file:
- To change the time, edit the cron values.
- To turn scheduling off (for example if you trigger runs from CI/CD, a deployment pipeline, or BigQuery Data Transfer Service), set both cron values to `null`. The pipeline then only runs when invoked.

**Running other actions after the pipeline:** set `post_pipeline_procedures` (Terraform list, or a comma-separated string in `workflow_settings.yaml`) to BigQuery procedures, as `project.dataset.procedure` with no arguments. They are CALLed in order as soon as the pipeline finishes, whatever triggered the run, so downstream jobs don't depend on fragile schedule timing. Blank means nothing runs. The Dataform service account needs permission to run each procedure. The core load is independent: it succeeds or fails on its own, and a failing procedure never counts as a failure of the data load. Each procedure is tried even if an earlier one fails, and the outcome (`<procedure>: OK` or `<procedure>: FAILED (<error>)`) is appended to the run's `process_msg` in `billing_process`. The `99_post_pipeline_hooks` action and the run still complete successfully, so check `process_msg` (or alert on `FAILED` in it) to catch failed triggers.

**Run log and failed runs:** each run writes one row to `billing_process`, with `process_status` `RUNNING`, then `SUCCEEDED` or `FAILED` (`failed_step` and `process_msg` say where and why). A run halts while another one is in progress (`process_end_time IS NULL`). If a run fails or is cancelled without closing its row, the next run closes it as `FAILED`: right away once its Dataform run has stopped, using BigQuery job history (the Dataform service account needs `bigquery.jobs.list`, for example BigQuery User, which Terraform grants), or after `stale_run_timeout_minutes` (default 360) otherwise. The next successful run then reloads everything after the last successful run, so a failure leaves no gaps or duplicates. To close a stuck run by hand, run the `UPDATE` shown in the halt message.

**Time zone:** there is one time-zone setting. With Terraform it's `time_zone`, which drives both the schedules and usage dates (it's written to `workflow_settings.yaml` as `billing_source_timezone`). Without Terraform, `billing_source_timezone` in `workflow_settings.yaml` is the single place the pipeline reads it. Changing it on an existing deployment requires a full refresh.

### Examples
[SQL Queries/Example - Metadata Enrichment](SQL%20Queries/Example%20-%20Metadata%20Enrichment/README.md) is a plain BigQuery SQL example for enriching CCM data with FinOps planning metadata: ownership hierarchy, unit normalization, unit prices, and versioned forecasts. Read the caveats in its README before relying on results.

[SQL Queries/Example - Cost Optimization Views](SQL%20Queries/Example%20-%20Cost%20Optimization%20Views/README.md) is a BigQuery-only set of views that turns the billing exports and the Recommender export into cost optimization findings (networking, Compute Engine, commitments, Bigtable, GKE, Cloud Storage, Cloud Logging, Pub/Sub, Spanner and Dataflow), plus an hourly network spike drill-down and one audit query per tab of a results workbook. Nothing to deploy; read its README for the inputs, the cost notes and what to confirm.


## Implementation (with Terraform)

### Phase 1: Infrastructure Provisioning (Terraform)

We use Terraform to provision the Dataform repository, the required Service Account, and the BigQuery dataset where the output tables will be created.

#### Step 1: Configure Terraform Variables
1.  Navigate to the `terraform/` directory.
2.  Copy the environment template to create your active `.tfvars` file:
    ```bash
    cp environments/nonprod.tfvars.template environments/np.tfvars
    ```
3.  Configure the variables inside `environments/np.tfvars`:
    ```hcl
    project_id             = "your-gcp-project-id"
    environment            = "np" # np for non-prod, pd for prod
    instance_id            = "" # leave blank if only handling one billing account/export
    region                 = "us-central1"
    location               = "US"
    raw_billing_project_id = "your-raw-billing-project-id"
    raw_billing_dataset_name = "your_raw_billing_dataset"
    raw_billing_table_name   = "gcp_billing_export_v1_XXXXXX_XXXXXX_XXXXXX"

    # Scheduling & time zone (set both cron values to null to turn scheduling off; see "Scheduling")
    time_zone                       = "America/Los_Angeles"
    dataform_release_cron_schedule  = "45 2 * * *"
    dataform_workflow_cron_schedule = "0 3 * * *"

    # Git Integration
    dataform_git_remote_url     = "git@github.com:your-org/ccm-toolkit.git"
    ```

#### Step 2: Plan, review and apply
Plan against your environment's variables, review every change, then apply exactly that plan:
```bash
cd terraform
terraform init
terraform plan -var-file=environments/np.tfvars -out=np.tfplan
terraform apply np.tfplan
```
This will create:
*   The BigQuery dataset `ccm_toolkit` (`ccm_toolkit_<instance_id>` when `instance_id` is set, e.g., `ccm_toolkit_account1`).
*   The pipeline service account `gsvc-ccm-toolkit[-<instance_id>]` with its BigQuery roles, and BigQuery Data Viewer on the billing export project (unless `manage_external_iam = false`).
*   The Dataform repository `ccm-dataform-repository[-<instance_id>]` connected to your Git remote, with a release config (daily compile) and a workflow config (daily run).
*   An SSH key pair, with the private key in Secret Manager (`ccm-dataform-git-ssh-key[-<instance_id>]`).
*   `workflow_settings.yaml` at the repository root (a local file you push in Phase 2).
*   Optionally, with `create_recommender_export = true`, the organization's Recommender export (see "No Recommender export yet?" above).

For a shared or production deployment, keep the Terraform state in a GCS bucket (see `.agents/skills/ccm-core-deploy/references/manual-steps.md`).

### Step 3: Retrieve the Deploy Key
After a successful apply, Terraform will output the public SSH deploy key. Copy this string from your terminal:
```
dataform_git_public_deploy_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQC..."
```

---

### Phase 2: Git Integration & Dataform Configuration

Now we link GCP Dataform to your Git provider and configure the pipeline parameters.

#### Step 1: Add Deploy Key to your Git Provider (e.g., GitHub)
1.  Go to your Git repository settings (e.g., on GitHub).
2.  Navigate to **Deploy keys**.
3.  Click **Add deploy key**.
4.  Paste the SSH public key retrieved in Phase 1, Step 3.
5.  **CRITICAL**: Check **"Allow write access"** (Dataform needs write access to push workspace changes back to your branch).

#### Step 2: Configure `workflow_settings.yaml`
1. `terraform apply` writes `workflow_settings.yaml` from the tfvars. Commit it and push it to the branch Dataform compiles from (`dataform_git_default_branch`). That branch must already exist and contain the pipeline code, and each deployment that shares a repository needs its own branch:
    ```bash
    git add workflow_settings.yaml
    git commit -m "Configure Dataform workflow settings for np"
    git push origin HEAD:<dataform_git_default_branch>
    ```

---

### Phase 3: First Execution

1.  Open the **BigQuery -> Dataform** page in the Google Cloud Console.
2.  Open your repository (`ccm-dataform-repository[-<instance_id>]`).
3.  Under **Release configurations**, open `ccm_core_release_config[_<instance_id>]`, compile it, and check that there are no compilation errors.
4.  Click **Start execution** to run it (or wait for the daily schedule). The first run loads the export from `default_start_date`.
5.  Runs started from a development workspace instead write to `<dataset>_<environment>` (for example `ccm_toolkit_np`), not to the output dataset.
6.  Monitor the execution.
7.  Once completed, verify that the following tables have been successfully created and populated in your BigQuery output dataset (`ccm_toolkit[_<instance_id>]`):
    *   `usage_partitioned_billing_export`
    *   `gcp_billing_export_daily_summary`
