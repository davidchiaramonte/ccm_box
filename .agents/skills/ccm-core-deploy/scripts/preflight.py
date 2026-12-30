#!/usr/bin/env python3
"""Read-only preflight checks for deploying the CCM toolkit (ccm-core-deploy skill).

Checks local tools, the gcloud identity, the target project (permissions, APIs,
billing, org policies, existing resources), the billing export (type, location,
date range, full-refresh scan size), the Recommender export and the Git
settings. Prints a table and writes JSON for the deployment summary.

Nothing is created, changed or deleted. The only BigQuery jobs are a dry run
and a metadata query on INFORMATION_SCHEMA.PARTITIONS (billed at the 10 MB
minimum).

Examples (from the repository root):
  python3 .agents/skills/ccm-core-deploy/scripts/preflight.py --project my-proj --list-exports billing-proj
  python3 .agents/skills/ccm-core-deploy/scripts/preflight.py \
      --var-file terraform/environments/prod.tfvars \
      --json-out terraform/environments/prod.preflight.json
"""

import argparse
import datetime
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

TERRAFORM_MIN = (1, 3, 0)
TERRAFORM_APIS = ["bigquery.googleapis.com", "dataform.googleapis.com", "iam.googleapis.com",
                  "secretmanager.googleapis.com"]
# Permissions the deployer needs on the target project (Owner has all of them).
DEPLOYER_PERMISSIONS = [
    "resourcemanager.projects.get",
    "resourcemanager.projects.getIamPolicy",
    "resourcemanager.projects.setIamPolicy",
    "serviceusage.services.enable",
    "iam.serviceAccounts.create",
    "iam.serviceAccounts.setIamPolicy",
    "bigquery.datasets.create",
    "bigquery.jobs.create",
    "secretmanager.secrets.create",
    "dataform.repositories.create",
]
ORG_POLICIES = {
    "constraints/gcp.resourceLocations": "can block the BigQuery location or the Dataform region",
    "constraints/iam.allowedPolicyMemberDomains": "can block IAM grants to principals outside your domain",
}
EXPORT_PATTERN = re.compile(r"^gcp_billing_export_(resource_)?v1_")


def parse_args():
  p = argparse.ArgumentParser(description="Read-only preflight checks for the CCM toolkit deployment.")
  p.add_argument("--var-file", help="terraform/environments/<env>.tfvars to read values from")
  p.add_argument("--project", help="target project (overrides project_id)")
  p.add_argument("--environment", help="overrides environment")
  p.add_argument("--instance-id", help="overrides instance_id")
  p.add_argument("--region", help="overrides region (Dataform)")
  p.add_argument("--location", help="overrides location (BigQuery)")
  p.add_argument("--billing-table", help="billing export as project.dataset.table (overrides raw_billing_*)")
  p.add_argument("--list-exports", metavar="PROJECT", help="list billing export tables found in this project")
  p.add_argument("--start-date", help="overrides default_start_date (YYYY-MM-DD)")
  p.add_argument("--account", help="gcloud account to use (default: the active account)")
  p.add_argument("--json-out", help="write the results as JSON to this path")
  p.add_argument("--no-org-policy", action="store_true", help="skip org policy checks")
  return p.parse_args()


