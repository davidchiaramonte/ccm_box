---
name: ccm-core-troubleshoot
description: Diagnoses and fixes problems with the Cloud Cost Management (CCM) toolkit (failed or stuck Dataform runs, the billing_process run lock, compilation and Git errors, permission and location errors, missing or duplicate data, Terraform apply errors). Use when a CCM run fails, data is missing or stale, verify reports FAIL, or Terraform errors while deploying this repository.
---

# Troubleshoot the CCM toolkit

1. **Collect facts read-only first.** Run the **ccm-core-verify** script, read the last rows of `billing_process`, and get the exact error text: the Dataform invocation's failed action, or the Terraform error.
2. **Match the symptom** in `references/known-issues.md`. Each entry gives the cause, how to confirm it read-only, and the fix.
3. **Before any fix that changes something,** explain the cause and the exact command or edit, and wait for the user's yes (AGENTS.md rules). That includes an `UPDATE` to `billing_process`, a rerun, a full refresh, an IAM grant or a `terraform apply`.
4. **After the fix,** rerun verify.

## Quick map

| Symptom | Likely cause | Entry |
| :--- | :--- | :--- |
| "Run N (started …) is still in progress. Halting execution." | Run lock: an earlier run is still open | Run lock |
| `process_status = FAILED`, `process_msg = FAILED at <step>: …` | A step failed; the message has the error | Failed runs |
| Compilation errors, or "Could not read from remote repository" | `workflow_settings.yaml` not pushed, wrong branch, deploy key missing or read-only, host key wrong | Git and compilation |
| "Access Denied" or "User does not have permission" on the export | Pipeline service account can't read the billing export | Permissions |
| "Not found: Dataset … was not found in location …" | Output dataset and export are in different locations | Location mismatch |
| Newest usage date stops moving | Schedules off or failing, or the export stopped | Stale data |
| Reconciliation differences, or duplicate `pk` rows | Late rows not picked up yet; old run logs from before the incremental fix | Data differences |
| "Cannot query over table … without a filter over column(s) 'usage_start_date'" | Ad-hoc query on a partitioned output table | Partition filter |
| Terraform: 409 "already exists" | Resource exists outside this state (earlier deploy, another checkout) | Terraform |
| Terraform: "SERVICE_DISABLED" / "has not been used in project" | API just turned on, or Cloud Resource Manager off | Terraform |
| Terraform: workspace bootstrap curl fails, or "gcloud: not found" | Token or gcloud not available to the local-exec step | Terraform |
| `post_pipeline_procedures` shows FAILED in `process_msg` | Procedure missing (alerting not deployed yet) or no permission | Post-pipeline hook |
