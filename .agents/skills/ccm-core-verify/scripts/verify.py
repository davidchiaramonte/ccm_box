#!/usr/bin/env python3
"""Read-only health check for a deployed CCM toolkit (ccm-core-verify skill).

Checks the BigQuery dataset and tables, the billing_process run log (last runs,
open runs, post-pipeline hook outcomes), data freshness, an optional
reconciliation against the raw billing export, the Recommender export (and, for
one this deployment created, when to switch on enable_recommendations), the days
of billing history, and the Dataform repository, release and workflow configs
(schedules, last compilation, last runs).

Nothing is created, changed or deleted. BigQuery jobs are small SELECTs; the
reconciliation reads only the last few days of the export (see --reconcile-days).

Example (from the repository root):
  python3 .agents/skills/ccm-core-verify/scripts/verify.py \
      --var-file terraform/environments/prod.tfvars --json-out terraform/environments/prod.verify.json
"""

import argparse
import datetime
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

CORE_TABLES = ["billing_process", "usage_partitioned_billing_export", "gcp_billing_export_daily_summary",
               "project_daily_spend", "gcp_billing_daily_left_joined", "vw_gcp_billing_export_daily_summary"]
RECOMMENDATION_TABLES = ["gcp_billing_recommendations", "vw_active_recommendations", "vw_recommendation_savings_vs_spend"]


def parse_args():
  p = argparse.ArgumentParser(description="Read-only health check for a deployed CCM toolkit.")
  p.add_argument("--var-file", help="terraform/environments/<env>.tfvars")
  p.add_argument("--project", help="overrides project_id")
  p.add_argument("--instance-id", help="overrides instance_id")
  p.add_argument("--region", help="overrides region (Dataform)")
  p.add_argument("--reconcile-days", type=int, default=3,
                 help="compare this many settled days with the raw export (0 = skip; default 3)")
  p.add_argument("--freshness-days", type=int, default=3, help="warn if the newest usage date is older (default 3)")
  p.add_argument("--account", help="gcloud account to use")
  p.add_argument("--json-out", help="write the results as JSON to this path")
  return p.parse_args()


def settings(args, report):
  values = {}
  if args.var_file:
    try:
      values = g.load_tfvars(args.var_file)
    except (OSError, ValueError) as e:
      report.add("Inputs", "tfvars", g.FAIL, f"could not read {args.var_file}: {e}")
  inst = args.instance_id if args.instance_id is not None else values.get("instance_id")
  if inst is None:
    report.add("Inputs", "instance_id", g.FAIL, "not set" + (f" in {args.var_file}" if args.var_file else ""),
               "Pass the deployment's --var-file, or --instance-id '' (one billing export) / --instance-id <id>.")
  inst = inst or ""
  s = {
      "project_id": args.project or values.get("project_id"),
      "instance_id": inst,
      "instance_known": args.instance_id is not None or "instance_id" in values,
      "region": args.region or values.get("region", "us-central1"),
      "location": values.get("location", "US"),
      "time_zone": values.get("time_zone", "America/Los_Angeles"),
      "raw_billing": ".".join(str(values.get(k, "")) for k in
                              ("raw_billing_project_id", "raw_billing_dataset_name", "raw_billing_table_name")),
      "enable_recommendations": values.get("enable_recommendations", False),
      "recommendations_project_id": values.get("recommendations_project_id", ""),
      "recommendations_dataset_name": values.get("recommendations_dataset_name", ""),
      "recommendations_table_name": values.get("recommendations_table_name", "recommendations_export"),
      "create_recommender_export": values.get("create_recommender_export", False),
      "recommender_export_project_id": values.get("recommender_export_project_id", ""),
      "recommender_export_dataset": values.get("recommender_export_dataset", "recommender_export"),
      "manage_org_iam": values.get("manage_org_iam", False),
      "raw_billing_project_id": values.get("raw_billing_project_id", ""),
      "raw_billing_dataset_name": values.get("raw_billing_dataset_name", ""),
      "enable_dataform_repo": values.get("enable_dataform_repo", True),
      "post_pipeline_procedures": values.get("post_pipeline_procedures", []),
      "dataset_id": "ccm_toolkit" + (f"_{inst.replace('-', '_')}" if inst else ""),
      "suffix_dash": f"-{inst.replace('_', '-')}" if inst else "",
      "suffix_us": f"_{inst}" if inst else "",
  }
  return s


