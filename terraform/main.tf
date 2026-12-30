terraform {
  required_version = ">= 1.3.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 4.0.0"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = ">= 4.0.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = ">= 3.0.0"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.8.0"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.0.0"
    }
  }
}

#################################
# BIGQUERY DATASET CREATION      #
#################################

# Provisions the dataset where Dataform will write its output summaries/tables.
# Owned by this module to ensure standalone deployability.
resource "google_bigquery_dataset" "gcp_billing" {
  dataset_id                  = local.gcp_billing_dataset_id
  friendly_name               = local.gcp_billing_dataset_id
  description                 = "Dataset holding open-source Dataform pipeline outputs (${var.environment})"
  location                    = var.location
  project                     = var.project_id
  delete_contents_on_destroy = !var.deletion_protection

  labels = {
    environment = var.environment
    component   = "bigquery"
  }
}

#################################################
# AUTOMATED WORKFLOW SETTINGS GENERATION        #
#################################################

# Generates workflow_settings.yaml dynamically to avoid duplication of variables.
resource "null_resource" "workflow_settings" {
  triggers = {
    content = templatefile("${path.module}/templates/workflow_settings.yaml.tpl", {
      project_id                 = var.project_id
      dataset_id                 = local.gcp_billing_dataset_id
      location                   = var.location
      raw_billing_project        = var.raw_billing_project_id
      raw_billing_dataset        = var.raw_billing_dataset_name
      raw_billing_table_name     = var.raw_billing_table_name
      recommendations_table_name = var.recommendations_table_name
      # Blank recommendations_* = the export this deployment creates (create_recommender_export), else the billing export's dataset
      recommendations_project    = var.recommendations_project_id != "" ? var.recommendations_project_id : (var.create_recommender_export ? local.rec_export_project : var.raw_billing_project_id)
      recommendations_dataset    = var.recommendations_dataset_name != "" ? var.recommendations_dataset_name : (var.create_recommender_export ? var.recommender_export_dataset : var.raw_billing_dataset_name)
      recommendations_owner_mapping_table = var.recommendations_owner_mapping_table
      raw_azure_table_name       = var.raw_azure_table_name
      raw_azure_dataset          = var.raw_azure_dataset
      azure_advisor_table_name   = var.azure_advisor_table_name
      enable_recommendations     = var.enable_recommendations
      enable_azure               = var.enable_azure
      billing_source_timezone    = var.time_zone # one time-zone setting for schedules and usage dates
      post_pipeline_procedures   = join(",", var.post_pipeline_procedures)
      stale_run_timeout_minutes  = var.stale_run_timeout_minutes
      default_start_date         = var.default_start_date
    })
  }

  provisioner "local-exec" {
    command = "cat <<'EOF' > ${path.module}/../workflow_settings.yaml\n${self.triggers.content}\nEOF"
  }
}

#################################
# DATAFORM REPOSITORY CALL      #
#################################

module "dataform_oss" {
  source = "./modules/gcp_dataform_oss"
  
  count  = var.enable_dataform_repo ? 1 : 0

  project_id              = var.project_id
  region                  = var.region
  repository_name         = "ccm-dataform-repository${var.instance_id == "" ? "" : "-${replace(var.instance_id, "_", "-")}"}"
  repository_display_name = "CCM Dataform Core Repository (${var.instance_id == "" ? "default" : var.instance_id})"
  dataform_service_account_email   = local.dataform_sa_email

  # Git Integration SSH Parameters
  git_remote_url     = var.dataform_git_remote_url
  git_default_branch = var.dataform_git_default_branch
  
  # Binds directly to our Secret Manager version resource below
  git_ssh_secret_version_id = var.enable_dataform_repo ? google_secret_manager_secret_version.git_ssh_key_version[0].id : ""
  git_host_public_key       = var.dataform_git_host_public_key

  release_configs  = local.dataform_release_configs
  workflow_configs = local.dataform_workflow_configs

  # Dynamic Workspace Compilation Overrides: Automatically segregates local development branches
  workspace_compilation_overrides = {
    default_database = var.project_id
    schema_suffix    = var.environment
  }

  # Enforce dynamic wait to ensure SA propagation is complete
  depends_on = [
    time_sleep.wait_for_dataform_iam,
    google_bigquery_dataset.gcp_billing,
    google_project_service.required_apis,
  ]
}

# ============================================================================
# REQUIRED GCP APIS
# ============================================================================

