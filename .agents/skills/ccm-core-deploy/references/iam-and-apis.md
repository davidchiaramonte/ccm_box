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

### Finding the exports (`check_exports.py`, read-only)

| Permission | Where | Without it |
| :--- | :--- | :--- |
| Cloud Asset Viewer (`roles/cloudasset.viewer`) and the Cloud Asset API on the deployment project | Organization | The script searches only the deployment project, the tfvars projects and `--projects` |
| BigQuery Metadata Viewer or Data Viewer | Each export dataset | An export it finds can't be checked for freshness |
| BigQuery Job User | Deployment project | No data ranges (it reads `INFORMATION_SCHEMA.PARTITIONS`) |

### Creating the Recommender export (`create_recommender_export = true`)

| Who | Needs | Why |
| :--- | :--- | :--- |
| The deployer | On the export project: create service accounts and act as them (`iam.serviceAccounts.actAs`), BigQuery Admin (datasets and transfers), Project IAM Admin. Owner has all of them | Terraform creates the dataset, the service account and the transfer, which runs as that service account |
| The deployer, only with `manage_org_iam = true` | Organization IAM admin (`resourcemanager.organizations.setIamPolicy`); for negotiated prices also `iam.roles.create` on the organization and Billing Account Administrator | Terraform makes the organization grants |
| `gsvc-ccm-rec-exp[-<instance_id>]` (the export's service account) | **Recommender Exporter** (`roles/recommender.exporter`) on the organization; BigQuery Job User on the export project; Data Editor on the export dataset | Reads every recommendation and insight in the organization and writes the two tables. Granted by Terraform, except the organization role when `manage_org_iam = false` |
| The same service account, only for negotiated prices | `billing.resourceCosts.get` on the projects (Terraform: a one-permission custom role on the organization, since only broad roles such as Viewer contain it) and Billing Account Viewer on the billing account | Without them, savings are at list prices |
| The pipeline's service account | Data Viewer on the export dataset | Terraform grants it when the export is in another project; in `project_id` it already has Data Editor |
| BigQuery Data Transfer service agent (`service-<number>@gcp-sa-bigquerydatatransfer.iam.gserviceaccount.com`) | `roles/bigquerydatatransfer.serviceAgent` on the export project | Google grants it when the Data Transfer API is turned on. It lets the transfer run as the service account |

**The organization grant, by an admin** (`manage_org_iam = false`), happens after the apply, because the service account doesn't exist before. Terraform prints the commands as `recommender_export_admin_commands`, for example:

```bash
gcloud organizations add-iam-policy-binding <org> \
  --member=serviceAccount:gsvc-ccm-rec-exp[-<instance_id>]@<project>.iam.gserviceaccount.com \
  --role=roles/recommender.exporter --condition=None
```

The transfer exists from the first apply, and its runs fail until the grant. After it, the next daily run succeeds; re-run the failed days with `scripts/recommender_export.py run --date <YYYY-MM-DD> --execute` if you want them.

## APIs

Terraform turns these on in the target project (`disable_on_destroy = false`, so they stay on):

- `bigquery.googleapis.com`
- `dataform.googleapis.com`
- `iam.googleapis.com`
- `secretmanager.googleapis.com`
- `bigquerydatatransfer.googleapis.com`, only with `create_recommender_export = true` (in the export project, with BigQuery and IAM when that's another project)

Turning on APIs is a change; it's part of the summary the user approves. Stage 4 turns them on with `scripts/enable_apis.py` (it lists what's missing, then turns it on with `--yes`) so they're ready before Terraform runs.

**Bootstrap APIs.** Terraform also needs `cloudresourcemanager.googleapis.com` (to read the project) and `serviceusage.googleapis.com` (to turn on the others) before it can run. New projects often start without Cloud Resource Manager. `enable_apis.py` turns both on with the rest.

**Optional:** `cloudasset.googleapis.com` in the deployment project lets `check_exports.py` search the whole organization. Nothing else uses it, so `enable_apis.py` doesn't turn it on; ask the user if they want it.

## Org policies that can get in the way

| Constraint | Effect | What to do |
| :--- | :--- | :--- |
| `constraints/gcp.resourceLocations` | Blocks the dataset location or the Dataform region | Choose allowed locations, or ask the org admin for an exception |
| `constraints/iam.allowedPolicyMemberDomains` | Blocks grants to principals outside the organization's domains | Not normally hit: every principal here is in the project. Shows up if an admin chooses an external group |

The preflight reports both. A `SKIP` there usually means the account can't read org policies; ask the user whether their organization restricts locations.

## Network and other prerequisites

- **Billing export.** It must already exist and be live. Only a billing account admin or costs manager can turn it on, in the console (Billing → Billing export); there's no API or Terraform for it. `check_exports.py` finds it, and `references/manual-steps.md` has the steps when there's none. The pipeline reads ingestion-time partitions (`_PARTITIONTIME`).
- **Recommender export.** Optional. A BigQuery Data Transfer Service transfer writes `recommendations_export` and `insights_export` daily. Use the organization's existing one (`check_exports.py` finds it), or create one with `create_recommender_export = true`.
- **Git repository.** Dataform needs SSH access with a deploy key that has write access.