def settings_from(args, report):
  values = {}
  if args.var_file:
    try:
      values = g.load_tfvars(args.var_file)
      report.add("Inputs", "tfvars", g.PASS, f"read {len(values)} values from {args.var_file}")
    except (OSError, ValueError) as e:
      report.add("Inputs", "tfvars", g.FAIL, f"could not read {args.var_file}: {e}",
                 "Fix the file syntax (key = value per line) and rerun.")
  s = {
      "project_id": args.project or values.get("project_id"),
      "environment": args.environment or values.get("environment"),
      # No default: Terraform requires instance_id, and guessing one checks the wrong resources.
      "instance_id": args.instance_id if args.instance_id is not None else values.get("instance_id"),
      "region": args.region or values.get("region", "us-central1"),
      "location": args.location or values.get("location", "US"),
      "time_zone": values.get("time_zone", "America/Los_Angeles"),
      "default_start_date": args.start_date or values.get("default_start_date", "2024-08-01"),
      "raw_billing_project_id": values.get("raw_billing_project_id"),
      "raw_billing_dataset_name": values.get("raw_billing_dataset_name"),
      "raw_billing_table_name": values.get("raw_billing_table_name"),
      "enable_recommendations": values.get("enable_recommendations", False),
      "recommendations_project_id": values.get("recommendations_project_id", ""),
      "recommendations_dataset_name": values.get("recommendations_dataset_name", ""),
      "recommendations_table_name": values.get("recommendations_table_name", "recommendations_export"),
      "create_recommender_export": values.get("create_recommender_export", False),
      "organization_id": str(values.get("organization_id", "") or ""),
      "recommender_export_project_id": values.get("recommender_export_project_id", ""),
      "recommender_export_dataset": values.get("recommender_export_dataset", "recommender_export"),
      "recommender_export_location": values.get("recommender_export_location", ""),
      "manage_org_iam": values.get("manage_org_iam", False),
      "recommender_export_negotiated_prices": values.get("recommender_export_negotiated_prices", False),
      "recommender_export_billing_account_id": values.get("recommender_export_billing_account_id", ""),
      "enable_dataform_repo": values.get("enable_dataform_repo", True),
      "dataform_git_remote_url": values.get("dataform_git_remote_url", ""),
      "dataform_git_default_branch": values.get("dataform_git_default_branch", "main"),
      "dataform_git_host_public_key": values.get("dataform_git_host_public_key", ""),
      "manage_external_iam": values.get("manage_external_iam", True),
      "deletion_protection": values.get("deletion_protection", True),
      "post_pipeline_procedures": values.get("post_pipeline_procedures", []),
  }
  if args.billing_table:
    try:
      s["raw_billing_project_id"], s["raw_billing_dataset_name"], s["raw_billing_table_name"] = g.split_table(args.billing_table)
    except ValueError as e:
      report.add("Inputs", "billing table", g.FAIL, str(e))
  if s["instance_id"] is None and values:
    report.add("Inputs", "instance_id", g.FAIL, f"not set in {args.var_file}",
               "Terraform requires it: add instance_id = \"\" (one billing export) or a short id (one per export).")
  inst = s["instance_id"] or ""
  s["dataset_id"] = "ccm_toolkit" + (f"_{inst.replace('-', '_')}" if inst else "")
  s["sa_email"] = ("gsvc-ccm-toolkit" + (f"-{inst.replace('_', '-')}" if inst else "")
                   + f"@{s['project_id']}.iam.gserviceaccount.com")
  s["repository"] = "ccm-dataform-repository" + (f"-{inst.replace('_', '-')}" if inst else "")
  s["secret"] = "ccm-dataform-git-ssh-key" + (f"-{inst.replace('_', '-')}" if inst else "")
  return s


def check_local(report):
  area = "Local tools"
  report.add(area, "python", g.PASS, sys.version.split()[0])
  ok, ver = g.tool_version("gcloud")
  report.add(area, "gcloud", g.PASS if ok else g.FAIL, ver or "not found",
             "Install the Google Cloud CLI: https://cloud.google.com/sdk/docs/install")
  ok, ver = g.tool_version("terraform")
  if not ok:
    report.add(area, "terraform", g.WARN, "not found (needed in apply mode)",
               f"Install Terraform >= {'.'.join(map(str, TERRAFORM_MIN))}, or use prepare-only mode.")
  elif g.version_tuple(ver) < TERRAFORM_MIN:
    report.add(area, "terraform", g.FAIL, f"{ver} is older than {'.'.join(map(str, TERRAFORM_MIN))}",
               "Upgrade Terraform.")
  else:
    report.add(area, "terraform", g.PASS, ver)
  report.fact("terraform_version", ver)
  ok, ver = g.tool_version("git")
  report.add(area, "git", g.PASS if ok else g.WARN, ver or "not found",
             "Install git: needed to push workflow_settings.yaml to the Dataform Git remote.")