resource "google_project_service" "required_apis" {
  for_each = toset([
    "secretmanager.googleapis.com",
    "dataform.googleapis.com",
    "bigquery.googleapis.com",
    "iam.googleapis.com",
  ])
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "time_sleep" "wait_for_apis" {
  create_duration = "20s"

  depends_on = [
    google_project_service.required_apis,
  ]
}

# ============================================================================
# SSH KEYPAIR & SECRET MANAGER AUTOMATION
# ============================================================================

resource "tls_private_key" "dataform_git_key" {
  count = var.enable_dataform_repo ? 1 : 0

  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "google_secret_manager_secret" "git_ssh_key" {
  count = var.enable_dataform_repo ? 1 : 0

  secret_id = "ccm-dataform-git-ssh-key${var.instance_id == "" ? "" : "-${replace(var.instance_id, "_", "-")}"}"
  project   = var.project_id

  labels = {
    environment = var.environment
    component   = "dataform"
  }

  replication {
    auto {}
  }

  depends_on = [
    time_sleep.wait_for_apis,
  ]
}

resource "google_secret_manager_secret_version" "git_ssh_key_version" {
  count = var.enable_dataform_repo ? 1 : 0

  secret      = google_secret_manager_secret.git_ssh_key[0].id
  secret_data = tls_private_key.dataform_git_key[0].private_key_openssh
}

# Enables GCP Dataform Service Agent Identity
resource "google_project_service_identity" "dataform_agent" {
  provider = google-beta
  project  = var.project_id
  service  = "dataform.googleapis.com"
}

# Grant Dataform Service Agent access to read Secret private key
resource "google_secret_manager_secret_iam_member" "dataform_agent_secret_access" {
  count = var.enable_dataform_repo ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.git_ssh_key[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_project_service_identity.dataform_agent.email}"
}

# ============================================================================
# CORE DATAFORM OPERATIONAL LOCALS
# ============================================================================

locals {
  dataform_release_configs = {
    core_release = {
      name          = "ccm_core_release_config${var.instance_id == "" ? "" : "_${var.instance_id}"}"
      git_commitish = var.dataform_git_default_branch
      time_zone     = var.time_zone
      vars          = {
        gcp_project_id         = var.project_id
        gcp_dataset_id         = local.gcp_billing_dataset_id
        raw_billing_project    = var.raw_billing_project_id
        raw_billing_dataset    = var.raw_billing_dataset_name
        raw_billing_table_name = var.raw_billing_table_name
      }            
      cron_schedule = var.dataform_release_cron_schedule
    }
  }

  dataform_workflow_configs = {
    core_workflow = {
      name            = "ccm_core_workflow_config${var.instance_id == "" ? "" : "_${var.instance_id}"}"
      release_key     = "core_release" 
      time_zone       = var.time_zone
      service_account = local.dataform_sa_email 
      cron_schedule   = var.dataform_workflow_cron_schedule
    }
  }
}

# ============================================================================
# AUTOMATED WORKSPACE BOOTSTRAP (REST WORKAROUND)
# ============================================================================

# When this infrastructure was designed, the official Terraform Google Provider did not have a native resource for creating Dataform Workspaces (development branches).
# While Terraform could create the Repository, Release Configs, and Workflow Schedules, it had no native way to click the "Create Workspace" button for developers.
# To bridge this gap, this code uses a null_resource to bypass Terraform's limitations and make a direct HTTP REST API call to Google Cloud to provision the workspace.

resource "null_resource" "dataform_workspace_bootstrap" {
  count = var.enable_dataform_repo ? 1 : 0

  triggers = {
    workspace_name = var.dataform_workspace_name
    repo_id        = module.dataform_oss[0].repository_id
  }

  provisioner "local-exec" {
    # Optional development workspace. Creating it needs Git access, so on a first apply it usually fails until the
    # deploy key (an output of this apply) is added to the Git host. Scheduled and API-triggered runs don't need it,
    # so a failure only prints a warning instead of failing the apply.
    command = <<EOT
      TOKEN="$${GOOGLE_OAUTH_ACCESS_TOKEN:-$(gcloud auth print-access-token)}"
      CODE=$(curl -sS -o /dev/null -w '%%{http_code}' -X POST \
        -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/json" \
        "https://dataform.googleapis.com/v1beta1/${self.triggers.repo_id}/workspaces?workspaceId=${self.triggers.workspace_name}")
      if [ "$CODE" = "200" ]; then
        echo "Created the Dataform development workspace ${self.triggers.workspace_name}."
      elif [ "$CODE" = "409" ]; then
        echo "The Dataform development workspace ${self.triggers.workspace_name} already exists."
      else
        echo "WARNING: the Dataform development workspace ${self.triggers.workspace_name} was not created (HTTP $CODE), usually because the Git deploy key hasn't been added yet. It's optional: scheduled and API-triggered runs don't use it. After adding the deploy key, create it in the console (BigQuery > Dataform > repository > Create workspace) or run: terraform apply -replace='null_resource.dataform_workspace_bootstrap[0]' -var-file=<your tfvars>"
      fi
    EOT
  }

  # The Dataform API won't delete a repository that still has workspaces, even with deletion_policy = "FORCE"
  # (that only covers compilation results and workflow invocations). So on destroy, delete this workspace first.
  # Uncommitted changes in it are lost. Workspaces created by hand must be deleted by hand before a destroy.
  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = <<EOT
      TOKEN="$${GOOGLE_OAUTH_ACCESS_TOKEN:-$(gcloud auth print-access-token)}"
      curl -sS -o /dev/null -X DELETE -H "Authorization: Bearer $TOKEN" \
        "https://dataform.googleapis.com/v1beta1/${self.triggers.repo_id}/workspaces/${self.triggers.workspace_name}" || true
    EOT
  }

  depends_on = [
    module.dataform_oss,
    google_secret_manager_secret_iam_member.dataform_agent_secret_access
  ]
}