def check_dataset(report, gcp, s):
  area = "BigQuery"
  p, d = s["project_id"], s["dataset_id"]
  try:
    ds = gcp.dataset(p, d)
    report.add(area, f"dataset {d}", g.PASS, f"location {ds.get('location')}")
  except g.ApiError as e:
    report.add(area, f"dataset {d}", g.FAIL, g.describe_error(e),
               "Run the deploy skill (terraform apply), or check project_id / instance_id.")
    return False
  try:
    present = {t["tableReference"]["tableId"] for t in gcp.tables(p, d)}
  except g.ApiError as e:
    report.add(area, "tables", g.FAIL, g.describe_error(e))
    return False
  missing = [t for t in CORE_TABLES if t not in present]
  report.add(area, "pipeline tables", g.PASS if not missing else g.FAIL,
             "all present" if not missing else "missing: " + ", ".join(missing),
             "Tables appear after the first successful Dataform run (deploy skill, Stage 7)." if missing else "")
  if s["enable_recommendations"]:
    missing = [t for t in RECOMMENDATION_TABLES if t not in present]
    report.add(area, "recommendation tables", g.PASS if not missing else g.WARN,
               "all present" if not missing else "missing: " + ", ".join(missing),
               "Check the Recommender export and the 02_recommendations step in the last run." if missing else "")
  return "billing_process" in present


def check_runs(report, gcp, s):
  area = "Pipeline runs (billing_process)"
  fq = f"`{s['project_id']}.{s['dataset_id']}.billing_process`"
  try:
    rows, _ = gcp.query(s["project_id"], f"""
        SELECT process_id, process_start_time, process_end_time, process_status, failed_step,
               SUBSTR(process_msg, 1, 300) AS msg, max_source_date, records_added,
               TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), process_start_time, MINUTE) AS age_min
        FROM {fq} ORDER BY process_id DESC LIMIT 5""", location=s["location"])
  except g.ApiError as e:
    if "Unrecognized name" in e.message:
      rows, _ = gcp.query(s["project_id"], f"""
          SELECT process_id, process_start_time, process_end_time, CAST(NULL AS STRING) AS process_status,
                 CAST(NULL AS STRING) AS failed_step, SUBSTR(process_msg, 1, 300) AS msg, max_source_date,
                 records_added, TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), process_start_time, MINUTE) AS age_min
          FROM {fq} ORDER BY process_id DESC LIMIT 5""", location=s["location"])
      report.add(area, "run-status columns", g.WARN, "process_status / failed_step are missing (older pipeline version)",
                 "They're added by the next run of the current pipeline code.")
    else:
      report.add(area, "query", g.FAIL, g.describe_error(e))
      return
  if not rows:
    report.add(area, "runs", g.WARN, "no runs recorded yet", "Start the first run (deploy skill, Stage 7).")
    return
  report.fact("last_runs", rows)
  last = rows[0]
  status = last.get("process_status") or ("RUNNING" if not last.get("process_end_time") else "unknown")
  detail = f"run {last['process_id']} started {last['process_start_time']}: {status}"
  if status == "SUCCEEDED" or (status == "unknown" and last.get("process_end_time")):
    report.add(area, "last run", g.PASS, detail)
  elif status == "RUNNING":
    age = int(last.get("age_min") or 0)
    report.add(area, "last run", g.WARN if age > 360 else g.INFO, f"{detail} for {age} min",
               "If no Dataform run is active, the next run closes it as FAILED (see ccm-core-troubleshoot: run lock)."
               if age > 360 else "")
  else:
    report.add(area, "last run", g.FAIL, f"{detail} at {last.get('failed_step') or 'unknown step'}: {last.get('msg') or ''}",
               "See ccm-core-troubleshoot (failed runs).")
  ok = sum(1 for r in rows if (r.get("process_status") or "") == "SUCCEEDED")
  report.add(area, "recent runs", g.INFO, f"{ok} of the last {len(rows)} runs succeeded")
  msgs = " ".join(r.get("msg") or "" for r in rows[:1])
  for proc in s["post_pipeline_procedures"] or []:
    name = proc.split(".")[-1]
    if f"{name}: OK" in msgs:
      report.add(area, f"post-pipeline {name}", g.PASS, "OK in the last run")
    elif f"{name}: FAIL" in msgs:
      why = hook_failure_context(gcp, proc, last.get("process_start_time"))
      if why:
        report.add(area, f"post-pipeline {name}", g.INFO, f"FAILED in the last run because {why} (the run itself succeeded)",
                   "Expected until the toolkit that creates it is deployed (sp_run_daily_alerting: the anomaly alerting "
                   "toolkit). The next run after that should log OK.")
      else:
        report.add(area, f"post-pipeline {name}", g.WARN, "FAILED in the last run (the run itself still succeeded)",
                   "Check that the procedure exists and the Dataform service account may call it.")
    else:
      report.add(area, f"post-pipeline {name}", g.INFO, "no outcome in the last run's message")


