# Example: Cost Nowcast (provisional hourly net cost)

Plain BigQuery SQL that **estimates hourly net cost before the Cloud Billing export settles**.
The export can lag usage by several hours, and CUD credits, SUDs and discounts can take up to
about 48 hours to land, so "whatever has been exported so far" understates recent hours.
This example blends what has been exported with each SKU's recent run rate and learned credit
factors. The result is a provisional cost per hour, at Project × SKU and at GKE namespace level,
that is close to the final cost hours before the export catches up.

It is aimed at **budget-burn dashboards and finance tracking** (refreshed hourly, favoring
accuracy). It also produces an `uncovered_on_demand_cost` column: CUD-eligible Compute Engine
usage above your resource commitments, which is a signal for spend-based CUD purchases.

These files are an **example to adapt (proof of concept)**, not part of the Dataform pipeline.
Dataform only compiles `definitions/`, so nothing here runs automatically.

> **Status: proof of concept.** Validated only in a test environment with steady spend and
> no resource CUDs (see K8). Run file 00 and file 06 on your own export before relying on it.

## How it works

| State | Usage hour age | Estimated net cost |
| :--- | :--- | :--- |
| `SETTLED` | ≥ `settled_after_hours` (default 48) | Observed net (final) |
| `MATURING` | ≥ `maturing_after_hours` (default 12) | Observed gross + estimated credits |
| `RECENT` | younger, observed ≥ run rate | Observed gross + estimated credits |
| `RECENT_FILLED` | younger, not exported yet or below run rate | Run-rate gross + estimated credits |

- **Run-rate floor.** For hours that are still arriving, estimated gross = `GREATEST(observed, key run rate)`.
  - The run rate is the **median** hourly gross of the project × SKU × region over the last `run_rate_hours` (default 6) matured hours, counting idle hours as 0.
  - Using the median keeps periodic batch spikes out of the floor.
- **Resource CUDs are commitment-aware.**
  - Committed quantity comes from `Commitment v1:` fee SKUs, plus optional rows in `cud_commitments_override`.
  - Coverage = min(1, committed ÷ eligible usage), shared across the billing account.
  - Usage above the commitment is billed at on-demand price and reported as `uncovered_on_demand_cost`. A flat net ÷ gross ratio would hide exactly those spikes.
- **Other credits** (SUD, negotiated discounts, spend-based CUDs, promotions) use credit ÷ gross factors learned from settled hours. Fallback order: project+SKU+region, then the key's own recent credits, then SKU, then service.
- **Backtesting.** `tvf_export_hourly(as_of, …)` only reads rows with `export_time <= as_of`, so any past moment can be replayed and scored against what those hours finally cost.

## Files (run in order)

| File | Creates | Notes |
| :--- | :--- | :--- |
| `00 - Measure export latency and settlement (run first).sql` | — (read-only) | Six queries (P0-1 … P0-6): first-arrival lag, settlement curve, credit timing by type, top network SKUs, GKE mode/labels, namespace lag. **Use the output to set `nowcast_config` (K1).** |
| `01 - Setup dataset, config, and tables.sql` | Dataset, `nowcast_config`, `cud_commitments_override`, `nowcast_snapshots` | One config row; change it with `UPDATE`, not by editing SQL. |
| `02 - Export hourly function.sql` | `tvf_export_hourly`, `vw_export_freshness` | The export as it looked at any `as_of`, plus CUD bucket classification. |
| `03 - Project x SKU nowcast function.sql` | `tvf_nowcast_project_sku(as_of)` | The core estimate. |
| `04 - Namespace nowcast function.sql` | `tvf_nowcast_namespace(as_of)` | Needs the **detailed** export with GKE cost allocation. Unlabeled cluster cost goes to a `cluster-shared (not namespace-attributed)` bucket. |
| `05 - Hourly refresh (schedule hourly).sql` | `nowcast_hourly_project_sku`, `nowcast_hourly_namespace`, LIVE rows in `nowcast_snapshots` | **Schedule hourly** (BigQuery scheduled query). Dashboards read these two tables. |
| `06 - Backtest and accuracy.sql` | BACKTEST rows in `nowcast_snapshots`, `vw_nowcast_accuracy` | Replays 7 days and scores nowcast vs. naive by hours since usage. Re-run after any config change. |
| `07 - Budget burn view.sql` | `vw_budget_burn` | Month-to-date estimated vs. naive net, amount not yet visible in the export, run rate and projected month end. |

## Placeholders

Find and replace these in every file before running:

| Placeholder | Meaning |
| :--- | :--- |
| `{{PROJECT_ID}}` | Project that hosts the nowcast dataset |
| `{{NOWCAST_DATASET}}` | New dataset for these objects (file 01 creates it) |
| `{{LOCATION}}` | BigQuery location of the billing export datasets (for example `US`). Must match. |
| `{{STANDARD_EXPORT}}` | `project.dataset.gcp_billing_export_v1_XXXXXX_XXXXXX_XXXXXX` |
| `{{DETAILED_EXPORT}}` | `project.dataset.gcp_billing_export_resource_v1_XXXXXX_XXXXXX_XXXXXX` |