def check_identity(report, gcp):
  area = "Identity"
  account = gcp.active_account()
  report.add(area, "gcloud account", g.INFO, account or "unknown",
             "Confirm with the user that this is the account to deploy with.")
  report.fact("gcloud_account", account)
  if os.environ.get("GOOGLE_OAUTH_ACCESS_TOKEN"):
    report.add(area, "Terraform credentials", g.INFO, "GOOGLE_OAUTH_ACCESS_TOKEN is set (expires after about an hour)")
    return
  code, out, err = g.run(["gcloud", "auth", "application-default", "print-access-token"], timeout=60)
  if code != 0 or not out:
    report.add(area, "Terraform credentials", g.WARN,
               "no Application Default Credentials (Terraform's Google provider needs them)",
               "Run `gcloud auth application-default login`, or export "
               "GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token) before terraform.")
    return
  adc_email = ""
  try:
    info = g.Gcp.__new__(g.Gcp)
    info.token = out.splitlines()[-1].strip()
    adc_email = info.get("https://oauth2.googleapis.com/tokeninfo", {"access_token": info.token}).get("email", "")
  except g.ApiError:
    pass
  if adc_email and account and adc_email.lower() != account.lower():
    report.add(area, "Terraform credentials", g.WARN,
               f"Application Default Credentials belong to {adc_email}, not {account}",
               "Run `gcloud auth application-default login` with the deploying account, "
               "or export GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token).")
  else:
    report.add(area, "Terraform credentials", g.PASS, f"Application Default Credentials{' for ' + adc_email if adc_email else ''}")


def check_project(report, gcp, s, args):
  area = "Target project"
  project = s["project_id"]
  if not project:
    report.add(area, "project_id", g.FAIL, "not set", "Pass --project or set project_id in the tfvars.")
    return False
  if g.looks_like_placeholder(project):
    report.add(area, "project_id", g.FAIL, f"{project!r} looks like a template placeholder", "Set the real project ID.")
    return False
  try:
    info = gcp.project(project)
    state = info.get("lifecycleState", "")
    report.add(area, "project", g.PASS if state == "ACTIVE" else g.FAIL,
               f"{project} (number {info.get('projectNumber')}, {state})")
    report.fact("project_number", info.get("projectNumber"))
    if info.get("parent"):
      report.fact("project_parent", info["parent"])
  except g.ApiError as e:
    report.add(area, "project", g.FAIL, g.describe_error(e),
               "Check the project ID and that this account can see it (roles/viewer or more).")
    return False

  try:
    billing = gcp.billing_info(project)
    enabled = billing.get("billingEnabled", False)
    report.add(area, "billing", g.PASS if enabled else g.FAIL,
               "billing enabled" if enabled else "billing is not enabled on the project",
               "Link the project to a billing account (Billing > Account management).")
  except g.ApiError as e:
    report.add(area, "billing", g.WARN, "could not read billing status: " + g.describe_error(e))

  try:
    granted = gcp.granted_permissions(project, DEPLOYER_PERMISSIONS)
    missing = sorted(set(DEPLOYER_PERMISSIONS) - granted)
    report.add(area, "deployer permissions", g.PASS if not missing else g.FAIL,
               "all present" if not missing else "missing: " + ", ".join(missing),
               "Use an account with roles/owner on the project, or add the roles in references/iam-and-apis.md.")
  except g.ApiError as e:
    report.add(area, "deployer permissions", g.WARN, "could not test: " + g.describe_error(e))

  try:
    enabled = gcp.enabled_services(project)
    missing = [a for a in TERRAFORM_APIS if a not in enabled]
    report.fact("enabled_apis", sorted(enabled))
    report.add(area, "APIs", g.PASS if not missing else g.INFO,
               "all enabled" if not missing else "missing: " + ", ".join(missing)
               + " (turned on by scripts/enable_apis.py at Stage 4, and managed by Terraform)")
    if "cloudresourcemanager.googleapis.com" not in enabled:
      report.add(area, "Cloud Resource Manager API", g.WARN, "not enabled in the project",
                 "Terraform reads the project through it. Turn it on (with the other missing APIs) with "
                 "scripts/enable_apis.py: it lists them, and turns them on with --yes after the user approves.")
  except g.ApiError as e:
    report.add(area, "APIs", g.WARN, "could not list enabled APIs: " + g.describe_error(e))

  if not args.no_org_policy:
    for constraint, why in ORG_POLICIES.items():
      try:
        pol = gcp.effective_policy(project, constraint)
        rules = pol.get("spec", {}).get("rules", []) or []
        if not rules:
          report.add("Org policies", constraint, g.PASS, "not set")
          continue
        desc = []
        for r in rules:
          if "values" in r:
            v = r["values"]
            desc.append("allowed: " + ", ".join(v.get("allowedValues", [])[:8]) if v.get("allowedValues")
                        else "denied: " + ", ".join(v.get("deniedValues", [])[:8]))
          elif r.get("allowAll"):
            desc.append("allow all")
          elif r.get("denyAll"):
            desc.append("deny all")
          elif r.get("enforce") is not None:
            desc.append("enforced" if r["enforce"] else "not enforced")
        restrictive = any(d.startswith(("allowed", "denied", "deny all")) for d in desc)
        report.add("Org policies", constraint, g.WARN if restrictive else g.PASS, "; ".join(desc) or "set",
                   f"This policy {why}. Check that location {s['location']} and region {s['region']} are allowed." if restrictive else "")
      except g.ApiError as e:
        report.add("Org policies", constraint, g.SKIP, g.describe_error(e))
  return True