def hook_failure_context(gcp, proc, run_started):
  """Explains an expected hook failure: the procedure doesn't exist, or was created after the run started."""
  parts = proc.strip("`").split(".")
  if len(parts) != 3:
    return ""
  try:
    routine = gcp.get(f"https://bigquery.googleapis.com/bigquery/v2/projects/{parts[0]}/datasets/{parts[1]}/routines/{parts[2]}")
  except g.ApiError as e:
    return "the procedure doesn't exist yet" if e.status == 404 else ""
  try:
    created = datetime.datetime.fromtimestamp(int(routine.get("creationTime", 0)) / 1000, datetime.timezone.utc)
    started = datetime.datetime.fromisoformat(run_started) if run_started else None
  except (ValueError, TypeError):
    return ""
  return "the run started before the procedure was created" if started and started < created else ""


def check_freshness(report, gcp, s, days):
  area = "Freshness"
  for table in ("gcp_billing_export_daily_summary", "project_daily_spend"):
    try:
      rows, _ = gcp.query(s["project_id"], f"""
          SELECT MAX(usage_start_date) AS newest
          FROM `{s['project_id']}.{s['dataset_id']}.{table}`
          WHERE usage_start_date >= DATE_SUB(CURRENT_DATE(), INTERVAL 30 DAY)""", location=s["location"])
      newest = rows[0]["newest"] if rows else None
      if not newest:
        report.add(area, table, g.WARN, "no usage dates in the last 30 days",
                   "Check the last run and the billing export.")
        continue
      lag = (g.today_utc() - datetime.date.fromisoformat(newest)).days
      report.add(area, table, g.PASS if lag <= days else g.WARN, f"newest usage date {newest} ({lag} days ago)",
                 "Runs may be failing or not scheduled; see the run log above." if lag > days else "")
    except g.ApiError as e:
      report.add(area, table, g.WARN, g.describe_error(e))


