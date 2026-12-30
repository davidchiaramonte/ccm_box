#!/usr/bin/env python3
"""Check, and with the user's yes, turn on the Google Cloud APIs this toolkit needs (ccm-core-deploy skill, Stage 4).

THIS SCRIPT CHANGES THINGS unless run with --check: it turns on APIs in the target
project. Turning on an API is free. Run it without --yes to see the list and be
prompted y/N (in a terminal), or ask the user in chat and then pass --yes.

Terraform also turns these APIs on, but some must be on before Terraform can run
at all (it reads the project through Cloud Resource Manager), and turning them all
on first avoids "API not enabled yet" races during the first apply.

Examples (from the repository root):
  python3 .agents/skills/ccm-core-deploy/scripts/enable_apis.py --project my-proj --check
  python3 .agents/skills/ccm-core-deploy/scripts/enable_apis.py --var-file terraform/environments/prod.tfvars
  python3 .agents/skills/ccm-core-deploy/scripts/enable_apis.py --var-file terraform/environments/prod.tfvars --yes
"""

import argparse
import os
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position

# Needed before Terraform can plan (project lookup, enabling other APIs).
BOOTSTRAP_APIS = ["cloudresourcemanager.googleapis.com", "serviceusage.googleapis.com"]
# Keep in sync with google_project_service.required_apis in terraform/main.tf.
TERRAFORM_APIS = ["bigquery.googleapis.com", "dataform.googleapis.com", "iam.googleapis.com",
                  "secretmanager.googleapis.com"]
# With create_recommender_export = true (google_project_service.rec_export_apis in terraform/recommender_export.tf).
# On before the plan, because the deploy skill enrolls the data source first.
REC_EXPORT_APIS = ["bigquerydatatransfer.googleapis.com"]


def required_apis(values):
  """{project: [APIs]} for the deployment project and, when it's another project, the Recommender export's."""
  project = values.get("project_id")
  out = {project: BOOTSTRAP_APIS + TERRAFORM_APIS}
  if values.get("create_recommender_export"):
    export_project = values.get("recommender_export_project_id") or project
    if export_project == project:
      out[project] = out[project] + REC_EXPORT_APIS
    else:
      out[export_project] = BOOTSTRAP_APIS + ["bigquery.googleapis.com", "iam.googleapis.com"] + REC_EXPORT_APIS
  return out


def enable(gcp, project, apis):
  """Turns on the APIs (20 per batch) and waits for each operation. Returns a list of error strings."""
  errors = []
  for i in range(0, len(apis), 20):
    batch = apis[i:i + 20]
    try:
      op = gcp.post(f"https://serviceusage.googleapis.com/v1/projects/{project}/services:batchEnable",
                    {"serviceIds": batch})
    except g.ApiError as e:
      errors.append(f"{', '.join(batch)}: {g.describe_error(e)}")
      continue
    name = op.get("name", "")
    for _ in range(60):
      if op.get("done") or not name or name.endswith("DONE_OPERATION"):
        break
      time.sleep(5)
      try:
        op = gcp.get(f"https://serviceusage.googleapis.com/v1/{name}")
      except g.ApiError as e:
        errors.append(f"waiting for {name}: {g.describe_error(e)}")
        break
    if op.get("error"):
      errors.append(f"{', '.join(batch)}: {op['error'].get('message', op['error'])}")
  return errors


def main():
  p = argparse.ArgumentParser(description="Check and (with approval) turn on the APIs this toolkit needs.")
  p.add_argument("--var-file", help="terraform/environments/<env>.tfvars (for project_id and enabled modules)")
  p.add_argument("--project", help="target project (overrides project_id)")
  p.add_argument("--check", action="store_true", help="only report missing APIs (exit 3 if any are missing)")
  p.add_argument("--yes", action="store_true", help="the user has approved: turn the missing APIs on without prompting")
  p.add_argument("--account", help="gcloud account to use")
  args = p.parse_args()

  values = g.load_tfvars(args.var_file) if args.var_file else {}
  project = args.project or values.get("project_id")
  if not project or g.looks_like_placeholder(project):
    sys.exit("Set --project or project_id in the tfvars.")
  values = dict(values, project_id=project)
  gcp = g.Gcp(args.account)
  codes = [check_or_enable(gcp, target, wanted, args) for target, wanted in required_apis(values).items()]
  return 1 if 1 in codes else max(codes)


def check_or_enable(gcp, project, wanted, args):
  try:
    enabled = gcp.enabled_services(project)
  except g.ApiError as e:
    print(f"Could not list enabled APIs in {project}: " + g.describe_error(e))
    return 1
  missing = [a for a in wanted if a not in enabled]
  print(f"Project {project}: {len(wanted) - len(missing)} of {len(wanted)} required APIs are on.")
  if not missing:
    print("Nothing to do.")
    return 0
  print("Missing:\n  " + "\n  ".join(missing))
  if args.check:
    return 3
  if not args.yes:
    if not sys.stdin.isatty():
      print("\nNot changed. Ask the user, then rerun with --yes.")
      return 2
    answer = input(f"\nTurn on these {len(missing)} APIs in {project}? [y/N] ").strip().lower()
    if answer not in ("y", "yes"):
      print("Not changed.")
      return 2
  errors = enable(gcp, project, missing)
  still = [a for a in wanted if a not in gcp.enabled_services(project)]
  if errors or still:
    print("\nProblems:\n  " + "\n  ".join(errors + [f"{a} is still off" for a in still]))
    print("If an org policy restricts services, ask your administrator; otherwise turn them on in the console: "
          f"https://console.cloud.google.com/apis/library?project={project}")
    return 1
  print(f"\nTurned on {len(missing)} APIs. Changes can take a minute or two to reach every service.")
  return 0


if __name__ == "__main__":
  sys.exit(main())