def check_existing(report, gcp, s):
  area = "Existing resources"
  project = s["project_id"]
  try:
    ds = gcp.dataset(project, s["dataset_id"])
    loc = ds.get("location")
    status = g.INFO if g.same_location(loc, s["location"]) else g.FAIL
    report.add(area, f"dataset {s['dataset_id']}", status,
               f"already exists in {loc} (existing deployment, or a name clash: check the Terraform state)",
               "" if status == g.INFO else f"Dataset location {loc} differs from location = {s['location']}; use the same location.")
    try:
      tables = {t["tableReference"]["tableId"] for t in gcp.tables(project, s["dataset_id"])}
      report.fact("existing_tables", sorted(tables))
    except g.ApiError:
      pass
  except g.ApiError as e:
    report.add(area, f"dataset {s['dataset_id']}", g.PASS if e.status == 404 else g.WARN,
               "doesn't exist yet (Terraform creates it)" if e.status == 404 else g.describe_error(e))
  try:
    gcp.service_account(project, s["sa_email"])
    report.add(area, "service account", g.INFO, f"{s['sa_email']} already exists")
  except g.ApiError as e:
    report.add(area, "service account", g.PASS if e.status == 404 else g.WARN,
               f"{s['sa_email']} doesn't exist yet" if e.status == 404 else g.describe_error(e))
  if s["enable_dataform_repo"]:
    path = f"projects/{project}/locations/{s['region']}/repositories/{s['repository']}"
    try:
      repo = gcp.dataform(path)
      remote = repo.get("gitRemoteSettings", {}).get("url", "no Git remote")
      report.add(area, "Dataform repository", g.INFO, f"{s['repository']} already exists ({remote})")
    except g.ApiError as e:
      if e.status == 404 or g.api_disabled(e):
        report.add(area, "Dataform repository", g.PASS, f"{s['repository']} doesn't exist yet"
                   + (" (the Dataform API is off)" if g.api_disabled(e) else ""))
      else:
        report.add(area, "Dataform repository", g.SKIP, g.describe_error(e))
  state_file = os.path.join(ROOT, "terraform", "terraform.tfstate")
  backend = any(re.search(r'backend\s+"gcs"', open(os.path.join(ROOT, "terraform", f), encoding="utf-8").read())
                for f in os.listdir(os.path.join(ROOT, "terraform")) if f.endswith(".tf"))
  if backend:
    report.add(area, "Terraform state", g.PASS, "a GCS backend is configured")
  elif os.path.exists(state_file):
    report.add(area, "Terraform state", g.WARN if s["environment"] == "pd" else g.INFO,
               "local terraform.tfstate exists (resources it lists are managed by this checkout)",
               "For production, move the state to a GCS bucket (see the deploy skill, Stage 4).")
  else:
    report.add(area, "Terraform state", g.WARN if s["environment"] == "pd" else g.INFO,
               "no state yet and no GCS backend: state would be local",
               "Use a GCS bucket for state (see the deploy skill, Stage 4).")


def list_exports(report, gcp, project, job_project):
  area = "Billing exports found"
  try:
    datasets = gcp.datasets(project)
  except g.ApiError as e:
    report.add(area, project, g.FAIL, g.describe_error(e), "Ask for BigQuery Data Viewer on the billing export dataset.")
    return
  found = []
  for d in datasets:
    ds = d["datasetReference"]["datasetId"]
    try:
      for t in gcp.tables(project, ds):
        name = t["tableReference"]["tableId"]
        if EXPORT_PATTERN.match(name):
          found.append((ds, name, d.get("location", "")))
    except g.ApiError:
      continue
  if not found:
    report.add(area, project, g.WARN, "no gcp_billing_export_* tables found",
               "Billing exports are set up in Billing > Billing export; ask the billing admin where they land.")
  for ds, name, loc in found:
    kind = "detailed" if "_resource_" in name else "standard"
    report.add(area, f"{project}.{ds}.{name}", g.INFO, f"{kind} export, location {loc}")
  report.fact("exports_found", [f"{project}.{ds}.{name}" for ds, name, _ in found])


