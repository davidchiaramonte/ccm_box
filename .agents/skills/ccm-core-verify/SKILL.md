---
name: ccm-core-verify
description: Read-only health check of a deployed Cloud Cost Management (CCM) toolkit (BigQuery dataset and tables, billing_process run log, data freshness, reconciliation with the billing export, Recommender export and when to switch on recommendations, days of billing history, Dataform repository, schedules, last compilation and runs). Use after a deploy or run, or when asked whether the CCM pipeline is healthy, up to date or working, or whether a new Recommender export has data yet.
---

# Verify a CCM toolkit deployment

Everything here is read-only. Confirm the gcloud account and project with the user (AGENTS.md rule 1), then run:

```bash
python3 .agents/skills/ccm-core-verify/scripts/verify.py \
  --var-file terraform/environments/<env>.tfvars \
  --json-out terraform/environments/<env>.verify.json
```

Without a tfvars file, pass `--project`, `--instance-id` (`''` when blank) and `--region` instead (the reconciliation check is then skipped). The script doesn't guess `instance_id`.

## What it checks

| Area | Check | Healthy |
| :--- | :--- | :--- |
| BigQuery | Dataset `ccm_toolkit[_<instance_id>]` and the pipeline tables; recommendation tables when enabled | All present |
| Pipeline runs | Last 5 rows of `billing_process` | Last run `SUCCEEDED`; no run open for more than 6 hours; post-pipeline procedures `OK` |
| Freshness | Newest `usage_start_date` in the daily summary and `project_daily_spend` | Within 3 days (`--freshness-days`) |
| Reconciliation | Gross cost per settled day versus the raw export (default 3 days, `--reconcile-days`; 0 skips it) and duplicate keys | Within 0.5%; 0 duplicates |
| Recommender export | Only with `enable_recommendations` or `create_recommender_export`: the export's tables and partitions; for an export this deployment created, its transfer and last run | `recommendations_export` has data when recommendations are on |
| Billing export history | Days of data in the billing export | About 90 days for daily anomaly alerts; 13 months for yearly seasonality in forecasts |
| Dataform | Repository and Git remote; release config (branch, schedule, last compilation); workflow config (schedule, service account, last scheduled run); deploy-key secret | No compilation errors; last run `SUCCEEDED` |

The reconciliation scans only the last few days of the export. Each check prints a fix when it fails.

## Reading the result

- **All `PASS` or `INFO`.** Healthy. Tell the user the newest usage date, the last run's status, and the schedule.
- **Any `FAIL`, or a `WARN` the user cares about.** Use the **ccm-core-troubleshoot** skill. It maps each symptom to a cause and a fix.
- **Right after the first deploy.** "No runs recorded yet" and "no compilation result yet" are expected until Stage 7 of the deploy skill. If `post_pipeline_procedures` names the anomaly alerting toolkit's `sp_run_daily_alerting` and that toolkit isn't deployed yet, the hook line is `INFO … doesn't exist yet`: expected, and the run itself succeeds.
- **A fresh day or two lagging.** Normal. The billing export settles 1-3 hours after midnight UTC, and credits can arrive up to about 2 days later.
- **A new Recommender export (phase 2).** `WARN … recommendations_export has data and enable_recommendations is false` means it's time to propose `enable_recommendations = true` (the deploy skill: plan, apply, push `workflow_settings.yaml`, then a run). "No data yet" is expected for about 2 days after the transfer is created. Only `insights_export` means the organization has no recommendations yet: wait. A transfer whose last run `FAILED` with `recommender.resources.export` is missing the organization grant (ccm-core-troubleshoot).
- **Billing history under 90 days.** Tell the user the date it reaches 90 days: until then, keep the alerting toolkit's daily anomaly alerts off.

Don't change anything from this skill. If a fix needs a change, such as closing a run, rerunning the pipeline or applying Terraform, explain it and hand over to the troubleshoot or deploy skill, which ask first.
