# Agent guide: Cloud Cost Management (CCM) toolkit

This file is for AI coding agents (Claude Code, Antigravity, Codex, Cursor, Gemini CLI, Copilot and others). People should start with `README.md`.

## What this repository is

- **The pipeline.** A Dataform (SQLX) pipeline that turns the Cloud Billing export in BigQuery into reporting tables in the dataset `ccm_toolkit[_<instance_id>]`: daily summary, net cost per project, labels, and optional recommendations.
- **The Terraform** (`terraform/`). It provisions the dataset, the Dataform repository with its release and workflow configs (schedules), the pipeline service account and the Git deploy key. Optionally (`create_recommender_export`) it also creates the organization's Recommender export, when there's none to reuse.
- **A separate add-on.** The anomaly alerting toolkit lives in a separate repository and is deployed after this one, in the same project.

## Skills

The skills are in `.agents/skills/<name>/SKILL.md`. If your tool doesn't load skills automatically, read the matching `SKILL.md` before acting.

| Skill | Use it to |
| :--- | :--- |
| `ccm-core-deploy` | Deploy, redeploy, upgrade or reconfigure; prepare tfvars or a CI handoff |
| `ccm-core-verify` | Check a deployment's health (read-only) |
| `ccm-core-troubleshoot` | Fix failed or stuck runs, Git, permission, data or Terraform problems |
| `ccm-core-context` | Explain how it works and why; read it before changing pipeline code |

## Deployment profiles

`deployment-profiles/*.md`, when present, record one organization's known values, decisions and open items. If one exists, ask the user whether it applies. Treat its values as proposals to confirm, never as approval to act.

## Safety rules (always)

1. **Confirm first.** Before running anything against Google Cloud, confirm the gcloud account, the target project and the environment with the user.
2. **Read-only is fine after that.** Describe, list, get, dry runs, `terraform plan`, and the skills' `preflight.py` and `verify.py` don't need approval. One exception: with a GCS backend, `terraform init` or `plan` on a new state prefix writes an empty state object and takes a lock, so say so first (the deploy skill shows how to plan without writing).
3. **Nothing changes without an explicit yes.** That covers `terraform apply`, `terraform destroy` and `terraform import`; gcloud or bq commands that create, update, delete, enable or grant; queries that write; Dataform runs; and `git push`. Show the deployment summary and the Terraform plan first, as the deploy skill describes.
4. **Never use `-auto-approve`.** If a plan destroys or replaces a dataset, table or service account, stop and ask about that item on its own.
5. **IAM outside the target project needs its own yes.** That means grants on the billing export project or dataset. If the user can't make them, set `manage_external_iam = false` and list the grants for their administrator.
6. **Never ask for, print or store secret values.** That includes private keys, tokens, webhook URLs and passwords. Give the user the command to run in their own terminal.
7. **Never commit secrets or state.** No `*.tfstate`, `*.tfplan`, `*.preflight.json`, `*.verify.json` or keys. The Terraform state holds the generated Git deploy key's private key, so keep state in a bucket with restricted access. A saved plan holds a copy of the state too: never write `terraform show -json` of a plan for an existing deployment to a file, and delete plan files once they're applied.
8. **Keep organization-specific values out of generic files.** README, `variables.tf` defaults, templates and skills stay generic. Those values belong in `terraform/environments/<env>.tfvars` and `deployment-profiles/`.

## Repository map

| Path | What it holds |
| :--- | :--- |
| `definitions/` | Dataform SQLX: `init/` (run lock), `sources/`, `output/` (steps 01-99) |
| `workflow_settings.yaml` | Dataform settings, written by Terraform from the tfvars; must be pushed to the Git branch Dataform compiles |
| `terraform/` | `main.tf` (dataset, Dataform, secret, schedules), `iam.tf`, `variables.tf`, `environments/*.tfvars[.template]`, `modules/gcp_dataform_oss/` |
| `SQL Queries/` | Companion SQL and examples (Cost Nowcast, Metadata Enrichment, Cost Optimization Views); not part of the pipeline |
| `Design Docs/` | Original pipeline and schema design |
| `tools/` | `gen_variable_reference.py` (regenerates the deploy skill's variable reference) and `agent_gcp.py` (helpers for the skills' scripts) |
| `CHANGELOG.md` | Changes per release, with upgrade notes |

## When you edit this repository

- After changing `terraform/variables.tf`, run `python3 tools/gen_variable_reference.py`. `--check` reports drift.
- Net cost is defined only in `definitions/output/03_reporting_view.sqlx`; never redefine it elsewhere.
- Keep partition filters on every read of the billing export and of `usage_partitioned_billing_export`.
- Record user-visible changes in `CHANGELOG.md` with upgrade notes.