def check_reconcile(report, gcp, s, days):
  area = "Reconciliation"
  if days <= 0:
    return
  if g.looks_like_placeholder(s["raw_billing"]) or s["raw_billing"].count(".") != 2 or ".." in s["raw_billing"]:
    report.add(area, "raw export", g.SKIP, "billing export not set (pass --var-file)")
    return
  tz = s["time_zone"]
  # Literal dates so BigQuery can prune partitions (a subquery can't be used for partition elimination).
  last = g.today_utc() - datetime.timedelta(days=3)
  first = last - datetime.timedelta(days=days - 1)
  sql = f"""
    WITH days AS (
      SELECT d FROM UNNEST(GENERATE_DATE_ARRAY(DATE '{first}', DATE '{last}')) AS d),
    raw AS (
      SELECT DATE(usage_start_time, '{tz}') AS d, SUM(cost) AS cost
      FROM `{s['raw_billing']}`
      WHERE _PARTITIONTIME >= TIMESTAMP(DATE_SUB(DATE '{first}', INTERVAL 2 DAY))
        AND DATE(usage_start_time, '{tz}') BETWEEN DATE '{first}' AND DATE '{last}'
      GROUP BY d),
    summary AS (
      SELECT usage_start_date AS d, SUM(total_cost) AS cost, COUNT(*) AS n, COUNT(DISTINCT pk) AS n_pk
      FROM `{s['project_id']}.{s['dataset_id']}.gcp_billing_export_daily_summary`
      WHERE usage_start_date BETWEEN DATE '{first}' AND DATE '{last}'
      GROUP BY d)
    SELECT CAST(days.d AS STRING) AS d, raw.cost AS raw_cost, summary.cost AS summary_cost,
           summary.n - summary.n_pk AS duplicate_pks
    FROM days LEFT JOIN raw USING (d) LEFT JOIN summary USING (d) ORDER BY d"""
  try:
    rows, nbytes = gcp.query(s["project_id"], sql, location=s["location"])
  except g.ApiError as e:
    report.add(area, "daily totals", g.WARN, g.describe_error(e))
    return
  worst, dups = 0.0, 0
  lines = []
  for r in rows:
    raw_c = float(r["raw_cost"] or 0)
    sum_c = float(r["summary_cost"] or 0)
    diff = abs(raw_c - sum_c) / raw_c if raw_c else (0.0 if not sum_c else 1.0)
    worst = max(worst, diff)
    dups += int(r["duplicate_pks"] or 0)
    lines.append(f"{r['d']}: raw {raw_c:,.2f} vs summary {sum_c:,.2f}")
  report.add(area, f"gross cost, last {len(rows)} settled days", g.PASS if worst <= 0.005 else g.WARN,
             f"max difference {worst:.2%} ({'; '.join(lines)}); scanned {g.human_bytes(nbytes)}",
             "Differences usually mean a run hasn't picked up late rows yet, or a full refresh is needed after an upgrade."
             if worst > 0.005 else "")
  report.add(area, "duplicate keys", g.PASS if dups == 0 else g.FAIL, f"{dups} duplicate pk rows",
             "Run a full refresh (ccm-core-troubleshoot: duplicates)." if dups else "")


