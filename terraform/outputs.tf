output "dataform_sa_email" {
  description = "The email of the dynamically created Dataform Service Account"
  value       = local.dataform_sa_email
}

output "dataform_git_public_deploy_key" {
  description = "Add this public key to the Git repository as a deploy key WITH WRITE ACCESS (GitHub: Settings > Deploy keys > Allow write access). Scheduled runs only read, but Dataform workspaces push commits back to the branch."
  value       = var.enable_dataform_repo && var.dataform_git_remote_url != "" ? tls_private_key.dataform_git_key[0].public_key_openssh : null
}

output "billing_dataset_id" {
  description = "The BigQuery dataset ID holding open-source Dataform pipeline outputs"
  value       = local.gcp_billing_dataset_id
}

output "repository_id" {
  description = "The full resource name/ID of the created Dataform repository"
  value       = var.enable_dataform_repo ? module.dataform_oss[0].repository_id : ""
}

output "recommender_export" {
  description = "The Recommender export this deployment creates (create_recommender_export = true), or null."
  value = local.rec_export_enabled ? {
    dataset         = "${local.rec_export_project}.${var.recommender_export_dataset}"
    location        = local.rec_export_location
    service_account = local.rec_export_sa_email
    transfer        = google_bigquery_data_transfer_config.rec_export[0].name
    first_data      = "about 2 days after the transfer is created, with no earlier history; then set enable_recommendations = true (the ccm-core-verify skill checks)"
  } : null
}

output "recommender_export_admin_commands" {
  description = "Commands an administrator runs for the Recommender export when manage_org_iam = false. Empty when there's nothing to do. Until the first one is run, the export's runs fail; the next run after it succeeds."
  value = local.rec_export_enabled && !var.manage_org_iam ? concat(
    ["gcloud organizations add-iam-policy-binding ${var.organization_id} --member=serviceAccount:${local.rec_export_sa_email} --role=roles/recommender.exporter --condition=None"],
    local.rec_export_negotiated ? [
      "gcloud iam roles create ${local.rec_export_costs_role_id} --organization=${var.organization_id} --title='CCM Recommender export: resource costs' --permissions=billing.resourceCosts.get --stage=GA",
      "gcloud organizations add-iam-policy-binding ${var.organization_id} --member=serviceAccount:${local.rec_export_sa_email} --role=organizations/${var.organization_id}/roles/${local.rec_export_costs_role_id} --condition=None",
      "gcloud billing accounts add-iam-policy-binding ${var.recommender_export_billing_account_id} --member=serviceAccount:${local.rec_export_sa_email} --role=roles/billing.viewer",
    ] : [],
  ) : []
}
