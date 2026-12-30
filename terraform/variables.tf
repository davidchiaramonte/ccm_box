#########################################
# DATAFORM CORE VARIABLES WITH DEFAULTS  #
#########################################

variable "project_id" {
  description = "The target GCP Project ID where Dataform is provisioned"
  type        = string
  validation {
    condition     = can(regex("^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id)) && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO|XXXXXX|YYYYYY", var.project_id))
    error_message = "project_id must be a real project ID (6-30 lowercase letters, digits or hyphens); it looks like a placeholder or is malformed."
  }
}

variable "environment" {
  description = "The environment suffix (e.g., np for non-prod, pd for prod)"
  type        = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,7}$", var.environment))
    error_message = "environment must be 1-8 lowercase letters or digits, starting with a letter (for example np or pd)."
  }
}

variable "instance_id" {
  description = "Required. Suffix that keeps pipeline instances apart, one per billing export: dataset ccm_toolkit_<instance_id>, service account gsvc-ccm-toolkit-<instance_id> and so on. Use \"\" when there's one billing export. It used to default to \"np\": a deployment that never set it must now set instance_id = \"np\" to keep its resource names."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9_]{0,12}$", var.instance_id))
    error_message = "instance_id must be at most 12 lowercase letters, digits or underscores (blank is allowed)."
  }
}

variable "region" {
  description = "The primary region for Dataform repository"
  type        = string
  default     = "us-central1"
  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", var.region))
    error_message = "region must be a Google Cloud region such as us-central1."
  }
}

variable "location" {
  description = "The location for the BigQuery billing dataset. Must be the same location as the billing export dataset."
  type        = string
  default     = "US"
  validation {
    condition     = can(regex("^(US|EU|[a-z]+-[a-z]+[0-9]+)$", var.location))
    error_message = "location must be US, EU or a region such as us-central1."
  }
}

variable "deletion_protection" {
  description = "Enable/Disable deletion protection for BigQuery datasets"
  type        = bool
  default     = true
}

variable "enable_dataform_repo" {
  description = "Conditional flag to enable/disable the creation of the GCP Dataform Repository"
  type        = bool
  default     = true
}

variable "time_zone" {
  description = "Customer time zone (IANA name): the ONE time-zone setting. Used for the Dataform schedules and for usage dates in the pipeline tables (written to workflow_settings.yaml as billing_source_timezone). Changing it on an existing deployment requires a full refresh."
  type        = string
  default     = "America/Los_Angeles"
  validation {
    condition     = can(regex("^(UTC|[A-Za-z]+(/[A-Za-z0-9_+-]+)+)$", var.time_zone))
    error_message = "time_zone must be an IANA time zone name such as America/Los_Angeles, or UTC."
  }
}

variable "dataform_release_cron_schedule" {
  description = "Cron (in var.time_zone) for compiling the Dataform release config from Git. Must run before dataform_workflow_cron_schedule. Set to null to turn off scheduled compilation (for example when runs are triggered from CI/CD or BigQuery Data Transfer Service)."
  type        = string
  default     = "45 2 * * *" # 02:45 local, 15 minutes before the pipeline run
  nullable    = true
  validation {
    condition     = var.dataform_release_cron_schedule == null || can(regex("^\\S+( \\S+){4}$", var.dataform_release_cron_schedule))
    error_message = "dataform_release_cron_schedule must be null or a 5-field cron expression such as \"45 2 * * *\"."
  }
}

variable "dataform_workflow_cron_schedule" {
  description = "Cron (in var.time_zone) for the daily CCM pipeline run. Set to null to turn off scheduling (for example when runs are triggered from CI/CD or BigQuery Data Transfer Service); the pipeline then only runs when invoked. If the anomaly alerting toolkit is deployed, schedule its daily alert trigger after this run finishes."
  type        = string
  default     = "0 3 * * *" # 03:00 local. Billing export partitions are final by then (they settle 1-3 hours after midnight UTC) for time zones in the Americas.
  nullable    = true
  validation {
    condition     = var.dataform_workflow_cron_schedule == null || can(regex("^\\S+( \\S+){4}$", var.dataform_workflow_cron_schedule))
    error_message = "dataform_workflow_cron_schedule must be null or a 5-field cron expression such as \"0 3 * * *\"."
  }
}

variable "post_pipeline_procedures" {
  description = "Optional list of fully-qualified BigQuery procedures (project.dataset.procedure, no arguments) to CALL, in order, as soon as the pipeline finishes. Empty = nothing runs. The Dataform service account needs permission to run them."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for p in var.post_pipeline_procedures : can(regex("^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]\\.[A-Za-z0-9_]+\\.[A-Za-z0-9_]+$", p)) && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO", p))])
    error_message = "Each post_pipeline_procedures entry must be a real project.dataset.procedure (no placeholders)."
  }
}