def check_recommender_export(report, gcp, s):
  """The Recommender export the pipeline reads, and (for a new export) when to switch on enable_recommendations."""
  area = "Recommender export"
  creating = bool(s["create_recommender_export"])
  if not (creating or s["enable_recommendations"]):
    return
  export_project = s["recommender_export_project_id"] or s["project_id"]
  rp = s["recommendations_project_id"] or (export_project if creating else s["raw_billing_project_id"])
  rd = s["recommendations_dataset_name"] or (s["recommender_export_dataset"] if creating else s["raw_billing_dataset_name"])
  if not rp or not rd or g.looks_like_placeholder(rp):
    report.add(area, "dataset", g.SKIP, "not set (pass --var-file)")
    return
  if creating:
    try:
      configs = [c for c in gcp.transfer_configs(export_project, s["location"], "6063d10f-0000-2c12-a706-f403045e6250")
                 if c.get("destinationDatasetId") == s["recommender_export_dataset"]]
    except g.ApiError as e:
      configs = None
      report.add(area, "transfer", g.WARN, "could not list transfers: " + g.describe_error(e))
    if configs == []:
      report.add(area, "transfer", g.FAIL, "not created",
                 "Run the deploy skill's plan and apply, and check the apply output for the transfer's error.")
    for c in configs or []:
      try:
        c = dict(c, **gcp.transfer_config(c["name"]))  # the list omits ownerInfo
      except g.ApiError:
        pass
      try:
        all_runs = gcp.transfer_runs(c["name"], limit=10)
      except g.ApiError:
        all_runs = []
      runs = [r for r in all_runs if r.get("state") in ("SUCCEEDED", "FAILED", "CANCELLED")]
      pending = any(r.get("state") in ("PENDING", "RUNNING") for r in all_runs)
      last = max(runs, key=lambda r: r.get("endTime") or r.get("updateTime") or r.get("runTime") or "") if runs else {}
      err = (last.get("errorStatus") or {}).get("message", "")
      if last.get("state") == "FAILED" and not err:
        try:
          err = next(iter(gcp.transfer_errors(last["name"])[::-1]), "")
        except g.ApiError:
          pass
      status = g.FAIL if last.get("state") == "FAILED" else g.PASS
      report.add(area, "transfer", status,
                 f"{c.get('displayName')}: runs as {(c.get('ownerInfo') or {}).get('email', 'unknown')}, "
                 + (f"last finished run {last.get('state')} (for {last.get('runTime', '')[:10]})" if last else "no finished run yet")
                 + (f": {err[:200]}" if err else "") + ("; a run is pending" if pending else ""),
                 "See ccm-core-troubleshoot (Recommender export). A missing organization-level Recommender Exporter "
                 "role is the usual cause." if status == g.FAIL else "")
  try:
    rows, _ = gcp.query(s["project_id"], f"""
        SELECT table_name, MIN(partition_id) AS first_p, MAX(partition_id) AS last_p
        FROM `{rp}.{rd}.INFORMATION_SCHEMA.PARTITIONS`
        WHERE table_name IN ('recommendations_export', 'insights_export')
          AND partition_id NOT IN ('__NULL__', '__UNPARTITIONED__') AND total_rows > 0
        GROUP BY table_name""", location=s["location"])
    parts = {r["table_name"]: r for r in rows}
  except g.ApiError as e:
    report.add(area, f"{rp}.{rd}", g.WARN, "could not read the export's partitions: " + g.describe_error(e))
    return
  rec, ins = parts.get("recommendations_export"), parts.get("insights_export")
  have = "; ".join(f"{t} {r['first_p']} → {r['last_p']}" for t, r in sorted(parts.items())) or "no data yet"
  if rec and s["enable_recommendations"]:
    report.add(area, f"{rp}.{rd}", g.PASS, have)
  elif rec:
    report.add(area, f"{rp}.{rd}", g.WARN, have + ": recommendations_export has data and enable_recommendations is false",
               "Phase 2: propose enable_recommendations = true to the user (plan, apply, push workflow_settings.yaml, "
               "then a pipeline run).")
  elif s["enable_recommendations"]:
    report.add(area, f"{rp}.{rd}", g.FAIL, have + "; recommendations_export has no data",
               "Set enable_recommendations = false until it has data (the recommendation steps need it).")
  elif ins:
    report.add(area, f"{rp}.{rd}", g.INFO, have + "; no recommendations_export yet: the organization had no "
               "recommendations at the last export. Keep enable_recommendations = false and check again later.")
  else:
    report.add(area, f"{rp}.{rd}", g.INFO, have + ": the first data arrives about 2 days after the transfer is created")


def check_billing_history(report, gcp, s):
  """Days of data in the billing export: anomaly models want about 90 days, forecasts 13 months."""
  area = "Billing export history"
  if g.looks_like_placeholder(s["raw_billing"]) or s["raw_billing"].count(".") != 2 or ".." in s["raw_billing"]:
    return
  bp, bd, bt = s["raw_billing"].split(".")
  try:
    rows, _ = gcp.query(s["project_id"], f"""
        SELECT MIN(partition_id) AS first_p FROM `{bp}.{bd}.INFORMATION_SCHEMA.PARTITIONS`
        WHERE table_name = '{bt}' AND partition_id NOT IN ('__NULL__', '__UNPARTITIONED__')""", location=s["location"])
    first = datetime.datetime.strptime(rows[0]["first_p"][:8], "%Y%m%d").date()
  except (g.ApiError, IndexError, TypeError, ValueError) as e:
    report.add(area, "days of data", g.SKIP, g.describe_error(e) if isinstance(e, g.ApiError) else "no partitions")
    return
  days = (g.today_utc() - first).days + 1
  if days < 90:
    report.add(area, "days of data", g.INFO, f"{days} days (since {first}): keep the alerting toolkit's daily anomaly "
               f"alerts off until about 90 days, around {first + datetime.timedelta(days=90)}")
  elif days < 396:
    report.add(area, "days of data", g.PASS, f"{days} days (since {first}): enough for daily anomaly alerts; forecasts "
               f"lack yearly seasonality until 13 months, around {first + datetime.timedelta(days=396)}")
  else:
    report.add(area, "days of data", g.PASS, f"{days} days (since {first})")


