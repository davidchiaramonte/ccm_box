# Example: Cost optimization views (BigQuery only)

Plain BigQuery SQL that turns the billing exports, the Recommender export and a few optional tables of your own into
cost optimization findings for **networking, Compute Engine, commitments, Bigtable, GKE, Cloud Storage, Cloud
Logging, Pub/Sub, Spanner and Dataflow**, without deploying anything: no Dataform, no Cloud Run, nothing on a
schedule. You get views and one table function in one dataset, plus one audit query per tab of a results workbook.

It's a short-term, read-only version of what the anomaly alerting toolkit's utilization module does with Cloud
Monitoring metrics (`vw_util_recommendations`). The output has the same first 28 columns, so a dashboard built on
it can switch to the deployed module later. Without metrics, rules that need utilization are billing-based proxies
with category `REVIEW` and no savings figure.

> [!NOTE]
> These files are an **example to adapt**. Nothing here runs on a schedule; every view reads the last ~35 days of
> billing data when you query it (or the daily table you materialize, see [Cost](#cost-and-speed)).

## What you get

| Object | What it is |
| :--- | :--- |
| `vw_co_recommendations` | Every finding in one shape (32 columns): billing rules, your metrics tables, and Recommender |
| `vw_co_summary`, `vw_co_summary_by_owner` | Findings, estimated monthly savings and current monthly cost per service, and per service budget owner |
| `vw_co_<service>_daily` (and `vw_co_gke_workloads`, `vw_co_commitment_utilization`, `vw_co_recommender`) | The per-service data behind the rules, for drill-down |
| `tvf_co_network_spike(project, start, end, class)` | Hourly network cost for any window: which hour, SKU and resource. File 05 adds who ran the BigQuery jobs in that window, and (optionally) audit and flow logs |
| `15 - Audit queries.sql` | One query per tab of the results workbook (T01 to T23) |

## Before you start

| Need | Used by | How to check |
| :--- | :--- | :--- |
| **Detailed (resource-level) billing export** and the **standard billing export** | All files | File 01, checks 2 and 3 |
| The pack's dataset in the **same location** as the exports | All files | BigQuery can't join across locations |
| **Recommender export** (Data Transfer Service, source "Recommender V1"), with a recent snapshot | File 13 | File 01, check 4. A stopped transfer leaves old rows: every row then reads `STALE` [R1] |
| **GKE cost allocation** on the clusters | File 09 | File 01, check 6. Without it, GKE cost isn't split by namespace or workload [G1] |
| Optional: a Bigtable metrics table (per day x cluster: nodes, CPU, storage, recommended nodes) | File 08 | Skip file 08 without it |
| Optional: GKE autoscaler recommendation table (daily percentiles of the recommended request per replica) | File 09 | Without it, see [GKE without an autoscaler table](#gke-without-an-autoscaler-table) |
| Optional: owner tables (project → service → budget owner → FinOps member) | File 03 | Without them, use the labels fallback at the end of file 03 |

**Permissions** for the person who runs the files:

- BigQuery Data Viewer on the export datasets, the Recommender dataset and the optional tables.
- BigQuery Data Editor on the pack's dataset (or the right to create it), and BigQuery Job User in the project
  that runs the queries.
- For file 05, query A: `bigquery.jobs.listAll` (BigQuery Resource Viewer) on the projects to inspect.

## Files (run in order)

| File | Creates | Notes |
| :--- | :--- | :--- |
| `01 - Setup and checks.sql` | The dataset | Read-only checks on the inputs: export freshness, standard vs. detailed, Recommender freshness, network cost without a resource name, GKE cost allocation, log datasets. Keep the results |
| `02 - Base views.sql` | `co_resource_cost_daily` (detailed export) and `co_project_daily` (standard export) | Net cost = cost + all credits except promotions. The optional block at the end materializes the detailed side [B1] |
| `03 - Owner mapping.sql` | `vw_co_project_owner` | Project → service → budget owner → FinOps member, plus data-quality checks. The labels fallback is commented at the end |
| `04 - Networking.sql` | `vw_co_networking_daily`, `vw_co_networking_recommendations` | Network cost by traffic class (egress_class) and 8 rules |
| `05 - Network spike investigation.sql` | `tvf_co_network_spike` | Hourly drill-down, BigQuery jobs in a window (who), optional log queries (commented) |
| `06 - Compute.sql` | `vw_co_compute_daily`, `vw_co_compute_recommendations` | Compute Engine outside GKE |
| `07 - Commitments.sql` | `vw_co_commitment_utilization`, `vw_co_commitment_recommendations` | Resource and spend-based CUDs, from the standard export (hourly) |
| `08 - Bigtable.sql` | `vw_co_bigtable_daily`, `vw_co_bigtable_recommendations` | Optional: needs the Bigtable metrics table |
| `09 - GKE.sql` | `vw_co_gke_daily`, `vw_co_gke_workloads`, `vw_co_gke_recommendations` | Needs GKE cost allocation and the autoscaler table |
| `10 - Cloud Storage.sql` | `vw_co_storage_daily`, `vw_co_storage_recommendations` | |
| `11 - Cloud Logging.sql` | `vw_co_logging_daily`, `vw_co_logging_recommendations` | |
| `12 - Pub-Sub, Spanner and Dataflow.sql` | `vw_co_{pubsub,spanner,dataflow}_daily` and `_recommendations` | |
| `13 - Recommender.sql` | `vw_co_recommender`, `vw_co_recommender_recommendations` | ACTIVE recommendations of the latest snapshot |
| `14 - Combined view.sql` | `vw_co_recommendations`, `vw_co_summary`, `vw_co_summary_by_owner` | Skipped file 08 or 09? Delete its line from the UNION. Check 14a must return no rows |
| `15 - Audit queries.sql` | — | One query per workbook tab |
| `Logging for network attribution (optional).md` | — | How to route audit and flow logs to one Log Analytics bucket, so file 05 can name who caused a transfer |

Each file starts with a header: what it creates, its rules and thresholds, and its caveats. Every view reads its
thresholds from a `settings` CTE at its top, with a comment per value: change them there.

## Placeholders

Find and replace these in every file before running:

| Placeholder | Meaning | Files |
| :--- | :--- | :--- |
| `{{PROJECT_ID}}` | Project that holds the pack's dataset | All |
| `{{DATASET}}` | The pack's dataset (for example `cost_optimization`) | All |
| `{{LOCATION}}` | BigQuery location of the exports and the dataset (for example `US`) | 01, 05 |
| `{{TIME_ZONE}}` | Time zone for usage dates (for example `America/Los_Angeles`) | 02 to 15 |
| `{{STANDARD_EXPORT}}` | Standard billing export, as `project.dataset.table` | 01, 02, 03, 07, 13, 15 |
| `{{DETAILED_EXPORT}}` | Detailed billing export, as `project.dataset.table` | 01, 02, 05, 15 |
| `{{RECOMMENDER_DATASET}}` | Dataset with `recommendations_export` and `insights_export`, as `project.dataset` | 01, 13, 15 |
| `{{ENV_LABEL_KEY}}` | Project label key that holds the environment (for example `env`) | 02, 03 |
| `{{PROJECTS_TABLE}}`, `{{SERVICE_CATALOG_TABLE}}`, `{{SBO_FINOPS_TABLE}}` | Owner tables (optional) | 03 |
| `{{BIGTABLE_METRICS_TABLE}}` | Bigtable metrics table (optional) | 08 |
| `{{GKE_RECO_DAILY_TABLE}}` | GKE autoscaler recommendations, daily (optional) | 09 |
| `{{LOG_DATASET}}` | Log Analytics linked dataset (optional; only file 05's commented section B) | 05 |

## How to run

- **BigQuery console:** open a file, replace the placeholders (Ctrl+H in the editor), and run it. The console runs
  the whole file as a script and shows each statement's result; you can also select one statement and run only that.
- **bq CLI:** replace the placeholders with `sed` and pipe the file in:

  ```bash
  sed -e 's/{{PROJECT_ID}}/my-project/g' -e 's/{{DATASET}}/cost_optimization/g' -e 's/{{LOCATION}}/US/g' \
      -e 's#{{TIME_ZONE}}#America/Los_Angeles#g' ... "02 - Base views.sql" \
    | bq query --use_legacy_sql=false --location=US
  ```

Run 01 to 14 in order (each service file needs 02 and 03; 14 needs every service file you kept). Then
materialize the per-resource cost (file 02's optional block, steps a and b; see [Cost and speed](#cost-and-speed))
and fill the workbook with file 15.

### GKE without an autoscaler table

`vw_co_gke_workloads` reads `{{GKE_RECO_DAILY_TABLE}}`. Without one, point the placeholder at an empty table with
the same columns, and the GKE views still work (WORKLOAD_RIGHTSIZING just returns nothing):

```sql
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.{{DATASET}}.gke_autoscaler_recommendations_daily_empty` (
  gke_autoscaler_recommendation_day_id STRING, usage_date DATE, project_id STRING, location STRING,
  cluster_name STRING, namespace STRING, container_name STRING, controller_api_group_name STRING,
  controller_kind STRING, controller_name STRING, metric STRING, unit STRING,
  metric_min FLOAT64, metric_max FLOAT64, metric_avg FLOAT64,
  p50 FLOAT64, p80 FLOAT64, p87 FLOAT64, p90 FLOAT64, p95 FLOAT64, p99 FLOAT64,
  source_ingested_at TIMESTAMP, ingested_at TIMESTAMP
);
```

## The output: `vw_co_recommendations`

```sql
as_of TIMESTAMP, service STRING, source STRING,            -- source: BILLING | MONITORING | RECOMMENDER
project_id STRING, environment STRING, owner_email STRING, department_name STRING,
location STRING, resource_type STRING, parent_id STRING, resource_id STRING, resource_label STRING,
rule STRING, category STRING,                               -- COST | PERFORMANCE | HYGIENE | REVIEW
current_value FLOAT64, recommended_value FLOAT64, unit STRING, utilization_summary STRING,
est_monthly_savings FLOAT64, current_monthly_cost FLOAT64, unit_price FLOAT64, price_basis STRING,
cud_covered BOOL, window_days INT64, hours_observed INT64, details STRING,
recommender_name STRING, recommender_subtype STRING,
sbo_name STRING, finops_member STRING, service_name STRING, service_class STRING   -- owner columns (file 03)
```

- **Window:** the last 30 days. Monthly figures = window total x 30.4 / days with cost.
- **Savings** are net, at the observed net unit price. `REVIEW` rows have no savings figure by design: they need an
  engineer's look. Rows on the same resource can describe the same saving: sum per service, not as a grand total
  [X1].
- **source:** `BILLING` (billing export rules), `MONITORING` (your metrics tables: Bigtable, GKE autoscaler) or
  `RECOMMENDER` (Google's Recommender, with Google's projected savings).
- **Owner columns:** `environment` = the `{{ENV_LABEL_KEY}}` project label, else the service class;
  `department_name` = `sbo_name`; `owner_email` = `finops_member` when it looks like an email.

## Rules

Thresholds are the defaults in each view's `settings` CTE, in the billing currency per month.

| Service | Rule | Category | Fires when (defaults) |
| :--- | :--- | :--- | :--- |
| networking | INTER_ZONE_HOTSPOT | REVIEW | A project's inter-zone transfer ≥ 100 |
| networking | INTER_REGION_HOTSPOT | REVIEW | A project's inter-region transfer (outside Cloud Storage) ≥ 100; top resources and routes |
| networking | INTERNET_EGRESS_TOP_TALKERS | REVIEW | A resource's internet egress ≥ 100 (top 10 per project), with Standard Tier and CDN notes |
| networking | NAT_DATA_PROCESSING | REVIEW | Cloud NAT data processing ≥ 50 per project and region, with the traffic Private Google Access could take |
| networking | STORAGE_NETWORK | REVIEW | A bucket's replication, multi-region and cross-region transfer ≥ 50 |
| networking | IDLE_IP_ADDRESS | COST / HYGIENE | A reserved static external IP not attached to anything (COST when unused all the time) |
| networking | NETWORK_COST_SPIKE | REVIEW | The last 7 complete days average ≥ 2x the median day of the 21 before (and ≥ +5/day); details hold the file 05 call |
| networking | HYBRID_LINKS | REVIEW | Interconnect, VPN and NCC charges ≥ 100 per project and region, against the traffic sent over them |
| compute | OLD_GENERATION_VMS | REVIEW | ≥ 100 of N1 or M1/M2 core and RAM per project, region and series |
| compute | LOW_CUD_COVERAGE | REVIEW | ≥ 500 on demand, under 50% CUD-covered, with a steady baseline |
| compute | SPOT_CANDIDATES | REVIEW | ≥ 10 short-lived on-demand VMs (≤ 3 days each), ≥ 200 in total |
| compute | PREMIUM_LICENSES | REVIEW | ≥ 100 per project and license (SQL Server, Windows, RHEL, SLES) |
| compute | DISK_AND_SNAPSHOT_GROWTH | REVIEW | ≥ 100 of disks or snapshots per project, growing ≥ 20%, mostly SSD, or snapshots ≥ the disks |
| commitment | UNDERUSED_COMMITMENT | COST | ≥ 10% of a commitment unused and ≥ 100 of unused fees |
| commitment | COVERAGE_GAP | REVIEW | ≥ 500 of eligible on-demand usage next to a resource commitment |
| bigtable | LOWER_MIN_NODES | COST | Autoscaled cluster at its minimum on ≥ 50% of days |
| bigtable | RAISE_MAX_NODES | PERFORMANCE | At its maximum (or wanting more) on ≥ 5% of days |
| bigtable | RESIZE_NODES | COST / PERFORMANCE / REVIEW | Manually scaled cluster sized away from its CPU and storage need |
| bigtable | HOT_NODE | PERFORMANCE | Hottest node ≥ 90% CPU on ≥ 2 days while the average stays low |
| gke | NODE_POOL_IDLE_CAPACITY | COST | kube:unallocated ≥ 20% of a node pool's split cost and ≥ 100; savings = 50% of it |
| gke | SYSTEM_OVERHEAD | REVIEW | kube:system-overhead ≥ 15% of a pool's split cost and ≥ 50 |
| gke | WORKLOAD_RIGHTSIZING | REVIEW | Top 10 workloads per cluster by requested cost (≥ 50) that have autoscaler recommendations |
| storage | COLDER_CLASS_CANDIDATE | COST / REVIEW | Standard-only bucket ≥ 1 TiB and ≥ 20, rarely read |
| storage | EARLY_DELETION_CHARGES | HYGIENE | Early-delete fees ≥ 10 |
| storage | RETRIEVAL_HEAVY_COLD_DATA | REVIEW | Retrieval fees ≥ 10 |
| storage | REPLICATION_COST | REVIEW | Dual- or multi-region storage ≥ 50 |
| storage | SOFT_DELETE | REVIEW | Soft-delete storage ≥ 10, where a SKU shows it |
| logging | INGESTION_HEAVY_PROJECT | REVIEW | A project's log ingestion ≥ 100 |
| logging | LONG_RETENTION | COST / REVIEW | A bucket's retention cost ≥ 10 (not `_Required`) |
| pubsub | RETAINED_ACKED_BYTES, TOPIC_RETENTION, SNAPSHOT_STORAGE | COST / REVIEW | That storage cost ≥ 10 |
| pubsub | SUBSCRIPTION_BACKLOG | REVIEW | Backlog storage (unacknowledged messages older than a day) ≥ 10 |
| spanner | SPANNER_COMPUTE_HEAVY | REVIEW | Compute ≥ 500 and ≥ 10x the storage cost |
| dataflow | DATAFLOW_EXPENSIVE_JOBS | REVIEW | A streaming job, or one billed on ≥ 7 days, at ≥ 500 |
| dataflow | STREAMING_ENGINE_SHARE | REVIEW | Streaming Engine data processing ≥ 40% of a job's cost and ≥ 100 |
| recommender | (the recommendation's subtype) | COST / PERFORMANCE / HYGIENE / REVIEW | Every ACTIVE recommendation of the latest snapshot; COST when Google projects savings |

## Cost and speed

Every view reads the last ~35 days of billing data when it's queried. BigQuery bills each table once per query,
however many views read it, so a query on `vw_co_recommendations` costs about the same as one on a single service
view. But the views run the base view's logic many times (once per rule), so slot time and duration grow with the
size of the detailed export.

**Materialize first on any account with real spend [B1].** The optional block at the end of file 02 copies the
per-resource daily cost to a table once (one scan of the detailed export) and points every view at it. Re-run its
step a to refresh (or schedule it as a daily scheduled query if you want it kept fresh), and step c to go back to
live data. Re-running file 02 also goes back to live data.

Measured in a small test account (37 days of the detailed export: 56 MiB of the columns used):

| | Live views | Materialized |
| :--- | :--- | :--- |
| One service view (`vw_co_<service>_*`) | 52-57 MiB | ~10-13 MiB (the daily table) |
| `vw_co_recommendations` (all services) | 66 MiB, ~90 s | 22 MiB, ~20-45 s |
| All 23 audit queries (file 15) | ~5 min | ~2 min |

Sizes scale with your detailed export: check a query's size with the console's query validator (or
`bq query --dry_run`) before running it. BigQuery also bills at least 10 MB per table a query references, which
dominates in a small account. `vw_co_commitment_*` and `vw_co_recommender` read the standard export (a few columns,
33-37 days), and `tvf_co_network_spike` reads only the partitions of the window you ask for.

## Results workbook

File 15 has one query per tab (T01 to T23); its `-- TAB:` lines are the tab names. Make a spreadsheet with a tab
per name, then for each query: run it, use **Save results > Copy to clipboard**, and paste at cell A1 of its tab.
For large results (T06 can have thousands of rows), use **Save results > CSV (local file)** and **File > Import >
Upload > Replace current sheet** instead. Tabs T15 and T17 need files 08 and 09. Materialize first (see
[Cost and speed](#cost-and-speed)): the workbook runs the combined view three times.

## Confirm before relying on the results

Each file's header lists all its caveats. Spots that need your review are marked inline with
`[REVIEW REQUIRED - <id>]`:

| ID | What to confirm | File |
| :--- | :--- | :--- |
| B2 | Network SKUs are matched by a regular expression on the SKU name; check that network spend doesn't show up under compute | 02 |
| O1 | Owner tables hold names, not emails; alerting by email or Slack needs a table of emails | 03 |
| N5 | Check a reserved IP (`gcloud compute addresses list --filter="status=RESERVED"`) before releasing it: some are kept on purpose | 04 |
| N6 | Interconnect ports are billed to the project that owns them (often a Shared VPC host), traffic to the sending projects | 04 |
| N10 | The network thresholds are generic: raise them for a large account | 04 |
| N15 | Flow-log bytes are sampled: the optional split of a VM's cost by destination is an estimate | 05 |
| C2 | OLD_GENERATION_VMS has no savings figure: N1's sustained-use discount closes most of the list-price gap | 06 |
| K1, K2 | GPU, local SSD and M1/M2 commitments aren't covered; legacy spend-based figures assume the default discounts | 07 |
| BT1, BT4, BT6 | Bigtable: the CPU peak factor (1.5), whether the hottest-node CPU is a daily mean or max, and the SKU classes | 08 |
| G3, G5 | GKE: SKU usage classes, and the autoscaler table's metric names and units | 09 |
| S1, L1, P1 | Run the cost-type example queries (10a, 11a, 12a, 12c, 12e) and check for OTHER rows | 10 to 12 |
| S6 | Cloud Storage operation counts assume the pricing unit is `count` | 10 |
| P2 | SUBSCRIPTION_BACKLOG is a billing hint: confirm with the subscription's metrics before deleting it | 12 |
| R1 | Re-enable a stopped Recommender transfer before acting on its rows | 13 |
| X1 | Savings of different rows can overlap: sum per service, not as a grand total | 14 |

## Adopting it later

- **Utilization metrics:** the anomaly alerting toolkit's utilization module collects Cloud Monitoring metrics
  and writes `vw_util_recommendations` with the same first 28 columns. Move a dashboard to it by switching the
  source; the REVIEW proxies here become COST rules with savings there.
- **Dataform:** each view becomes a `type: "view"` `.sqlx` file (replace fully qualified names with `${ref(...)}`),
  and the materialized `co_resource_cost_daily_t` becomes an incremental table.
