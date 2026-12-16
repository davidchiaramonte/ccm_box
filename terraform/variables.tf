#########################################
# DATAFORM CORE VARIABLES WITH DEFAULTS  #
#########################################

variable "project_id" {
  description = "The target GCP Project ID where Dataform is provisioned"
  type        = string
}

variable "environment" {
  description = "The environment suffix (e.g., np for non-prod, pd for prod)"
  type        = string
}

variable "instance_id" {
  description = "The unique identifier for this pipeline instance. It will be used as the suffix for the BigQuery dataset (ccm_toolkit_<instance_id>) and other resources to ensure uniqueness."
  type        = string
  default     = "np"
}

variable "region" {
  description = "The primary region for Dataform repository"
  type        = string
  default     = "us-central1"
}

variable "location" {
  description = "The location for the BigQuery billing dataset"
  type        = string
  default     = "US"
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
}

variable "dataform_release_cron_schedule" {
  description = "Cron (in var.time_zone) for compiling the Dataform release config from Git. Must run before dataform_workflow_cron_schedule. Set to null to turn off scheduled compilation (for example when runs are triggered from CI/CD or BigQuery Data Transfer Service)."
  type        = string
  default     = "45 2 * * *" # 02:45 local, 15 minutes before the pipeline run
  nullable    = true
}

variable "dataform_workflow_cron_schedule" {
  description = "Cron (in var.time_zone) for the daily CCM pipeline run. Set to null to turn off scheduling (for example when runs are triggered from CI/CD or BigQuery Data Transfer Service); the pipeline then only runs when invoked. If the anomaly alerting toolkit is deployed, schedule its daily alert trigger after this run finishes."
  type        = string
  default     = "0 3 * * *" # 03:00 local. Billing export partitions are final by then (they settle 1-3 hours after midnight UTC) for time zones in the Americas.
  nullable    = true
}

variable "post_pipeline_procedures" {
  description = "Optional list of fully-qualified BigQuery procedures (project.dataset.procedure, no arguments) to CALL, in order, as soon as the pipeline finishes. Empty = nothing runs. The Dataform service account needs permission to run them."
  type        = list(string)
  default     = []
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
}

variable "raw_billing_dataset_name" {
  description = "The external BigQuery dataset name containing raw billing exports (used for compilation overrides)"
  type        = string
}

variable "raw_billing_table_name" {
  description = "The external BigQuery table name containing raw billing exports (used for compilation overrides)"
  type        = string
}

variable "recommendations_table_name" {
  description = "The external BigQuery table name containing recommendations exports"
  type        = string
  default     = "recommendations_export"
}

variable "recommendations_project_id" {
  description = "Project hosting the Recommender BigQuery export. Leave blank to use raw_billing_project_id. The Dataform service account needs BigQuery Data Viewer on this dataset."
  type        = string
  default     = ""
}

variable "recommendations_dataset_name" {
  description = "Dataset hosting the Recommender BigQuery export. Leave blank to use raw_billing_dataset_name."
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
  description = "Optional: build the recommendation tables and views from the Recommender BigQuery export. Off by default; nothing else in the pipeline depends on it. Set to true only if the export is set up (see recommendations_table_name / recommendations_project_id / recommendations_dataset_name)."
  type        = bool
  default     = false
}

variable "enable_azure" {
  description = "Flag to enable or disable processing of Azure costs"
  type        = bool
  default     = false
}

#####################################
# DATAFORM GIT REMOTE MIRROR VARS   #
#####################################

variable "dataform_git_remote_url" {
  description = "The Git remote repository URL (e.g., git@github.com:org/repo.git). Required when enable_dataform_repo is true."
  type        = string
  default     = "" 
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
  description = "Optional: Github/Git private SSH key for Dataform remote repository (Sensitive)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "REPO_PUBLIC_SSH_KEY" {
  description = "Optional: Public SSH Key associated with the Git remote repository (Sensitive)"
  type        = string
  default     = ""
  sensitive   = true
}
