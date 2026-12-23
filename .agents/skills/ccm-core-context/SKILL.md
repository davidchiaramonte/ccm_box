---
name: ccm-core-context
description: Explains how the Cloud Cost Management (CCM) toolkit works and why it was built that way (data flow, tables, run lock and incremental load, net cost definition, schedules, time zone, post-pipeline hook, recommendations, known caveats). Use for questions about this repository's architecture, design decisions, output tables or limitations, or before changing pipeline code.
---

# CCM toolkit: context

Answer from the references below. Cite the file and section, and say when something is a design choice and what the alternative was. Don't change anything from this skill.

| Reference | Covers |
| :--- | :--- |
| `references/architecture.md` | Components, data flow step by step, output tables, Terraform resources, schedules |
| `references/decisions.md` | Design decisions and their reasons: net cost, incremental load, run lock, time zone, schedules, history, hook, recommendations, labels |
| `references/caveats.md` | Known limitations and their workarounds |

Also useful:
- `CHANGELOG.md`: what changed per release and the upgrade steps
- `Design Docs/`: original pipeline and schema design
- `README.md`: the manual (non-Terraform) setup
- `deployment-profiles/*.md` (when present): one organization's values and decisions

**When changing pipeline code:**
- Net cost is defined only in `definitions/output/03_reporting_view.sqlx`; read it from `vw_gcp_billing_export_daily_summary`, never redefine it.
- Keep partition filters on every read of the export and of `usage_partitioned_billing_export`.
- Incremental tables don't add or drop columns, so label-key changes need a full refresh.
- Record user-visible changes in `CHANGELOG.md` with upgrade notes.
