# IAM, APIs and org policies (CCM toolkit)

## Who needs what

### The person or CI identity that runs Terraform

**Target project:** `roles/owner` is simplest. Without Owner, these roles together are enough:

| Role | Why |
| :--- | :--- |
| `roles/resourcemanager.projectIamAdmin` | Grant roles to the pipeline's service account and the Dataform service agent |
| `roles/iam.serviceAccountAdmin` | Create the service account and let the Dataform service agent impersonate it |
| `roles/serviceusage.serviceUsageAdmin` | Turn on the APIs below |
| `roles/bigquery.admin` | Create the output dataset |
| `roles/secretmanager.admin` | Store the generated Git deploy key and grant read access to it |
| `roles/dataform.admin` | Create the repository, release config and workflow config |

The preflight tests these as permissions and lists any that are missing.

**Billing export project:** only when `manage_external_iam = true`. The deployer needs to be able to set IAM there (`roles/resourcemanager.projectIamAdmin`). Otherwise set `manage_external_iam = false` and have an admin make the grant in the next table.

### Grants outside the target project

| Grant | Principal | Made by |
| :--- | :--- | :--- |
| `roles/bigquery.dataViewer` on the billing export **project** (`raw_billing_project_id`) | `gsvc-ccm-toolkit[-<instance_id>]@<project>.iam.gserviceaccount.com` | Terraform when `manage_external_iam = true`, otherwise an admin. A dataset-level grant on `raw_billing_dataset_name` is enough if the admin prefers it |
| `roles/bigquery.dataViewer` on the Recommender export dataset, when it's in a different project or dataset than the billing export | Same service account | An admin (Terraform doesn't grant this one) |

These are IAM changes outside the target project. Get the user's explicit yes before Terraform makes them.

**When an admin makes the grant** (`manage_external_iam = false`), it can only happen after the apply, because the service account doesn't exist before. Give the admin one of these (each is a change for them to run):

```sql
-- Dataset level (least privilege), in the BigQuery console of the billing project:
GRANT `roles/bigquery.dataViewer` ON SCHEMA `<billing project>.<billing dataset>`
TO "serviceAccount:gsvc-ccm-toolkit[-<instance_id>]@<project>.iam.gserviceaccount.com";
```

```bash
# Project level (what Terraform would grant):
gcloud projects add-iam-policy-binding <billing project> \
  --member="serviceAccount:gsvc-ccm-toolkit[-<instance_id>]@<project>.iam.gserviceaccount.com" \
  --role="roles/bigquery.dataViewer" --condition=None
```

The first scheduled run after the apply fails if the grant isn't there yet; the next run after the grant recovers.

**Project or dataset level.** Terraform grants Data Viewer on the whole billing project, the upstream default, which also covers a Recommender export in another dataset of that project. For least privilege, set `manage_external_iam = false` and have an admin give the service account `READER` (Data Viewer) on the export dataset only. The anomaly alerting toolkit uses the dataset form. In Terraform, use `google_bigquery_dataset_access` for a dataset grant, not `google_bigquery_dataset_iam_member`, which can drop authorized views from a shared dataset's access list.

### What Terraform creates in the target project

| Identity | Roles | Why |
| :--- | :--- | :--- |
| `gsvc-ccm-toolkit[-<instance_id>]` (pipeline service account) | BigQuery Data Editor, Job User, Connection User, User; Secret Manager Secret Accessor | Runs the Dataform pipeline. BigQuery User adds `bigquery.jobs.list`, so a failed run is closed right away with its error message. It's optional: without it, the lock is released after `stale_run_timeout_minutes` |
| Dataform service agent (`service-<number>@gcp-sa-dataform.iam.gserviceaccount.com`) | Token Creator and Service Account User on the pipeline service account; Secret Accessor on the deploy-key secret | Runs workflows as the pipeline service account and reads the Git key |

If the alerting toolkit is deployed later, its Terraform also gives the pipeline service account Data Viewer on `anomaly_detection` and Connection User on the alert connection, so the post-pipeline hook can call `sp_run_daily_alerting`.

## APIs

Terraform turns these on in the target project (`disable_on_destroy = false`, so they stay on):

- `bigquery.googleapis.com`
- `dataform.googleapis.com`
- `iam.googleapis.com`
- `secretmanager.googleapis.com`

Turning on APIs is a change; it's part of the summary the user approves. Stage 4 turns them on with `scripts/enable_apis.py` (it lists what's missing, then turns it on with `--yes`) so they're ready before Terraform runs.

**Bootstrap APIs.** Terraform also needs `cloudresourcemanager.googleapis.com` (to read the project) and `serviceusage.googleapis.com` (to turn on the others) before it can run. New projects often start without Cloud Resource Manager. `enable_apis.py` turns both on with the rest.

## Org policies that can get in the way

| Constraint | Effect | What to do |
| :--- | :--- | :--- |
| `constraints/gcp.resourceLocations` | Blocks the dataset location or the Dataform region | Choose allowed locations, or ask the org admin for an exception |
| `constraints/iam.allowedPolicyMemberDomains` | Blocks grants to principals outside the organization's domains | Not normally hit: every principal here is in the project. Shows up if an admin chooses an external group |

The preflight reports both. A `SKIP` there usually means the account can't read org policies; ask the user whether their organization restricts locations.

## Network and other prerequisites

- **Billing export.** It must already exist; it's set up by a billing administrator in Billing → Billing export. The pipeline reads ingestion-time partitions (`_PARTITIONTIME`).
- **Recommender export.** Optional. It's a BigQuery Data Transfer Service config that writes `recommendations_export`.
- **Git repository.** Dataform needs SSH access with a deploy key that has write access.
