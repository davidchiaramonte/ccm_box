---
name: ccm-core-deploy
description: Deploys, redeploys, upgrades or reconfigures the Cloud Cost Management (CCM) toolkit in this repository (Dataform billing pipeline plus Terraform) into a Google Cloud project, confirming every setting and stopping for the user's approval before any change. Finds the billing and Recommender exports first, guides turning on a missing billing export, and can create the organization's Recommender export when there's none. Use when asked to deploy, install, set up, configure, upgrade or prepare tfvars for this repository, including prepare-only handoffs to CI, or to find, check or set up the billing or Recommender exports it reads.
---

This is a pointer so Claude Code can find the skill. Read `.agents/skills/ccm-core-deploy/SKILL.md` and follow it; that file and its `scripts/`, `references/` and `assets/` folders are the source of truth.