def check_export(report, gcp, s):
  area = "Billing export"
  bp, bd, bt = s["raw_billing_project_id"], s["raw_billing_dataset_name"], s["raw_billing_table_name"]
  if not (bp and bd and bt):
    report.add(area, "raw_billing_*", g.FAIL, "not set",
               "Set raw_billing_project_id / raw_billing_dataset_name / raw_billing_table_name, or pass --billing-table.")
    return
  if any(g.looks_like_placeholder(v) for v in (bp, bd, bt)):
    report.add(area, "raw_billing_*", g.FAIL, f"{bp}.{bd}.{bt} looks like a template placeholder",
               "Use --list-exports <billing project> to find the real table.")
    return
  fqn = f"{bp}.{bd}.{bt}"
  try:
    t = gcp.table(bp, bd, bt)
  except g.ApiError as e:
    report.add(area, fqn, g.FAIL, g.describe_error(e),
               "Check the name, and that this account has BigQuery Data Viewer on the export dataset.")
    return
  fields = {f["name"] for f in t.get("schema", {}).get("fields", [])}
  kind = "detailed (resource-level)" if "resource" in fields or "_resource_" in bt else "standard"
  loc = t.get("location", "")
  report.add(area, fqn, g.PASS, f"{kind} export, {g.human_bytes(t.get('numBytes'))}, location {loc}")
  report.fact("export_type", "detailed" if kind.startswith("detailed") else "standard")
  report.fact("export_location", loc)
  report.fact("export_bytes", int(t.get("numBytes", 0) or 0))
  if not g.same_location(loc, s["location"]):
    report.add(area, "location match", g.FAIL, f"export is in {loc}, but location = {s['location']}",
               f"Set location = \"{loc}\" so the pipeline can query the export (BigQuery can't join across locations).")
  else:
    report.add(area, "location match", g.PASS, f"{loc}")
  part = t.get("timePartitioning", {})
  if part and not part.get("field"):
    report.add(area, "partitioning", g.PASS, f"ingestion-time ({part.get('type', 'DAY')}) partitions, as the pipeline expects")
  else:
    report.add(area, "partitioning", g.WARN, f"unexpected partitioning: {part or 'none'}",
               "The pipeline reads _PARTITIONTIME; a copy or view of the export may not work.")

  first = last = None
  try:
    rows, _ = gcp.query(s["project_id"] or bp, f"""
        SELECT MIN(partition_id) AS first_p, MAX(partition_id) AS last_p, COUNT(*) AS n
        FROM `{bp}.{bd}.INFORMATION_SCHEMA.PARTITIONS`
        WHERE table_name = '{bt}' AND partition_id NOT IN ('__NULL__', '__UNPARTITIONED__')""", location=loc)
    if rows and rows[0]["first_p"]:
      first = datetime.datetime.strptime(rows[0]["first_p"][:8], "%Y%m%d").date()
      last = datetime.datetime.strptime(rows[0]["last_p"][:8], "%Y%m%d").date()
      age = (g.today_utc() - last).days
      report.add(area, "date range", g.PASS if age <= 2 else g.WARN,
                 f"partitions {first} → {last} ({rows[0]['n']} days)",
                 "The export looks stale; check the billing export settings." if age > 2 else "")
      report.fact("export_first_partition", str(first))
      report.fact("export_last_partition", str(last))
  except g.ApiError as e:
    report.add(area, "date range", g.WARN, "could not read partitions: " + g.describe_error(e))

  # Exports backfill some usage from before their first partition (for example the previous month when the
  # export was turned on). Downstream tables filter on usage date >= default_start_date, so report the earliest
  # usage date, read cheaply from the first few partitions only.
  earliest = None
  if first:
    try:
      rows, _ = gcp.query(s["project_id"] or bp, f"""
          SELECT MIN(DATE(usage_start_time, '{s["time_zone"]}')) AS earliest
          FROM `{fqn}`
          WHERE _PARTITIONTIME < TIMESTAMP(DATE_ADD(DATE '{first}', INTERVAL 3 DAY))""", location=loc)
      if rows and rows[0]["earliest"]:
        earliest = datetime.date.fromisoformat(rows[0]["earliest"])
        report.add(area, "earliest usage date", g.INFO, f"{earliest} (in {s['time_zone']}; first partition {first})")
        report.fact("export_earliest_usage_date", str(earliest))
    except g.ApiError as e:
      report.add(area, "earliest usage date", g.WARN, "could not read: " + g.describe_error(e))

  start = s["default_start_date"]
  try:
    start_d = datetime.date.fromisoformat(str(start))
    floor = earliest or first
    effective = max(start_d, floor) if floor else start_d
    months = (g.today_utc() - effective).days / 30.4
    short = months < 13
    if floor and first and floor < start_d <= first + datetime.timedelta(days=1):
      report.add(area, "default_start_date", g.WARN,
                 f"{start} leaves out usage from {floor} to {start_d - datetime.timedelta(days=1)} that the export holds in its first partitions",
                 f"Set default_start_date = \"{floor}\" (the earliest usage date) to keep it; tables such as project_daily_spend filter on usage date.")
    elif floor and start_d <= floor:
      # The whole export is loaded; a short export can't be fixed, so it's a fact for the summary, not a warning.
      report.add(area, "default_start_date", g.INFO if short else g.PASS,
                 f"{start} loads the whole export: {months:.0f} months of usage, from {floor}",
                 "Nothing to change. Forecasts and anomaly models lack yearly seasonality until 13 months have accumulated; "
                 "say so in the summary." if short else "")
    else:
      report.add(area, "default_start_date", g.WARN if short else g.PASS, f"{start} ({months:.0f} months of history)",
                 "Use at least 13 months (24 recommended) so forecasts see yearly seasonality"
                 + (f"; the export goes back to {floor}." if floor else ".") if short else "")
    try:
      _, nbytes = gcp.query(s["project_id"] or bp, f"SELECT * FROM `{fqn}` WHERE _PARTITIONTIME >= TIMESTAMP('{start_d}')",
                            location=loc, dry_run=True)
      report.add(area, "full refresh scan", g.INFO,
                 f"up to {g.human_bytes(nbytes)} read from the export (about ${g.on_demand_cost(nbytes):,.2f} at on-demand list price)",
                 "")
      report.fact("full_refresh_bytes", nbytes)
    except g.ApiError as e:
      report.add(area, "full refresh scan", g.WARN, "dry run failed: " + g.describe_error(e))
  except ValueError:
    report.add(area, "default_start_date", g.FAIL, f"{start!r} isn't a YYYY-MM-DD date")

  # Can the deployer make the cross-project grant Terraform adds (project-level Data Viewer on the export project)?
  if bp != s["project_id"]:
    try:
      granted = gcp.granted_permissions(bp, ["resourcemanager.projects.setIamPolicy"])
      can_grant = "resourcemanager.projects.setIamPolicy" in granted
    except g.ApiError:
      can_grant = False
    if s["manage_external_iam"] and not can_grant:
      report.add(area, "IAM on the export project", g.WARN,
                 f"this account can't grant roles on {bp}; Terraform would fail on the cross-project grant",
                 f"Set manage_external_iam = false and ask an admin of {bp} to grant roles/bigquery.dataViewer "
                 f"to {s['sa_email']} on dataset {bd} (or the project).")
    elif s["manage_external_iam"]:
      report.add(area, "IAM on the export project", g.INFO,
                 f"Terraform will grant roles/bigquery.dataViewer on project {bp} to {s['sa_email']} "
                 "(an IAM change outside the target project: needs the user's explicit yes)")
    else:
      report.add(area, "IAM on the export project", g.INFO,
                 f"manage_external_iam = false: an admin must grant roles/bigquery.dataViewer on {bp}.{bd} to {s['sa_email']}")


