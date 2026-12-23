# Caveats (CCM toolkit)

| # | Caveat | Effect | Workaround |
| :--- | :--- | :--- | :--- |
| 1 | **The billing export lags.** Rows for a day keep arriving for 1-3 hours after midnight UTC; credits (CUD offsets, some discounts) can arrive up to about 2 days later | The last 1-2 usage dates are incomplete and change on later runs | Treat the last 2 days as provisional. Each run reloads the last partition and recomputes touched dates |
| 2 | **Usage dates follow `time_zone`** | Daily totals differ from UTC-day reports (the console's billing reports use the billing account's time zone) | Compare weekly or monthly totals, or the same time zone |
| 3 | **Changing `time_zone`, `default_start_date` or label keys** needs a full refresh | Incremental runs don't rewrite old dates or add columns | `run_pipeline.py --execute --full-refresh`, after approval; it reads the export from `default_start_date` |
| 4 | **Full refresh cost** | Reads every export partition since `default_start_date` | Dry-run first (preflight), and schedule it off-hours. With reservations it uses slots instead of on-demand bytes |
| 5 | **One run at a time** (run lock) | A failed run blocks the next until it's closed: right away with BigQuery User, otherwise after `stale_run_timeout_minutes` | See troubleshoot: run lock |
| 6 | **Daily schedule only** | Running more often than daily re-reads the last partition each time | v2.0.0 plans partition-change loading for any schedule |
| 7 | **Net cost excludes promotions** | Doesn't match "cost after all credits" in the console | Add `total_promotion` back when needed; it's its own column |
| 8 | **Subscriptions and invoice rows** (`Marketplace`, `Support`, `Chronicle`, `Invoice`) are excluded from `project_daily_spend` | Project totals there are lower than the bill | Use `vw_gcp_billing_export_daily_summary` for full totals |
| 9 | **Same location everywhere** | The output dataset must be in the export's location, and all instances in one location | Choose `location` from the preflight |
| 10 | **Dataform compiles from Git** | Local edits do nothing until pushed. One `workflow_settings.yaml` per branch, and the release config overrides only a few of its values (not the dataset, start date, time zone or hook) | One branch per deployment (each environment and each instance) when several share a repository |
| 11 | **Recommender export freshness** | Recommendations are as fresh as the daily Recommender export; savings are Recommender's projection (often at list prices) | — |
| 12 | **Azure path** (`enable_azure`) | Less exercised than the Google Cloud path | Test with your Azure export before relying on it |
| 13 | **Development workspace runs write to suffixed datasets.** Workspace compilations use `schema_suffix = environment` | A run started from a development workspace writes to `ccm_toolkit[_<instance_id>]_<environment>` (for example `ccm_toolkit_np`), not the deployment's dataset | Use the release and workflow configs (or `run_pipeline.py`) for real runs. Delete leftover suffixed datasets after testing (a change: ask first) |