variable "stale_run_timeout_minutes" {
  description = "Run lock: a run left open in the billing_process log (failed or cancelled without closing it) is closed as FAILED by the next run as soon as its Dataform run has stopped, using BigQuery job history. When job history can't be read, it is closed once it is older than this many minutes. Keep it above your longest full-refresh run."
  type        = number
  default     = 360
  validation {
    condition     = var.stale_run_timeout_minutes >= 30
    error_message = "stale_run_timeout_minutes must be at least 30."
  }
}

variable "default_start_date" {
  description = "Earliest usage date (YYYY-MM-DD) that a full refresh loads (workflow_settings.yaml: default_start_date). Use at least 13 months of history so forecasts and anomaly models can see yearly seasonality; 24 months is recommended if your billing export goes back that far. An earlier date means a larger (more expensive) full refresh: dry-run 01_get_billing_data first."
  type        = string
  default     = "2024-08-01"
  validation {
    condition     = can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}$", var.default_start_date))
    error_message = "default_start_date must be a date in YYYY-MM-DD format."
  }
}

variable "raw_billing_project_id" {
  description = "The external GCP Project ID where the raw billing export table is hosted (needed to grant Dataform read access)"
  type        = string
  validation {
    condition     = can(regex("^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.raw_billing_project_id)) && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO|XXXXXX|YYYYYY", var.raw_billing_project_id))
    error_message = "raw_billing_project_id must be a real project ID; it looks like a placeholder or is malformed."
  }
}

variable "raw_billing_dataset_name" {
  description = "The external BigQuery dataset name containing raw billing exports (used for compilation overrides)"
  type        = string
  validation {
    condition     = can(regex("^[A-Za-z0-9_]+$", var.raw_billing_dataset_name)) && length(var.raw_billing_dataset_name) <= 1024 && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO", var.raw_billing_dataset_name))
    error_message = "raw_billing_dataset_name must be a real BigQuery dataset name; it looks like a placeholder or is malformed."
  }
}

variable "raw_billing_table_name" {
  description = "The external BigQuery table name containing raw billing exports (used for compilation overrides)"
  type        = string
  validation {
    condition     = length(var.raw_billing_table_name) > 0 && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO|XXXXXX|YYYYYY", var.raw_billing_table_name))
    error_message = "raw_billing_table_name must be the real export table name (for example gcp_billing_export_v1_<billing account>); it looks like a placeholder."
  }
}

variable "manage_external_iam" {
  description = "Grant the pipeline service account BigQuery Data Viewer on raw_billing_project_id (a project outside project_id). Set to false when an administrator grants it instead (roles/bigquery.dataViewer on the billing export dataset or project), for example when the deployer can't change IAM on the billing project."
  type        = bool
  default     = true
}

variable "recommendations_table_name" {
  description = "The external BigQuery table name containing recommendations exports"
  type        = string
  default     = "recommendations_export"
}

variable "recommendations_project_id" {
  description = "Project hosting the Recommender BigQuery export. Leave blank to use raw_billing_project_id, or the export this deployment creates (create_recommender_export). The Dataform service account needs BigQuery Data Viewer on this dataset."
  type        = string
  default     = ""
}

variable "recommendations_dataset_name" {
  description = "Dataset hosting the Recommender BigQuery export. Leave blank to use raw_billing_dataset_name, or recommender_export_dataset when create_recommender_export = true."
  type        = string
  default     = ""
}

variable "recommendations_owner_mapping_table" {
  description = "Optional fully-qualified table (project.dataset.table) with columns project_id, owner_email, department_name used to assign recommendation owners (e.g. the anomaly alerting toolkit's project_owner_mapping). Leave blank to skip owner enrichment."
  type        = string
  default     = ""
}

variable "raw_azure_table_name" {
  description = "The external BigQuery table name containing raw Azure billing exports"
  type        = string
  default     = "azure_costs"
}

variable "raw_azure_dataset" {
  description = "The external BigQuery dataset name containing raw Azure billing exports"
  type        = string
  default     = "azure_billing"
}

variable "azure_advisor_table_name" {
  description = "The external BigQuery table name containing Azure Advisor exports"
  type        = string
  default     = "azure_advisor"
}

variable "enable_recommendations" {
  description = "Optional: build the recommendation tables and views from the Recommender BigQuery export. Off by default; nothing else in the pipeline depends on it. Set to true only once the export has data (recommendations_table_name / recommendations_project_id / recommendations_dataset_name, or the export from create_recommender_export, whose first data arrives about 2 days after it's created)."
  type        = bool
  default     = false
}

variable "enable_azure" {
  description = "Flag to enable or disable processing of Azure costs"
  type        = bool
  default     = false
}

#########################################
# RECOMMENDER EXPORT (OPTIONAL)          #
#########################################