def check_recommendations(report, gcp, s):
  area = "Recommender export"
  creating = bool(s["create_recommender_export"])
  export_project = s["recommender_export_project_id"] or s["project_id"]
  # Same fallbacks as terraform/main.tf: blank recommendations_* = the export created here, else the billing dataset.
  rp = s["recommendations_project_id"] or (export_project if creating else s["raw_billing_project_id"])
  rd = s["recommendations_dataset_name"] or (s["recommender_export_dataset"] if creating else s["raw_billing_dataset_name"])
  rt = s["recommendations_table_name"]
  if creating:
    check_new_export(report, gcp, s, export_project)
  if not (rp and rd and rt) or any(g.looks_like_placeholder(v) for v in (rp, rd)):
    report.add(area, "table", g.SKIP, "billing export not set")
    return
  try:
    t = gcp.table(rp, rd, rt)
    report.add(area, f"{rp}.{rd}.{rt}", g.PASS if s["enable_recommendations"] else g.INFO,
               f"found ({g.human_bytes(t.get('numBytes'))})" + ("" if s["enable_recommendations"]
                                                               else "; enable_recommendations is false, so it isn't used"))
    report.fact("recommender_export", f"{rp}.{rd}.{rt}")
  except g.ApiError as e:
    if e.status == 404 and creating:
      report.add(area, f"{rp}.{rd}.{rt}", g.FAIL if s["enable_recommendations"] else g.INFO,
                 "not there yet" + ("" if s["enable_recommendations"] else
                                    ": expected until the new export's first data, about 2 days after the transfer is created"),
                 "Keep enable_recommendations = false until it has data; the verify skill says when to switch it on.")
    elif e.status == 404:
      report.add(area, f"{rp}.{rd}.{rt}", g.FAIL if s["enable_recommendations"] else g.INFO,
                 "not found" + ("" if s["enable_recommendations"] else " (fine: enable_recommendations is false)"),
                 "Run scripts/check_exports.py to find the organization's export (then set recommendations_project_id / "
                 "recommendations_dataset_name), or create one (create_recommender_export = true), or keep "
                 "enable_recommendations = false.")
    else:
      report.add(area, f"{rp}.{rd}.{rt}", g.WARN, g.describe_error(e))


