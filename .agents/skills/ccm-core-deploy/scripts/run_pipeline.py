#!/usr/bin/env python3
"""Compile the CCM Dataform release config and, if asked, run the pipeline (ccm-core-deploy skill, Stage 7).

THIS SCRIPT CHANGES THINGS when run with --execute: it starts a Dataform workflow
invocation that runs BigQuery jobs (the first run, or a --full-refresh, reads the
billing export from default_start_date; see the preflight's "full refresh scan").
Ask the user before running it with --execute.

Without --execute it only compiles the release config (reads workflow_settings.yaml
and the SQLX from the Git branch) and reports compilation errors.

Examples (from the repository root):
  python3 .agents/skills/ccm-core-deploy/scripts/run_pipeline.py --var-file terraform/environments/prod.tfvars
  python3 .agents/skills/ccm-core-deploy/scripts/run_pipeline.py --var-file terraform/environments/prod.tfvars --execute
  python3 .agents/skills/ccm-core-deploy/scripts/run_pipeline.py --var-file ... --execute --full-refresh
"""

import argparse
import os
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import agent_gcp as g  # noqa: E402  pylint: disable=wrong-import-position


def main():
  p = argparse.ArgumentParser(description="Compile and (with --execute) run the CCM Dataform pipeline.")
  p.add_argument("--var-file", required=True, help="terraform/environments/<env>.tfvars")
  p.add_argument("--execute", action="store_true", help="start the workflow invocation (runs BigQuery jobs)")
  p.add_argument("--full-refresh", action="store_true", help="rebuild incremental tables from default_start_date")
  p.add_argument("--no-wait", action="store_true", help="don't poll until the run finishes")
  p.add_argument("--account", help="gcloud account to use")
  args = p.parse_args()

  v = g.load_tfvars(args.var_file)
  project, region = v["project_id"], v.get("region", "us-central1")
  if "instance_id" not in v:
    print(f"instance_id isn't set in {args.var_file}. Terraform requires it: instance_id = \"\" for one billing export.")
    return 2
  inst = v["instance_id"] or ""
  dash = f"-{inst.replace('_', '-')}" if inst else ""
  repo = f"projects/{project}/locations/{region}/repositories/ccm-dataform-repository{dash}"
  release = f"{repo}/releaseConfigs/ccm_core_release_config{'_' + inst if inst else ''}"
  sa = f"gsvc-ccm-toolkit{dash}@{project}.iam.gserviceaccount.com"
  base = "https://dataform.googleapis.com/v1beta1"
  gcp = g.Gcp(args.account)

  print(f"1. Compiling {release.split('/')[-1]} from Git...")
  comp = gcp.post(f"{base}/{repo}/compilationResults", {"releaseConfig": release})
  print(f"   {comp.get('name')} (commit {comp.get('resolvedGitCommitSha', 'unknown')})")
  if comp.get("compilationErrors"):
    print("   Compilation errors:")
    for e in comp["compilationErrors"][:20]:
      print(f"   - {e.get('path', '')}: {e.get('message', '')}")
    return 1
  actions = gcp.get(f"{base}/{comp['name']}:query").get("compilationResultActions", [])
  print(f"   {len(actions)} actions compiled, no errors.")
  if not args.execute:
    print("\nCompile only. Rerun with --execute (after the user approves) to start the pipeline.")
    return 0

  print(f"\n2. Starting the pipeline as {sa} (full refresh: {args.full_refresh})...")
  inv = gcp.post(f"{base}/{repo}/workflowInvocations", {
      "compilationResult": comp["name"],
      "invocationConfig": {"serviceAccount": sa, "fullyRefreshIncrementalTablesEnabled": args.full_refresh},
  })
  name = inv.get("name")
  print(f"   {name}")
  if args.no_wait:
    return 0
  state = inv.get("state", "RUNNING")
  started = time.time()
  while state not in ("SUCCEEDED", "FAILED", "CANCELLED"):
    time.sleep(15)
    if time.time() - started > 3000:  # refresh the token before it expires
      gcp = g.Gcp(args.account)
      started = time.time()
    state = gcp.get(f"{base}/{name}").get("state", "STATE_UNSPECIFIED")
    print(f"   [{time.strftime('%H:%M:%S')}] {state}")
  print("\n3. Action results:")
  for a in gcp.get(f"{base}/{name}:query").get("workflowInvocationActions", []):
    t = a.get("target", {})
    reason = a.get("failureReason", "")
    print(f"   [{a.get('state', '?')}] {t.get('schema')}.{t.get('name')}" + (f" -> {reason}" if reason else ""))
  return 0 if state == "SUCCEEDED" else 1


if __name__ == "__main__":
  sys.exit(main())
