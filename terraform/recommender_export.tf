# ============================================================================
# OPTIONAL: RECOMMENDER EXPORT TO BIGQUERY (create_recommender_export = true)
# ============================================================================
# Creates the organization's Recommender export: the tables recommendations_export and insights_export, written
# daily by a BigQuery Data Transfer Service transfer (data source 6063d10f-0000-2c12-a706-f403045e6250).
#
# Off by default. Most organizations already have an export, and the pipeline then reads it through
# recommendations_project_id / recommendations_dataset_name. Run the deploy skill's scripts/check_exports.py
# first, and never create a second export when one exists: two transfers into one dataset overwrite each other,
# and two exports into different datasets duplicate the data. One export per organization is enough; other
# pipeline instances point recommendations_* at it. Terraform only writes to a dataset it creates: the apply
# fails if recommender_export_dataset already exists.
#
# Two phases. Create the export with enable_recommendations = false. Its first data arrives about 2 days after the
# transfer is created, with no earlier history. Once recommendations_export has a partition (the ccm-core-verify
# skill checks), set enable_recommendations = true and apply again.
#
# Identity. The transfer runs as its own service account, which needs Recommender Exporter
# (roles/recommender.exporter, one permission: recommender.resources.export) on the organization. With
# manage_org_iam = true Terraform grants it before creating the transfer. Otherwise an organization administrator
# runs the commands in the recommender_export_admin_commands output: the transfer exists from the first apply,
# its runs fail until the grant, and the next daily run after it succeeds (scripts/recommender_export.py run
# re-runs a failed day). The deploying identity needs permission to act as the service account
# (Owner and Service Account User have it).
#
# Before the first apply, the deploy skill enrolls the data source in the export project once
# (scripts/recommender_export.py enroll), which shows it in the BigQuery console. Provider 8.2+ has a resource for
# that; this repository's provider versions don't need it.

locals {
  rec_export_enabled  = var.create_recommender_export
  rec_export_project  = var.recommender_export_project_id == "" ? var.project_id : var.recommender_export_project_id
  rec_export_location = var.recommender_export_location == "" ? var.location : var.recommender_export_location
  rec_export_suffix   = var.instance_id == "" ? "" : "-${replace(var.instance_id, "_", "-")}"
  # Service account IDs are at most 30 characters: 16 + up to 13 for the instance suffix.
  rec_export_sa_id         = "gsvc-ccm-rec-exp${local.rec_export_suffix}"
  rec_export_sa_email      = "${local.rec_export_sa_id}@${local.rec_export_project}.iam.gserviceaccount.com"
  rec_export_costs_role_id = "ccmRecExportCosts${var.instance_id == "" ? "" : "_${var.instance_id}"}"
  rec_export_negotiated    = local.rec_export_enabled && var.recommender_export_negotiated_prices
}

resource "google_project_service" "rec_export_apis" {
  for_each = local.rec_export_enabled ? toset(concat(
    ["bigquerydatatransfer.googleapis.com"],
    local.rec_export_project == var.project_id ? [] : ["bigquery.googleapis.com", "iam.googleapis.com"],
  )) : toset([])
  project            = local.rec_export_project
  service            = each.value
  disable_on_destroy = false
}

resource "google_bigquery_dataset" "rec_export" {
  count                      = local.rec_export_enabled ? 1 : 0
  project                    = local.rec_export_project
  dataset_id                 = var.recommender_export_dataset
  friendly_name              = var.recommender_export_dataset
  description                = "Recommender export (recommendations_export, insights_export), written daily by BigQuery Data Transfer Service for the CCM toolkit (${var.environment})"
  location                   = local.rec_export_location
  delete_contents_on_destroy = !var.deletion_protection

  labels = {
    environment = var.environment
    component   = "recommender-export"
  }

  depends_on = [
    google_project_service.required_apis,
    google_project_service.rec_export_apis,
  ]

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9]+$", var.organization_id))
      error_message = "create_recommender_export = true needs organization_id, the numeric organization ID (check_exports.py prints it)."
    }
    precondition {
      condition     = lower(local.rec_export_location) == lower(var.location)
      error_message = "recommender_export_location must be the same as location: the pipeline joins the export with its own tables, and BigQuery can't query across locations."
    }
    precondition {
      condition     = !var.recommender_export_negotiated_prices || var.recommender_export_billing_account_id != ""
      error_message = "recommender_export_negotiated_prices = true needs recommender_export_billing_account_id (XXXXXX-XXXXXX-XXXXXX)."
    }
  }
}

