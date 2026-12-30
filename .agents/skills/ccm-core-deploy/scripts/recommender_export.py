#!/usr/bin/env python3
"""Enroll, check and run the Recommender export this repository creates (ccm-core-deploy skill).

Subcommands:
  enroll  Enrolls the Recommender export data source (BigQuery Data Transfer Service) in the export project.
          Once, before the first plan with create_recommender_export = true; repeating it is harmless. It shows
          the data source in the BigQuery console. Terraform creates the transfer itself.
  status  Read-only: the transfer, its latest runs (with their messages), the export tables' partitions, and
          whether it's time to switch on enable_recommendations.
  run     Re-runs the export for one date (--date, default 2 days ago): for example the day of a run that failed
          before the organization grant. A date's data is ready about 2 days later, so a run for today is
          deferred by the service until then; only dates since the organization's opt-in, at most 30 days back.
          Optional: the transfer also runs every 24 hours by itself.

THIS SCRIPT CHANGES THINGS with `enroll --execute` and `run --execute`. Without --execute they only say what
they would do. Ask the user first.

Examples (from the repository root):
  python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py enroll --var-file terraform/environments/<env>.tfvars
  python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py enroll --var-file ... --execute
  python3 .agents/skills/ccm-core-deploy/scripts/recommender_export.py status --var-file ...
"""

import argparse
import datetime
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

SOURCE = "6063d10f-0000-2c12-a706-f403045e6250"  # Recommender export data source
DTS = "https://bigquerydatatransfer.googleapis.com/v1"
TABLES = ("recommendations_export", "insights_export")


def settings(args):
  v = g.load_tfvars(args.var_file) if args.var_file else {}
  project = args.project or v.get("recommender_export_project_id") or v.get("project_id")
  location = args.location or v.get("recommender_export_location") or v.get("location") or "US"
  return {
      "project": project,
      "location": location,
      "dataset": args.dataset or v.get("recommender_export_dataset") or "recommender_export",
      "create": bool(v.get("create_recommender_export", False)),
      "enable_recommendations": bool(v.get("enable_recommendations", False)),
      "job_project": v.get("project_id") or project,
  }


def find_configs(gcp, s):
  configs = gcp.transfer_configs(s["project"], s["location"], SOURCE)
  return [c for c in configs if c.get("destinationDatasetId") == s["dataset"]], configs


def enroll(gcp, s, execute):
  body = {"dataSourceIds": [SOURCE]}
  url = f"{DTS}/projects/{s['project']}/locations/{s['location'].lower()}:enrollDataSources"
  print(f"Enroll the Recommender export data source ({SOURCE}) in {s['project']} ({s['location']}).")
  if not execute:
    print("Not changed. After the user approves, rerun with --execute.")
    return 0
  try:
    gcp.post(url, body)
  except g.ApiError as e:
    if g.api_disabled(e):
      print("The BigQuery Data Transfer API is off in the project: turn it on first (scripts/enable_apis.py lists it).")
      return 1
    if e.status != 404:
      print("Enrollment failed: " + g.describe_error(e))
      return 1
    try:  # older projects: the location-less method
      gcp.post(f"{DTS}/projects/{s['project']}:enrollDataSources", body)
    except g.ApiError as e2:
      print("Enrollment failed: " + g.describe_error(e2))
      return 1
  print("Enrolled (or already enrolled).")
  return 0