def check_new_export(report, gcp, s, export_project):
  """Checks for create_recommender_export = true (terraform/recommender_export.tf)."""
  area = "New Recommender export"
  org = s["organization_id"]
  inst = s["instance_id"] or ""
  sa = f"gsvc-ccm-rec-exp{'-' + inst.replace('_', '-') if inst else ''}@{export_project}.iam.gserviceaccount.com"
  report.fact("recommender_export_service_account", sa)
  report.add(area, "discovery", g.INFO, "create only when scripts/check_exports.py found no export to reuse "
             "(a second export duplicates the data, or overwrites it in the same dataset)")
  if not org.isdigit():
    report.add(area, "organization_id", g.FAIL, f"{org!r} isn't a numeric organization ID",
               "Set organization_id (scripts/check_exports.py prints it).")
  else:
    report.add(area, "organization_id", g.PASS, org)
  loc = s["recommender_export_location"] or s["location"]
  if not g.same_location(loc, s["location"]):
    report.add(area, "location", g.FAIL, f"recommender_export_location {loc} differs from location {s['location']}",
               "Leave recommender_export_location blank: it must equal location.")
  ds = s["recommender_export_dataset"]
  try:
    d = gcp.dataset(export_project, ds)
    report.add(area, f"dataset {export_project}.{ds}", g.WARN, f"already exists (location {d.get('location')})",
               "Terraform only writes to a dataset it creates. Fine if this deployment's Terraform created it (it's "
               "in the state); otherwise pick another name, or use the export already there.")
  except g.ApiError as e:
    report.add(area, f"dataset {export_project}.{ds}", g.PASS if e.status == 404 else g.WARN,
               "doesn't exist yet (Terraform creates it)" if e.status == 404 else g.describe_error(e))
  needed = ["iam.serviceAccounts.create", "iam.serviceAccounts.actAs", "bigquery.transfers.update",
            "bigquery.datasets.create", "resourcemanager.projects.setIamPolicy"]
  try:
    missing = sorted(set(needed) - gcp.granted_permissions(export_project, needed))
    report.add(area, f"deployer permissions on {export_project}", g.PASS if not missing else g.FAIL,
               "all present" if not missing else "missing: " + ", ".join(missing),
               "Owner has them all; otherwise BigQuery Admin, Service Account Admin, Service Account User and "
               "Project IAM Admin on the export project.")
  except g.ApiError as e:
    report.add(area, f"deployer permissions on {export_project}", g.WARN, "could not test: " + g.describe_error(e))
  if org.isdigit():
    try:
      can = "resourcemanager.organizations.setIamPolicy" in gcp.org_permissions(
          org, ["resourcemanager.organizations.setIamPolicy"])
    except g.ApiError:
      can = False
    if s["manage_org_iam"] and not can:
      report.add(area, "organization grant", g.FAIL,
                 f"manage_org_iam = true, but this account can't change IAM on organization {org}",
                 "Set manage_org_iam = false: an organization admin runs the commands in the "
                 "recommender_export_admin_commands output.")
    elif s["manage_org_iam"]:
      report.add(area, "organization grant", g.INFO,
                 f"Terraform grants roles/recommender.exporter on organization {org} to {sa}: an organization-level "
                 "IAM change that needs the user's explicit yes")
    else:
      report.add(area, "organization grant", g.INFO,
                 f"manage_org_iam = false: an organization admin grants roles/recommender.exporter to {sa} after the "
                 "apply (the recommender_export_admin_commands output). The export's runs fail until then, and the next "
                 "daily run after the grant succeeds")
  if s["recommender_export_negotiated_prices"]:
    acct = s["recommender_export_billing_account_id"]
    report.add(area, "negotiated prices", g.INFO if acct else g.FAIL,
               f"the service account also gets billing.resourceCosts.get (a custom organization role) and "
               f"roles/billing.viewer on billing account {acct or '(not set)'}"
               + (" from Terraform" if s["manage_org_iam"] else " from an admin (recommender_export_admin_commands)"),
               "" if acct else "Set recommender_export_billing_account_id.")


