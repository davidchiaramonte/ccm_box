############################################
# DATAFORM SPECIFIC IAM & SERVICE ACCOUNTS   #
############################################

# 1. Dataform Service Account
resource "google_service_account" "dataform" {
  account_id   = "gsvc-ccm-toolkit${var.instance_id == "" ? "" : "-${replace(var.instance_id, "_", "-")}"}"
  display_name = "CCM Dataform Service Account (${var.instance_id == "" ? "default" : var.instance_id})"
  description  = "Service account used by Dataform core pipeline to execute BigQuery jobs"
  project      = var.project_id
}

# 2. Project-Level IAM Roles for Dataform SA
# Grants access to run BQ jobs, read/write data, and read secrets (for Git integration)
resource "google_project_iam_member" "dataform_roles" {
  for_each = toset([
    "roles/bigquery.dataEditor",
    "roles/bigquery.jobUser",
    "roles/secretmanager.secretAccessor",
    "roles/bigquery.connectionUser",
    # bigquery.jobs.list: lets 00_init_pipeline read its own job history to close a failed run right away
    # (failed step + error message) instead of waiting for stale_run_timeout_minutes
    "roles/bigquery.user"
  ])
  project = var.project_id
  role    = each.value
  member  = google_service_account.dataform.member
}

# 3. Impersonation Roles for Dataform Service Agent
# Allows the GCP-managed Dataform agent to run operations as our custom SA
resource "google_service_account_iam_member" "dataform_agent_impersonation" {
  service_account_id = google_service_account.dataform.id
  for_each = toset([
    "roles/iam.serviceAccountTokenCreator",
    "roles/iam.serviceAccountUser"
  ])
  role = each.value
  # The service identity is service-<project number>@gcp-sa-dataform.iam.gserviceaccount.com. Referencing it
  # makes sure the agent exists before the grant, which matters in a new project.
  member = "serviceAccount:${google_project_service_identity.dataform_agent.email}"
}

# 4. External Project Data Access Permissions
# Grants Dataform SA access to read raw billing export in the source project.
# Skipped when manage_external_iam = false (an administrator grants roles/bigquery.dataViewer instead).
resource "google_project_iam_member" "dataform_source_billing_read" {
  count   = var.manage_external_iam ? 1 : 0
  project = var.raw_billing_project_id
  role    = "roles/bigquery.dataViewer"
  member  = google_service_account.dataform.member
}

moved {
  from = google_project_iam_member.dataform_source_billing_read
  to   = google_project_iam_member.dataform_source_billing_read[0]
}

# 5. IAM Propagation Wait
# Forces a 30-second pause after the service account and its grants exist (GaiID 404 races, and the
# Dataform agent's grants must have propagated before the repository and workflows use them)
resource "time_sleep" "wait_for_dataform_iam" {
  create_duration = "30s"

  depends_on = [
    google_service_account.dataform,
    google_project_iam_member.dataform_roles,
    google_service_account_iam_member.dataform_agent_impersonation,
    google_secret_manager_secret_iam_member.dataform_agent_secret_access,
  ]
}