## Getting started

1. Run each query in **file 00** and save the output.
2. Run files **01–05** and **07**.
3. Set `nowcast_config` from the file 00 output (K1).
4. Run **file 06** and check `vw_nowcast_accuracy`:
   - In the `2) 3-6h` and `3) 6-12h` buckets, compare `est_bias` and `est_pct_within_5pct` with the naive columns.
   - The proof-of-concept goal is ±5% of final cost at 6 hours, at the account-hour level.
5. Schedule **file 05** hourly. After 5 days, `vw_nowcast_accuracy` also scores the LIVE snapshots.
6. *Optional:* test the CUD model by inserting a synthetic commitment into `cud_commitments_override`, then **delete it**. Overrides are added on top of real commitments and would distort the estimates.

Results from the test environment (backtest, account-hour level):

| Hours since usage | Nowcast bias | Naive bias | Hours within ±5% (nowcast / naive) |
| :--- | :--- | :--- | :--- |
| 0–3 | +0.5% | −99.7% | 79% / 0% |
| 3–6 | +0.8% | −80.5% | 89% / 2% |
| 6–12 | +0.4% | −10.2% | 95% / 79% |

## Caveats: review before relying on results

Each file repeats the caveats that apply to it in its header. Spots that need review are
marked inline with `[REVIEW REQUIRED - Kn]`.

| ID | Caveat | Where |
| :--- | :--- | :--- |
| **K1** | **Config defaults need calibrating on your export.** The defaults (`settled_after_hours` 48, `maturing_after_hours` 12, `run_rate_hours` 6) were measured where there were no resource CUDs. Set them from file 00: `maturing_after_hours` is when ~97% of gross is visible; `settled_after_hours` is when ~99.5% of net, including CUD credits, is visible. Then re-run file 06. | 00, 01, 03 |
| **K2** | **Limits of the run-rate floor.** (a) A SKU that stops or shrinks within the last `maturing_after_hours` is still floored at its run rate until its hours mature, so it is overestimated. (b) A spike that hasn't been exported yet is invisible, so it is underestimated; catching it needs near-real-time usage metrics, a planned follow-up. (c) Keys with fewer than 3 matured hours of history (for example a project launched in the last ~15 hours) show only what has been exported. | 03, 04 |
| **K3** | **CUD bucket parsing and coverage are simplified.** Buckets (machine series × Core/RAM × region) are parsed from SKU descriptions. Spot, preemptible, extended-memory and sole-tenancy SKUs are excluded. Coverage is shared proportionally across the billing account. Custom-machine priority and prioritized attribution are not modeled. The latest commitment fee quantity is carried forward until new fee rows land. | 02, 03 |
| **K4** | **Credit factors are learned, not looked up.** Factors come from the last `factor_lookback_days` (28) of settled hours. New keys borrow their own recent observed credits, so late-landing credits (for example SUDs) are underestimated until they have settled history. Big pricing or contract changes take up to 28 days to work through. | 03 |
| **K5** | **Namespace cost follows GKE cost allocation.** It needs the detailed export with cost allocation on. Cost is attributed by resource **requests**. Credits are allocated to namespaces in proportion to gross cost, using the ratio from the project × SKU estimate. Cluster fees, boot disks, licenses and network land in `cluster-shared`. | 04 |
| **K6** | **Net cost definition.** This example works at hourly grain from the raw export, so it can't read CCM's `vw_gcp_billing_export_daily_summary.total_net_cost`. It uses cost + **all** credits (tax rows excluded), which is **not** the same as the toolkit's current `total_net_cost` (that includes only some credit types). Compare totals with that in mind, and align file 02 once your organization settles on one definition. | 02, 06, 07 |
| **K7** | **The budget-burn projection is a simple run rate:** the average of the last 72 complete hours of estimated net. Swap in a real forecast for finance-grade projections. Months follow US/Pacific time. | 07 |
| **K8** | **Only validated in a test environment** with steady spend and no resource CUDs. Spikier spend will show higher error. Check `vw_nowcast_accuracy` on your data (file 06) before relying on it. | 06, README |
| **K9** | **Query cost.** Each hourly refresh scans about 35 days of the standard export (for credit factors) and 6 days of the detailed export, both partition-pruned. The file 06 backtest runs 29 replays. Check bytes processed on the first run; reduce the windows if needed. | 05, 06 |

## Adopting it later

- **Dashboards:** point them at `nowcast_hourly_project_sku`, `nowcast_hourly_namespace` and `vw_budget_burn`.
  - Filter or colour by `state` and `confidence` so provisional hours are visibly different.
- **Dataform:**
  - The table functions become `type: "operations"` `.sqlx` files.
  - File 05 becomes an incremental or table action on an hourly schedule.
  - Replace fully qualified names with `${ref(...)}`.
- **Alerting:** `uncovered_on_demand_cost` and hour-over-hour changes in `estimated_net` can feed anomaly rules. A near-real-time (minute-level) variant based on Cloud Monitoring usage metrics is a planned follow-up.