def status(gcp, s):
  rc = 0
  try:
    mine, others = find_configs(gcp, s)
  except g.ApiError as e:
    print("Could not list transfers: " + g.describe_error(e))
    return 1
  print(f"Recommender export transfers in {s['project']} ({s['location']}): {len(others)}")
  for c in others:
    marker = "  <- writes to " + s["dataset"] if c in mine else ""
    print(f"  {c.get('displayName')} -> {c.get('destinationDatasetId')} ({c.get('state')}){marker}")
  if len(mine) > 1:
    print(f"WARNING: {len(mine)} transfers write to {s['dataset']} and overwrite each other. Keep one.")
    rc = 1
  for c in mine:
    try:
      c = dict(c, **gcp.transfer_config(c["name"]))  # the list omits some fields, such as ownerInfo
    except g.ApiError:
      pass
    owner = (c.get("ownerInfo") or {}).get("email", "")
    print(f"\nTransfer {c['name']}\n  schedule: {c.get('schedule')}; runs as: {owner or 'unknown'}; "
          f"next run: {c.get('nextRunTime', 'unknown')}; organization: {(c.get('params') or {}).get('organization_id')}")
    try:
      runs = gcp.transfer_runs(c["name"], limit=5)
    except g.ApiError as e:
      runs = []
      print("  could not list runs: " + g.describe_error(e))
    for r in runs:
      err = (r.get("errorStatus") or {}).get("message", "")
      when = f" (starts around {r.get('scheduleTime', '')[:16]} UTC)" if r.get("state") == "PENDING" else ""
      print(f"  run for {r.get('runTime', '')[:10]}: {r.get('state')}{when}" + (f" - {err[:300]}" if err else ""))
    finished = [r for r in runs if r.get("state") in ("SUCCEEDED", "FAILED", "CANCELLED")]
    if finished:
      try:
        logs = gcp.get(f"{DTS}/{finished[0]['name']}/transferLogs", {"pageSize": 10}).get("transferMessages", [])
        for m in logs:
          print(f"    [{m.get('severity')}] {m.get('messageText', '')[:300]}")
      except g.ApiError:
        pass
  if not mine:
    print(f"\nNo transfer writes to {s['project']}.{s['dataset']}."
          + (" Run the deploy skill's plan and apply (create_recommender_export = true creates it)." if s["create"] else ""))
  print(f"\nTables in {s['project']}.{s['dataset']}:")
  try:
    names = {t["tableReference"]["tableId"] for t in gcp.tables(s["project"], s["dataset"])}
  except g.ApiError as e:
    print("  " + g.describe_error(e))
    return 1
  found = {}
  if names & set(TABLES):
    try:
      rows, _ = gcp.query(s["job_project"], f"""
          SELECT table_name, MIN(partition_id) AS first_p, MAX(partition_id) AS last_p, COUNT(*) AS n,
                 SUM(total_rows) AS total_rows
          FROM `{s['project']}.{s['dataset']}.INFORMATION_SCHEMA.PARTITIONS`
          WHERE partition_id NOT IN ('__NULL__', '__UNPARTITIONED__') AND total_rows > 0
          GROUP BY table_name""", location=s["location"])
      found = {r["table_name"]: r for r in rows}
    except g.ApiError as e:
      print("  could not read partitions: " + g.describe_error(e))
  for t in TABLES:
    if t not in names:
      print(f"  {t}: not created yet")
    elif t in found:
      r = found[t]
      print(f"  {t}: partitions {r['first_p']} → {r['last_p']} ({r['n']} days, {r['total_rows']} rows)")
    else:
      print(f"  {t}: no data yet")
  if "recommendations_export" in found:
    if s["enable_recommendations"]:
      print("\nenable_recommendations = true: the pipeline builds the recommendation tables from this export.")
    else:
      print("\nPhase 2: recommendations_export has data. Propose enable_recommendations = true "
            "(plan, apply, push workflow_settings.yaml, then a pipeline run).")
  elif "insights_export" in found:
    print("\ninsights_export has data but recommendations_export doesn't exist yet: the organization had no "
          "recommendations when the export last ran. Keep enable_recommendations = false and check again later.")
  else:
    print("\nNo data yet: the first data arrives about 2 days after the transfer is created.")
  return rc


def run_date(gcp, s, execute, date):
  mine, _ = find_configs(gcp, s)
  if len(mine) != 1:
    print(f"Expected one transfer writing to {s['dataset']}, found {len(mine)}.")
    return 1
  name = mine[0]["name"]
  today = datetime.datetime.now(datetime.timezone.utc).date()
  day = datetime.date.fromisoformat(date) if date else today - datetime.timedelta(days=2)
  if day > today or (today - day).days > 30:
    print(f"{day} is outside the last 30 days; pick a date from {today - datetime.timedelta(days=30)} to {today}.")
    return 1
  run_time = f"{day}T12:00:00Z"
  print(f"Run {name} for {day} (run time {run_time}).")
  if not execute:
    print("Not changed. After the user approves, rerun with --execute.")
    return 0
  res = gcp.post(f"{DTS}/{name}:startManualRuns", {"requestedRunTime": run_time})
  for r in res.get("runs", []):
    print(f"Started {r.get('name')} ({r.get('state')}). Check it with the status subcommand in a few minutes; "
          "a date whose data isn't ready yet is deferred (\"Transfer deferred due to source data not being available\").")
  return 0


def main():
  p = argparse.ArgumentParser(description="Enroll, check and run the Recommender export.")
  p.add_argument("command", choices=["enroll", "status", "run"])
  p.add_argument("--var-file", help="terraform/environments/<env>.tfvars")
  p.add_argument("--project", help="export project (default: recommender_export_project_id, else project_id)")
  p.add_argument("--location", help="export location (default: recommender_export_location, else location)")
  p.add_argument("--dataset", help="export dataset (default: recommender_export_dataset)")
  p.add_argument("--date", help="run: the date to export, YYYY-MM-DD (default: 2 days ago, UTC)")
  p.add_argument("--execute", action="store_true", help="enroll / run: make the change (after the user's yes)")
  p.add_argument("--account", help="gcloud account to use")
  args = p.parse_args()
  s = settings(args)
  if not s["project"] or g.looks_like_placeholder(s["project"]):
    sys.exit("Set --project, or project_id in the tfvars.")
  gcp = g.Gcp(args.account, quota_project=s["project"])
  if args.command == "enroll":
    return enroll(gcp, s, args.execute)
  if args.command == "run":
    return run_date(gcp, s, args.execute, args.date)
  return status(gcp, s)


if __name__ == "__main__":
  sys.exit(main())