def check_git(report, s):
  area = "Dataform Git"
  if not s["enable_dataform_repo"]:
    report.add(area, "repository", g.INFO, "enable_dataform_repo = false: no Dataform repository is created")
    return
  url = s["dataform_git_remote_url"]
  if not url:
    report.add(area, "dataform_git_remote_url", g.FAIL, "empty",
               "Set the SSH URL of the Git repository Dataform compiles from (git@host:org/repo.git).")
  elif g.looks_like_placeholder(url):
    report.add(area, "dataform_git_remote_url", g.FAIL, f"{url!r} looks like a placeholder", "Set the real repository URL.")
  elif not url.startswith(("git@", "ssh://")):
    report.add(area, "dataform_git_remote_url", g.WARN, f"{url} isn't an SSH URL",
               "Terraform sets up SSH authentication with a deploy key; use git@host:org/repo.git.")
  else:
    report.add(area, "dataform_git_remote_url", g.PASS, f"{url} (branch {s['dataform_git_default_branch']})")
  if not s["dataform_git_host_public_key"]:
    report.add(area, "dataform_git_host_public_key", g.WARN, "empty",
               "Use your Git host's published SSH host key (GitHub: the ssh_keys list at https://api.github.com/meta; "
               "the templates already hold GitHub's ed25519 key) and confirm its fingerprint with `ssh-keygen -lf`.")
  else:
    report.add(area, "dataform_git_host_public_key", g.PASS, s["dataform_git_host_public_key"][:40] + "…")
  procs = s["post_pipeline_procedures"] or []
  if procs:
    report.add(area, "post_pipeline_procedures", g.INFO, ", ".join(procs)
               + " (a failing procedure is logged in billing_process.process_msg and never fails the run)")


def main():
  args = parse_args()
  report = g.Report("CCM toolkit preflight (read-only)")
  s = settings_from(args, report)
  check_local(report)
  try:
    gcp = g.Gcp(args.account)
  except g.ApiError as e:
    report.add("Identity", "gcloud token", g.FAIL, e.message, "Run `gcloud auth login`.")
    report.print_table()
    report.write_json(args.json_out, {k: v for k, v in s.items()})
    return report.exit_code()
  check_identity(report, gcp)
  project_ok = check_project(report, gcp, s, args)
  if project_ok and s["instance_id"] is None:
    report.add("Existing resources", "instance_id", g.INFO, "not given, so existing resources weren't checked",
               "Pass --instance-id '' (one billing export) or --instance-id <id>, or --var-file.")
  elif project_ok:
    check_existing(report, gcp, s)
  if args.list_exports:
    list_exports(report, gcp, args.list_exports, s["project_id"])
  if s["raw_billing_table_name"] or args.billing_table:
    check_export(report, gcp, s)
    check_recommendations(report, gcp, s)
  check_git(report, s)
  report.fact("dataset_id", s["dataset_id"])
  report.fact("dataform_service_account", s["sa_email"])
  report.fact("dataform_repository", s["repository"])
  report.print_table()
  report.write_json(args.json_out, {k: v for k, v in s.items()})
  return report.exit_code()


if __name__ == "__main__":
  sys.exit(main())