def check_dataform(report, gcp, s):
  area = "Dataform"
  if not s["enable_dataform_repo"]:
    report.add(area, "repository", g.SKIP, "enable_dataform_repo = false")
    return
  repo = f"projects/{s['project_id']}/locations/{s['region']}/repositories/ccm-dataform-repository{s['suffix_dash']}"
  try:
    r = gcp.dataform(repo)
    report.add(area, "repository", g.PASS, f"{repo.split('/')[-1]} → {r.get('gitRemoteSettings', {}).get('url', 'no Git remote')}"
               f" ({r.get('gitRemoteSettings', {}).get('defaultBranch', '')})")
    token_status = r.get("gitRemoteSettings", {}).get("tokenStatus")
    if token_status and token_status not in ("VALID",):
      report.add(area, "Git authentication", g.WARN, f"token status {token_status}")
  except g.ApiError as e:
    report.add(area, "repository", g.FAIL, g.describe_error(e))
    return
  rc_name = f"{repo}/releaseConfigs/ccm_core_release_config{s['suffix_us']}"
  try:
    rc = gcp.dataform(rc_name)
    cron = rc.get("cronSchedule") or "off (no schedule)"
    report.add(area, "release config", g.PASS, f"compiles {rc.get('gitCommitish')} at {cron} {rc.get('timeZone', '')}")
    records = rc.get("recentScheduledReleaseRecords", []) or []
    errors = [x for x in records if x.get("errorStatus")]
    if records and errors and errors[0] is records[0]:
      report.add(area, "last compilation", g.FAIL, errors[0]["errorStatus"].get("message", "")[:300],
                 "Usually workflow_settings.yaml not pushed, a wrong branch, or a Git deploy key without write access.")
    elif rc.get("releaseCompilationResult"):
      try:
        cr = gcp.dataform(rc["releaseCompilationResult"])
        errs = cr.get("compilationErrors", []) or []
        report.add(area, "last compilation", g.PASS if not errs else g.FAIL,
                   f"{cr.get('createTime', '')}: " + ("no errors" if not errs else f"{len(errs)} errors, e.g. {errs[0].get('message', '')[:200]}"),
                   "Fix the SQLX or workflow_settings.yaml, push, and recompile." if errs else "")
      except g.ApiError as e:
        report.add(area, "last compilation", g.WARN, g.describe_error(e))
    else:
      # No scheduled compile yet: look for a manual one (run_pipeline.py or the console) of this release config.
      manual = None
      try:
        results = gcp.get(f"https://dataform.googleapis.com/v1beta1/{repo}/compilationResults",
                          {"orderBy": "create_time desc", "pageSize": 20}).get("compilationResults", []) or []
        tail = rc_name.split("/locations/")[-1]  # the API may return the project number instead of the ID
        manual = next((r for r in results if r.get("releaseConfig", "").split("/locations/")[-1] == tail), None)
      except g.ApiError:
        pass
      if manual:
        errs = manual.get("compilationErrors", []) or []
        report.add(area, "last compilation", g.PASS if not errs else g.FAIL,
                   f"manual compile {manual.get('createTime', '')[:19]} (no scheduled compile yet): "
                   + ("no errors" if not errs else f"{len(errs)} errors, e.g. {errs[0].get('message', '')[:200]}"),
                   "Fix the SQLX or workflow_settings.yaml, push, and recompile." if errs else "")
      else:
        report.add(area, "last compilation", g.WARN, "no compilation result yet",
                   "Push workflow_settings.yaml and compile the release config (deploy skill, Stage 6-7).")
  except g.ApiError as e:
    report.add(area, "release config", g.FAIL, g.describe_error(e))
  wc_name = f"{repo}/workflowConfigs/ccm_core_workflow_config{s['suffix_us']}"
  try:
    wc = gcp.dataform(wc_name)
    cron = wc.get("cronSchedule") or "off (runs only when triggered)"
    report.add(area, "workflow config", g.PASS, f"runs at {cron} {wc.get('timeZone', '')} as "
               f"{wc.get('invocationConfig', {}).get('serviceAccount', 'the default service account')}")
    records = wc.get("recentScheduledExecutionRecords", []) or []
    if records:
      rec = records[0]
      if rec.get("errorStatus"):
        report.add(area, "last scheduled run", g.FAIL, f"{rec.get('executionTime')}: {rec['errorStatus'].get('message', '')[:300]}")
      elif rec.get("workflowInvocation"):
        try:
          inv = gcp.dataform(rec["workflowInvocation"])
          state = inv.get("state", "")
          report.add(area, "last scheduled run", g.PASS if state == "SUCCEEDED" else (g.INFO if state == "RUNNING" else g.FAIL),
                     f"{rec.get('executionTime')}: {state}",
                     "Open the invocation in BigQuery > Dataform to see the failed action." if state in ("FAILED", "CANCELLED") else "")
        except g.ApiError as e:
          report.add(area, "last scheduled run", g.WARN, g.describe_error(e))
    elif wc.get("cronSchedule"):
      report.add(area, "last scheduled run", g.INFO, "no scheduled runs yet")
  except g.ApiError as e:
    report.add(area, "workflow config", g.FAIL, g.describe_error(e))
  # Latest run of any kind (scheduled, run_pipeline.py or the console).
  try:
    invs = gcp.get(f"https://dataform.googleapis.com/v1beta1/{repo}/workflowInvocations",
                   {"orderBy": "create_time desc", "pageSize": 1}).get("workflowInvocations", []) or []
    if invs:
      inv = invs[0]
      state = inv.get("state", "")
      started = inv.get("invocationTiming", {}).get("startTime", "")[:19]
      report.add(area, "latest run (any trigger)", g.PASS if state == "SUCCEEDED" else (g.INFO if state == "RUNNING" else g.FAIL),
                 f"{started}: {state}",
                 "Open the invocation in BigQuery > Dataform to see the failed action." if state in ("FAILED", "CANCELLED") else "")
  except g.ApiError as e:
    report.add(area, "latest run (any trigger)", g.SKIP, g.describe_error(e))
  secret = f"ccm-dataform-git-ssh-key{s['suffix_dash']}"
  try:
    versions = gcp.secret_versions(s["project_id"], secret)
    report.add(area, f"secret {secret}", g.PASS if versions else g.FAIL,
               f"{len(versions)} enabled version(s)" if versions else "no enabled version",
               "" if versions else "Re-run terraform apply; Terraform stores the generated deploy key here.")
  except g.ApiError as e:
    report.add(area, f"secret {secret}", g.WARN, g.describe_error(e))


def main():
  args = parse_args()
  report = g.Report("CCM toolkit health check (read-only)")
  s = settings(args, report)
  if not s["instance_known"]:
    report.print_table()
    return 1
  if not s["project_id"] or g.looks_like_placeholder(s["project_id"]):
    report.add("Inputs", "project_id", g.FAIL, "not set", "Pass --var-file or --project.")
    report.print_table()
    return 1
  try:
    gcp = g.Gcp(args.account)
  except g.ApiError as e:
    report.add("Identity", "gcloud token", g.FAIL, e.message, "Run `gcloud auth login`.")
    report.print_table()
    return 1
  report.add("Identity", "gcloud account", g.INFO, gcp.active_account() or "unknown")
  if check_dataset(report, gcp, s):
    check_runs(report, gcp, s)
    check_freshness(report, gcp, s, args.freshness_days)
    check_reconcile(report, gcp, s, args.reconcile_days)
  check_recommender_export(report, gcp, s)
  check_billing_history(report, gcp, s)
  check_dataform(report, gcp, s)
  report.print_table()
  report.write_json(args.json_out, s)
  return report.exit_code()


if __name__ == "__main__":
  sys.exit(main())