resource "google_service_account" "rec_export" {
  count        = local.rec_export_enabled ? 1 : 0
  project      = local.rec_export_project
  account_id   = local.rec_export_sa_id
  display_name = "CCM Recommender export (${var.instance_id == "" ? "default" : var.instance_id})"
  description  = "Runs the organization's Recommender export to BigQuery (Data Transfer Service) for the CCM toolkit"

  depends_on = [
    google_project_service.required_apis,
    google_project_service.rec_export_apis,
  ]
}

# The transfer loads its tables with BigQuery jobs in the export project, and writes only to the export dataset.
resource "google_project_iam_member" "rec_export_job_user" {
  count   = local.rec_export_enabled ? 1 : 0
  project = local.rec_export_project
  role    = "roles/bigquery.jobUser"
  member  = google_service_account.rec_export[0].member
}

resource "google_bigquery_dataset_iam_member" "rec_export_writer" {
  count      = local.rec_export_enabled ? 1 : 0
  project    = local.rec_export_project
  dataset_id = google_bigquery_dataset.rec_export[0].dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_service_account.rec_export[0].member
}

# The pipeline's service account reads the export (it already can when the export is in project_id).
resource "google_bigquery_dataset_iam_member" "rec_export_pipeline_read" {
  count      = local.rec_export_enabled && local.rec_export_project != var.project_id ? 1 : 0
  project    = local.rec_export_project
  dataset_id = google_bigquery_dataset.rec_export[0].dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = google_service_account.dataform.member
}

# Organization level (manage_org_iam = true): read every recommendation and insight in the organization.
resource "google_organization_iam_member" "rec_export_exporter" {
  count  = local.rec_export_enabled && var.manage_org_iam ? 1 : 0
  org_id = var.organization_id
  role   = "roles/recommender.exporter"
  member = google_service_account.rec_export[0].member
}

# Optional, for savings at negotiated prices: project-level costs (only broad predefined roles hold
# billing.resourceCosts.get, so a one-permission custom role) and the billing account's spending information.
resource "google_organization_iam_custom_role" "rec_export_costs" {
  count       = local.rec_export_negotiated && var.manage_org_iam ? 1 : 0
  org_id      = var.organization_id
  role_id     = local.rec_export_costs_role_id
  title       = "CCM Recommender export: resource costs"
  description = "Only billing.resourceCosts.get, so the Recommender export reports savings at negotiated prices (CCM toolkit)"
  permissions = ["billing.resourceCosts.get"]
}

resource "google_organization_iam_member" "rec_export_costs" {
  count  = local.rec_export_negotiated && var.manage_org_iam ? 1 : 0
  org_id = var.organization_id
  role   = google_organization_iam_custom_role.rec_export_costs[0].name
  member = google_service_account.rec_export[0].member
}

resource "google_billing_account_iam_member" "rec_export_spending" {
  count              = local.rec_export_negotiated && var.manage_org_iam ? 1 : 0
  billing_account_id = var.recommender_export_billing_account_id
  role               = "roles/billing.viewer"
  member             = google_service_account.rec_export[0].member
}

# Grants take a minute or two to propagate; waiting lets the transfer's first run (right after it's created) succeed.
resource "time_sleep" "wait_for_rec_export_iam" {
  count           = local.rec_export_enabled ? 1 : 0
  create_duration = "120s"

  depends_on = [
    google_project_iam_member.rec_export_job_user,
    google_bigquery_dataset_iam_member.rec_export_writer,
    google_organization_iam_member.rec_export_exporter,
    google_organization_iam_member.rec_export_costs,
    google_billing_account_iam_member.rec_export_spending,
  ]
}

resource "google_bigquery_data_transfer_config" "rec_export" {
  count                  = local.rec_export_enabled ? 1 : 0
  project                = local.rec_export_project
  location               = local.rec_export_location
  display_name           = "CCM Recommender export (organization ${var.organization_id})"
  data_source_id         = "6063d10f-0000-2c12-a706-f403045e6250"
  destination_dataset_id = google_bigquery_dataset.rec_export[0].dataset_id
  schedule               = "every 24 hours"
  service_account_name   = google_service_account.rec_export[0].email

  params = {
    organization_id = var.organization_id
  }

  depends_on = [
    time_sleep.wait_for_rec_export_iam,
  ]
}