variable "create_recommender_export" {
  description = "Create the organization's Recommender export to BigQuery (terraform/recommender_export.tf): a dataset, a service account and a daily BigQuery Data Transfer Service transfer in recommender_export_project_id. Only when the deploy skill's check_exports.py finds no export to reuse: a second export duplicates the data. The first data arrives about 2 days after the transfer is created, with no earlier history, so keep enable_recommendations = false until then. With recommendations_project_id and recommendations_dataset_name blank, the pipeline reads this export."
  type        = bool
  default     = false
}

variable "organization_id" {
  description = "Numeric ID of the organization whose recommendations and insights the export covers. Required when create_recommender_export = true (check_exports.py prints it)."
  type        = string
  default     = ""
  validation {
    condition     = var.organization_id == "" || can(regex("^[0-9]{6,20}$", var.organization_id))
    error_message = "organization_id must be the numeric organization ID, or blank."
  }
}

variable "recommender_export_project_id" {
  description = "Project for the Recommender export's dataset, transfer and service account. Blank = project_id."
  type        = string
  default     = ""
  validation {
    condition     = var.recommender_export_project_id == "" || (can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.recommender_export_project_id)) && !can(regex("(?i:^your[-_]|change[-_]?me)|TODO", var.recommender_export_project_id)))
    error_message = "recommender_export_project_id must be blank or a real project ID."
  }
}

variable "recommender_export_dataset" {
  description = "Dataset the export writes to (recommendations_export, insights_export). Terraform creates it, and the apply fails if it already exists: never point a second transfer at an existing export."
  type        = string
  default     = "recommender_export"
  validation {
    condition     = can(regex("^[A-Za-z0-9_]+$", var.recommender_export_dataset)) && length(var.recommender_export_dataset) <= 1024
    error_message = "recommender_export_dataset must be a BigQuery dataset name (letters, digits and underscores)."
  }
}

variable "recommender_export_location" {
  description = "BigQuery location of the export's dataset and transfer. Blank = location, which it must equal: the pipeline joins the export with its own tables."
  type        = string
  default     = ""
}

variable "manage_org_iam" {
  description = "Let Terraform grant the Recommender export's service account its organization-level roles: Recommender Exporter, and with recommender_export_negotiated_prices a one-permission custom role (billing.resourceCosts.get) plus Billing Account Viewer on recommender_export_billing_account_id. Needs a deployer who can change organization (and billing account) IAM. When false, an administrator runs the commands in the recommender_export_admin_commands output; until then the export's runs fail."
  type        = bool
  default     = false
}

variable "recommender_export_negotiated_prices" {
  description = "Report Recommender savings at your negotiated prices instead of list prices. The export's service account then also needs billing.resourceCosts.get on the projects (a custom organization role) and Billing Account Viewer on recommender_export_billing_account_id."
  type        = bool
  default     = false
}

variable "recommender_export_billing_account_id" {
  description = "Billing account (XXXXXX-XXXXXX-XXXXXX) whose negotiated prices the export uses. Required when recommender_export_negotiated_prices = true."
  type        = string
  default     = ""
  validation {
    condition     = var.recommender_export_billing_account_id == "" || can(regex("^[0-9A-F]{6}-[0-9A-F]{6}-[0-9A-F]{6}$", var.recommender_export_billing_account_id))
    error_message = "recommender_export_billing_account_id must look like 012345-6789AB-CDEF01, or be blank."
  }
}

#####################################
# DATAFORM GIT REMOTE MIRROR VARS   #
#####################################

variable "dataform_git_remote_url" {
  description = "The Git remote repository URL (e.g., git@github.com:org/repo.git). Required when enable_dataform_repo is true."
  type        = string
  default     = ""
  validation {
    condition     = !can(regex("(?i:your-org|change[-_]?me)|TODO", var.dataform_git_remote_url))
    error_message = "dataform_git_remote_url looks like a placeholder; set the SSH URL of your repository."
  }
}

variable "dataform_git_default_branch" {
  description = "The target branch for the Git remote repository mirror"
  type        = string
  default     = "main"
}

variable "dataform_git_host_public_key" {
  description = "The public SSH host key string for your Git provider to prevent man-in-the-middle attacks."
  type        = string
  default     = ""
}

variable "dataform_workspace_name" {
  description = "The developer workspace branch name to provision natively in the Dataform repository"
  type        = string
  default     = "ccm-toolkit-main"
}

################################
# SENSITIVE/CREDENTIAL VARIABLES #
################################

variable "GIT_DATAFORM_SSH_PRIVATE_KEY" {
  description = "Unused: Terraform generates the Dataform deploy key. Kept so older tfvars files still load; leave unset."
  type        = string
  default     = ""
  sensitive   = true
}

variable "REPO_PUBLIC_SSH_KEY" {
  description = "Unused: Terraform generates the Dataform deploy key. Kept so older tfvars files still load; leave unset."
  type        = string
  default     = ""
  sensitive   = true
}
