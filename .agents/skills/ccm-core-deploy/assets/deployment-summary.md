# Deployment summary: CCM toolkit, `<env>`

<!-- The agent fills this in (Stage 3), saves it as terraform/environments/<env>.summary.md and shows it to the user.
     Every value says where it came from: profile, existing tfvars, preflight, user, or default. -->

**Status:** draft, waiting for approval
**Prepared:** <date>
**Mode:** apply / prepare-only
**gcloud account:** <account>

## Target

| Setting | Value | Source |
| :--- | :--- | :--- |
| Project | `<project_id>` (number `<n>`) | |
| Environment / instance | `<environment>` / `<instance_id or blank>` | |
| Output dataset | `<project>.ccm_toolkit[_<instance_id>]` in `<location>` | |
| Dataform region | `<region>` | |
| Terraform state | `gs://<bucket>/<prefix>` or local | |

## Billing data

| Setting | Value | Source |
| :--- | :--- | :--- |
| Billing export | `<project.dataset.table>` (standard or detailed, `<location>`, partitions `<first>` → `<last>`) | preflight |
| Other exports found | `<live ones not used, and stale leftovers, or none>` | check_exports |
| History loaded (`default_start_date`) | `<date>`: about `<n>` months | |
| First run / full refresh reads | up to `<bytes>` (about `$<cost>` at on-demand list price) | preflight dry run |
| Recommender export | Existing `<project.dataset>` / new (below) / skipped | check_exports, user |

<!-- Only when create_recommender_export = true. -->
**New Recommender export:** dataset `<project>.<recommender_export_dataset>` in `<location>`, transfer "CCM Recommender export (organization `<org>`)" running daily as `gsvc-ccm-rec-exp[-<instance_id>]@<project>.iam.gserviceaccount.com`. One-time enrollment call before the plan (Stage 4). First data about 2 days after the apply, with no earlier history; `enable_recommendations` stays `false` until then (phase 2). Savings at `<list / negotiated>` prices.

## Schedule and hooks

| Setting | Value |
| :--- | :--- |
| Time zone | `<time_zone>` |
| Compile / run | `<release cron>` / `<workflow cron>`, or off (triggered by `<what>`) |
| Post-pipeline procedures | `<list or none>` |

## Git

| Setting | Value |
| :--- | :--- |
| Repository / branch | `<dataform_git_remote_url>` / `<branch>` |
| Deploy key | Terraform generates it; `<who>` adds it with write access |

## Changes Terraform will make

**APIs turned on** (Stage 4, `enable_apis.py --yes`; Terraform also manages them): `<list; or "already on">`

**Resources created** (from the plan in Stage 4; until then, the expected list):
- Dataset `<ccm_toolkit…>`
- Service account `<gsvc-ccm-toolkit…>` and its project roles (BigQuery Data Editor, Job User, Connection User, User; Secret Accessor)
- Dataform repository `<ccm-dataform-repository…>`, release config, workflow config
- Secret `<ccm-dataform-git-ssh-key…>` holding the generated private key
- `workflow_settings.yaml` (local file, then pushed by you)
- With `create_recommender_export = true`: the export dataset, the service account `gsvc-ccm-rec-exp…` (BigQuery Job User on the project, Data Editor on the export dataset), the Data Transfer API, and the transfer

**IAM outside the target project:** needs a separate yes.

| Grant | Principal | Made by |
| :--- | :--- | :--- |
| `roles/bigquery.dataViewer` on `<billing project or dataset>` | `<pipeline service account>` | Terraform (`manage_external_iam = true`) / admin `<name or team>` |
| `roles/recommender.exporter` on organization `<org>` (new Recommender export only) | `<export service account>` | Terraform (`manage_org_iam = true`) / organization admin `<name or team>`, after the apply |
| Negotiated prices only: custom role with `billing.resourceCosts.get` on the organization, `roles/billing.viewer` on billing account `<id>` | `<export service account>` | Terraform (`manage_org_iam = true`) / admins |

**Deletion protection:** `<true/false>`

## Outside Terraform state

Things this deployment creates or relies on that `terraform destroy` doesn't remove. List each one, with who removes it at teardown.

| Item | Where | Created by |
| :--- | :--- | :--- |
| State bucket `<gs://…>` (if created for this deployment) | `<project>` | `<you, after approval / existing>` |
| Git branch `<branch>` (if created for this deployment) | `<git host>` | `<user>` |
| Deploy key `ccm-dataform-<env>` | `<git host>` | `<user>` |
| Admin grant on the billing export (if `manage_external_iam = false`) | `<billing project or dataset>` | `<admin>` |
| Organization grants for a new Recommender export (if `manage_org_iam = false`) | organization `<org>` (and billing account `<id>`) | `<organization admin>` |
| Recommender data source enrollment (harmless to leave) | `<export project>` | you, Stage 4 |

## Rough monthly cost

- **BigQuery:** each daily run reads the newest export partitions (usually a small fraction of the full-refresh size above), plus storage for the output tables (roughly the size of the export rows loaded).
- **Dataform:** no charge of its own.
- **Secret Manager:** a few cents.

## Preflight warnings

<Every WARN from the preflight, with what you'll do about it.>

## Manual steps for the user

1. <Add the deploy key with write access.>
2. <Approve pushing workflow_settings.yaml to <branch>.>
3. <Admin grant on the billing export, if manage_external_iam = false.>
4. <Organization admin grant for a new Recommender export, if manage_org_iam = false; then a run.>
5. <About 2 days after a new Recommender export: verify, then switch on enable_recommendations.>

## Open questions

<Anything still unknown; the deploy doesn't start until these are answered or explicitly deferred.>
