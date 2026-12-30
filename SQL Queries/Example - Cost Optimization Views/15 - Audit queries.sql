/* =====================================================================================
   15 - Audit queries: one query per tab of the results workbook
   -------------------------------------------------------------------------------------
   Read-only. Run after files 01-14. Each query fills one tab of the results workbook; the "-- TAB:" line
   above it names the tab. To fill a tab: run the query in the BigQuery console, then use Save results >
   Copy to clipboard and paste it at cell A1 of the tab, keeping the column headers. For large results (T06),
   use Save results > CSV (local file), then File > Import > Upload > Replace current sheet in the tab.

   Before you start: materialize the per-resource cost (file 02, optional block, steps a and b). The queries
   below then read a small daily table instead of the detailed export, which makes them faster and cheaper
   [B1]. Switch back to live data afterwards (step c) if you like.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}, {{STANDARD_EXPORT}}, {{DETAILED_EXPORT}},
                 {{RECOMMENDER_DATASET}}

   Skipped an optional file? Skip its tabs: T15 needs file 08 (Bigtable metrics table), and T17 needs file 09
   with the GKE autoscaler tables.

   Window: the last 30 days (usage dates in {{TIME_ZONE}}), the same as the recommendation views. "_30d"
   columns are totals over that window; "monthly" columns are scaled to 30.4 days.

   Cost: every query reads the pack's views, which read the last ~35 days of the billing exports (or the
   materialized table). T01, T10 and T14 also read the exports directly, for a few days each. The README lists
   the scan size of each view. Check a query's size in the console's query validator before running it.
   ===================================================================================== */

-- TAB: T01 Export health
-- Are the billing and Recommender exports live, and do the standard and detailed exports agree?
-- status: OK; STALE = older than expected (billing: 1 day, Recommender: 3 days); MISSING = no data found;
-- CHECK = the two exports differ by more than 0.5%.
WITH fresh AS (
  SELECT 'Standard billing export' AS check_name, MAX(export_time) AS newest_data, 1 AS max_days_old
  FROM `{{STANDARD_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 3 DAY)
  UNION ALL
  SELECT 'Detailed billing export', MAX(export_time), 1
  FROM `{{DETAILED_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 3 DAY)
  UNION ALL
  SELECT 'Recommender export (recommendations_export)', TIMESTAMP(PARSE_DATE('%Y%m%d', MAX(partition_id))), 3
  FROM `{{RECOMMENDER_DATASET}}.INFORMATION_SCHEMA.PARTITIONS`
  WHERE table_name = 'recommendations_export' AND REGEXP_CONTAINS(partition_id, r'^[0-9]{8}$')
),
agreement AS (
  SELECT
    (SELECT SUM(gross_cost) FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily`
     WHERE usage_date BETWEEN DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
                          AND DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 3 DAY)) AS standard_gross,
    (SELECT SUM(gross_cost) FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
     WHERE usage_date BETWEEN DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
                          AND DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 3 DAY)) AS detailed_gross
)
SELECT
  check_name,
  newest_data,
  DATE_DIFF(CURRENT_DATE(), DATE(newest_data), DAY) AS days_old,
  CAST(NULL AS FLOAT64) AS value,
  CASE WHEN newest_data IS NULL THEN 'MISSING'
       WHEN DATE_DIFF(CURRENT_DATE(), DATE(newest_data), DAY) > max_days_old THEN 'STALE'
       ELSE 'OK' END AS status
FROM fresh
UNION ALL
SELECT
  'Detailed vs standard export: gross cost difference in % (settled days of the last 30)',
  NULL,
  NULL,
  ROUND(100 * SAFE_DIVIDE(detailed_gross - standard_gross, standard_gross), 3),
  IF(ABS(IFNULL(SAFE_DIVIDE(detailed_gross - standard_gross, standard_gross), 1)) <= 0.005, 'OK', 'CHECK')
FROM agreement;

-- TAB: T02 Owner coverage
-- How much of the last 30 days' net cost reaches a FinOps member, by mapping status (check 3b of file 03).
SELECT
  IFNULL(o.mapping_status, IF(d.project_id IS NULL, 'NO_PROJECT (account-level charges)', 'PROJECT_NOT_IN_TABLE')) AS mapping_status,
  COUNT(DISTINCT d.project_id) AS projects,
  ROUND(SUM(d.net_cost), 2) AS net_cost_30d,
  ROUND(100 * SAFE_DIVIDE(SUM(d.net_cost), SUM(SUM(d.net_cost)) OVER ()), 1) AS pct_of_net_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily` AS d
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE d.usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY mapping_status
ORDER BY net_cost_30d DESC;

-- TAB: T03 Unmapped projects
-- The 100 most expensive projects whose cost doesn't reach a FinOps member, last 30 days.
SELECT
  d.project_id,
  ANY_VALUE(d.project_name) AS project_name,
  IFNULL(ANY_VALUE(o.mapping_status), 'PROJECT_NOT_IN_TABLE') AS mapping_status,
  ANY_VALUE(o.service_integration_name) AS service_integration_name,
  ANY_VALUE(o.sbo_name) AS sbo_name,
  ROUND(SUM(d.net_cost), 2) AS net_cost_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily` AS d
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE d.usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  AND d.project_id IS NOT NULL
  AND IFNULL(o.mapping_status, 'PROJECT_NOT_IN_TABLE') != 'MAPPED'
GROUP BY d.project_id
ORDER BY net_cost_30d DESC
LIMIT 100;

-- TAB: T04 Summary by service
-- Findings, estimated monthly savings and current monthly cost per service x category x source. Savings of
-- different rows can overlap [X1]: read them per service, not as one grand total.
SELECT service, category, source, findings, projects, est_monthly_savings, current_monthly_cost, as_of
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_summary`
ORDER BY est_monthly_savings DESC NULLS LAST, current_monthly_cost DESC NULLS LAST;

-- TAB: T05 Summary by owner
-- The same per service budget owner (SBO) and FinOps member.
SELECT sbo_name, finops_member, service, findings, cost_findings, est_monthly_savings, current_monthly_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_summary_by_owner`
ORDER BY est_monthly_savings DESC NULLS LAST, current_monthly_cost DESC NULLS LAST;

-- TAB: T06 All findings
-- Every finding, largest savings first, then largest current cost. Capped at 5,000 rows for the sheet.
SELECT
  service, category, rule, source, project_id, sbo_name, finops_member, service_name, environment,
  location, resource_type, resource_label, current_value, recommended_value, unit,
  ROUND(est_monthly_savings, 2) AS est_monthly_savings,
  ROUND(current_monthly_cost, 2) AS current_monthly_cost,
  utilization_summary, details, price_basis, cud_covered, as_of
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommendations`
ORDER BY est_monthly_savings DESC NULLS LAST, current_monthly_cost DESC NULLS LAST
LIMIT 5000;

-- TAB: T07 Network by class
-- Network cost by traffic class, last 30 days, and the last 7 complete days against the 7 before. Large OTHER
-- or OTHER_DATA_TRANSFER rows are SKU names the classification doesn't know yet [N1].
SELECT
  egress_class,
  billing_service,
  network_tier,
  COUNT(DISTINCT project_id) AS projects,
  ROUND(SUM(usage_gib), 1) AS gib_30d,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(100 * SAFE_DIVIDE(SUM(net_cost), SUM(SUM(net_cost)) OVER ()), 1) AS pct_of_network_cost,
  ROUND(SUM(IF(usage_date BETWEEN DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 7 DAY)
                              AND DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 1 DAY), net_cost, 0)), 2) AS net_cost_last_7d,
  ROUND(SUM(IF(usage_date BETWEEN DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 14 DAY)
                              AND DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 8 DAY), net_cost, 0)), 2) AS net_cost_prior_7d,
  APPROX_TOP_SUM(sku_description, GREATEST(IFNULL(gross_cost, 0), 0), 1)[SAFE_OFFSET(0)].value AS top_sku
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY egress_class, billing_service, network_tier
HAVING net_cost_30d != 0 OR gib_30d > 0
ORDER BY net_cost_30d DESC;

-- TAB: T08 Network daily by class
-- Daily network cost per class over the views' 35 days. Chart it (date x class) to spot spikes; the newest day
-- or two are still filling in.
SELECT usage_date, egress_class, ROUND(SUM(usage_gib), 1) AS gib, ROUND(SUM(net_cost), 2) AS net_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily`
GROUP BY usage_date, egress_class
ORDER BY usage_date, egress_class;

-- TAB: T09 Network top lines
-- The 200 largest network cost lines of the last 30 days (project x class x resource x SKU), with the owner.
-- '(no resource name)' is cost billing doesn't tie to a resource [N3].
SELECT
  n.project_id,
  ANY_VALUE(o.sbo_name) AS sbo_name,
  ANY_VALUE(o.finops_member) AS finops_member,
  n.egress_class,
  n.billing_service,
  n.resource_kind,
  IFNULL(n.resource_name, '(no resource name)') AS resource_name,
  n.region,
  n.sku_description,
  ROUND(SUM(n.usage_gib), 1) AS gib_30d,
  ROUND(SUM(n.net_cost), 2) AS net_cost_30d,
  COUNT(DISTINCT n.usage_date) AS days_billed,
  MAX(n.usage_date) AS last_billed
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily` AS n
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE n.usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY n.project_id, n.egress_class, n.billing_service, n.resource_kind, resource_name, n.region, n.sku_description
HAVING net_cost_30d > 0
ORDER BY net_cost_30d DESC
LIMIT 200;

-- TAB: T10 Network top hours
-- The 200 most expensive hour x SKU x resource network rows of the last 7 days, all projects and classes, from
-- file 05's function (hourly, straight from the detailed export; usage_hour_local is in {{TIME_ZONE}}). To dig
-- into one spike, run the call in its NETWORK_COST_SPIKE finding's details (tab T06) or file 05's example C2.
SELECT
  s.usage_hour_local,
  s.project_id,
  o.sbo_name,
  s.egress_class,
  s.network_tier,
  s.billing_service,
  s.sku_description,
  s.resource_kind,
  IFNULL(s.resource_name, '(no resource name)') AS resource_name,
  s.region,
  s.zone,
  ROUND(s.usage_gib, 3) AS gib,
  ROUND(s.net_cost, 4) AS net_cost,
  ROUND(s.hour_net_cost, 2) AS hour_net_cost_all_rows,
  s.pct_of_window_cost,
  s.rank_in_window
FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`(NULL, TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY), CURRENT_TIMESTAMP(), NULL) AS s
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o ON o.project_id = s.project_id
ORDER BY s.rank_in_window
LIMIT 200;

-- TAB: T11 Compute mix
-- Compute Engine cost outside GKE, last 30 days, by usage type, machine series and pricing model, with the
-- share covered by CUD and sustained-use credits.
SELECT
  usage_type, machine_family, pricing_model,
  COUNT(DISTINCT project_id) AS projects,
  COUNT(DISTINCT resource_name) AS resources,
  ROUND(SUM(gross_cost), 2) AS gross_cost_30d,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(100 * SAFE_DIVIDE(0 - SUM(cud_credits), SUM(gross_cost)), 1) AS cud_pct,
  ROUND(100 * SAFE_DIVIDE(0 - SUM(sud_credits), SUM(gross_cost)), 1) AS sud_pct,
  ROUND(SAFE_DIVIDE(SUM(vcpu_hours), 24 * COUNT(DISTINCT usage_date)), 1) AS avg_vcpus
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY usage_type, machine_family, pricing_model
ORDER BY net_cost_30d DESC;

-- TAB: T12 Top VMs
-- The 100 most expensive VMs outside GKE (core, RAM, GPU, local SSD and licenses), last 30 days, with the owner.
SELECT
  c.project_id,
  ANY_VALUE(o.sbo_name) AS sbo_name,
  ANY_VALUE(o.finops_member) AS finops_member,
  c.region,
  c.resource_name,
  STRING_AGG(DISTINCT c.machine_family, ', ') AS machine_family,
  STRING_AGG(DISTINCT c.pricing_model, ', ') AS pricing_model,
  ROUND(SUM(c.net_cost), 2) AS net_cost_30d,
  ROUND(SAFE_DIVIDE(SUM(c.vcpu_hours), 24 * COUNT(DISTINCT c.usage_date)), 1) AS avg_vcpus,
  COUNT(DISTINCT c.usage_date) AS days_billed,
  MAX(c.usage_date) AS last_billed
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily` AS c
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE c.usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  AND c.resource_kind = 'VM'
GROUP BY c.project_id, c.region, c.resource_name
ORDER BY net_cost_30d DESC
LIMIT 100;

-- TAB: T13 Commitment utilization
-- Each commitment pool over its settled days in the last 30: committed and used amounts, utilization, fees and
-- unused fees per month, and eligible usage left on demand next to it (file 07, query 7a).
SELECT
  pool_key, commitment_type, pricing_model, commitment_label, region, unit, project_id,
  COUNT(*) AS settled_days,
  ROUND(AVG(committed_avg), 2) AS committed_avg,
  ROUND(AVG(used_avg), 2) AS used_avg,
  ROUND(100 * SAFE_DIVIDE(SUM(committed_cost) - SUM(idle_cost), SUM(committed_cost)), 1) AS utilization_pct,
  ROUND(SUM(committed_cost) * 30.4 / COUNT(*), 2) AS monthly_fee,
  ROUND(SUM(idle_cost) * 30.4 / COUNT(*), 2) AS monthly_unused_fee,
  ROUND(SUM(uncovered_cost) * 30.4 / COUNT(*), 2) AS monthly_on_demand_next_to_it
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_commitment_utilization`
WHERE is_settled
GROUP BY pool_key, commitment_type, pricing_model, commitment_label, region, unit, project_id
ORDER BY monthly_unused_fee DESC;

-- TAB: T14 Commitment coverage
-- Where Compute Engine vCPU and RAM run without a commitment: account-wide (GKE nodes included) coverage per
-- series x vCPU/RAM x region, last 30 days, from the standard export (file 07, query 7b). covered = CUD credits
-- (resource and legacy spend-based) or usage billed under a spend-based CUD; on-demand cost is before
-- sustained-use discounts.
SELECT
  series, resource, region,
  ROUND(SUM(cost) * 30.4 / COUNT(DISTINCT DATE(usage_start_time, '{{TIME_ZONE}}')), 2) AS monthly_cost,
  ROUND(100 * SAFE_DIVIDE(SUM(covered), SUM(cost)), 1) AS covered_pct,
  ROUND((SUM(cost) - SUM(covered)) * 30.4 / COUNT(DISTINCT DATE(usage_start_time, '{{TIME_ZONE}}')), 2) AS monthly_on_demand
FROM (
  SELECT
    usage_start_time,
    COALESCE(REGEXP_EXTRACT(sku.description, r'^([A-Z][0-9]+[A-Z]?)\b'),
             IF(REGEXP_CONTAINS(sku.description, r'^Custom (Extended )?Instance '), 'N1', NULL),
             IF(REGEXP_CONTAINS(sku.description, r'(?i)^Compute optimized '), 'C2', NULL), 'OTHER') AS series,
    IF(REGEXP_CONTAINS(LOWER(sku.description), r'\b(core|cpu)\b'), 'vCPU', 'RAM') AS resource,
    COALESCE(NULLIF(location.region, ''), 'global') AS region,
    cost,
    IF(IFNULL(consumption_model.description, 'Default') NOT IN ('Default', ''), cost,
       LEAST(cost, -(SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
                     WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE')))) AS covered
  FROM `{{STANDARD_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 33 DAY)
    AND usage_start_time >= TIMESTAMP(DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY), '{{TIME_ZONE}}')
    AND service.description = 'Compute Engine'
    AND REGEXP_CONTAINS(LOWER(sku.description), r'\b(core|cpu|ram)\b')
    AND NOT REGEXP_CONTAINS(LOWER(sku.description), r'^commitment|preemptible|spot|free tier|licen')
    AND cost > 0
)
GROUP BY series, resource, region
HAVING monthly_cost > 0
ORDER BY monthly_on_demand DESC;

-- TAB: T15 Bigtable clusters
-- Each Bigtable cluster, last 30 days: nodes, CPU and storage use from the metrics table, net cost from billing,
-- and how well the two match (needs file 08).
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  instance_id,
  cluster_id,
  zone,
  STRING_AGG(DISTINCT match_status, ', ') AS match_status,
  COUNTIF(metric_rows > 0) AS days_with_metrics,
  LOGICAL_OR(is_autoscaling_enabled) AS autoscaled,
  ROUND(AVG(node_count), 1) AS avg_nodes,
  MAX(min_node_count) AS min_nodes,
  MAX(max_node_count) AS max_nodes,
  ROUND(MAX(recommended_node_count), 1) AS max_recommended_nodes,
  ROUND(100 * AVG(cpu_load), 1) AS avg_cpu_pct,
  ROUND(100 * MAX(cpu_load_hottest_node_high_granularity), 1) AS max_hottest_node_pct,
  ROUND(100 * MAX(storage_utilization), 1) AS max_storage_pct,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SAFE_DIVIDE(SUM(node_net_cost), SUM(node_hours)), 4) AS net_price_per_node_hour
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_daily`
WHERE ds >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, instance_id, cluster_id, zone
ORDER BY net_cost_30d DESC NULLS LAST;

-- TAB: T16 GKE allocation
-- Where each cluster's money goes, last 30 days: namespaces, idle capacity (kube:unallocated = allocatable node
-- capacity no Pod requested), system overhead, cluster fees, and cost that cost allocation doesn't split.
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  cluster_name,
  allocation,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(100 * SAFE_DIVIDE(SUM(net_cost), SUM(SUM(net_cost)) OVER (PARTITION BY project_id, cluster_name)), 1) AS pct_of_cluster
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, cluster_name, allocation
ORDER BY project_id, cluster_name, net_cost_30d DESC;

-- TAB: T17 GKE workloads
-- Workloads with requested cost (cost allocation) and the autoscaler's recommended request per replica, most
-- expensive first (needs file 09 with the autoscaler tables). The workload cost columns repeat on each container
-- row; is_workload_cost_row marks one row per workload. Requests per replica aren't in the billing data, so the
-- two can't be compared one to one yet [G7].
SELECT
  project_id, location, cluster_name, namespace, controller_kind, controller_name, container_name,
  match_status, workload_type, node_pools,
  reco_days, last_reco_date,
  ROUND(rec_cpu_cores, 3) AS rec_cpu_cores_per_replica,
  ROUND(rec_memory_gib, 3) AS rec_memory_gib_per_replica,
  ROUND(avg_requested_cores, 2) AS workload_avg_requested_cores,
  ROUND(avg_requested_gib, 2) AS workload_avg_requested_gib,
  ROUND(workload_monthly_net_cost, 2) AS workload_monthly_net_cost,
  is_workload_cost_row,
  last_cost_date
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_workloads`
ORDER BY workload_monthly_net_cost DESC NULLS LAST, cluster_name, namespace, controller_name, container_name
LIMIT 500;

-- TAB: T18 Storage buckets
-- The 100 most expensive buckets, last 30 days: storage, operations and other fees, with the owner.
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  bucket,
  ANY_VALUE(location) AS location,
  ANY_VALUE(location_type) AS location_type,
  STRING_AGG(DISTINCT storage_class, ', ') AS storage_classes,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(IF(cost_type = 'STORAGE', net_cost, 0)), 2) AS storage_net_30d,
  ROUND(SUM(IF(cost_type IN ('CLASS_A_OPS', 'CLASS_B_OPS'), net_cost, 0)), 2) AS operations_net_30d,
  ROUND(SUM(IF(cost_type NOT IN ('STORAGE', 'CLASS_A_OPS', 'CLASS_B_OPS'), net_cost, 0)), 2) AS other_fees_net_30d,
  ROUND(SUM(IF(cost_type = 'STORAGE', gib_month, 0)) * 30.4 / COUNT(DISTINCT usage_date), 0) AS gib_stored_avg
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, bucket
ORDER BY net_cost_30d DESC
LIMIT 100;

-- TAB: T19 Logging by project
-- The 100 projects with the most Cloud Logging cost, last 30 days: GiB ingested, ingestion and retention cost.
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  ROUND(SUM(IF(cost_type = 'INGESTION', gib, 0)), 1) AS gib_ingested_30d,
  ROUND(SUM(IF(cost_type = 'INGESTION', net_cost, 0)), 2) AS ingestion_net_30d,
  ROUND(SUM(IF(cost_type = 'RETENTION', net_cost, 0)), 2) AS retention_net_30d,
  ROUND(SUM(IF(cost_type NOT IN ('INGESTION', 'RETENTION'), net_cost, 0)), 2) AS other_net_30d,
  COUNT(DISTINCT log_bucket) AS log_buckets
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id
ORDER BY ingestion_net_30d + retention_net_30d + other_net_30d DESC, gib_ingested_30d DESC
LIMIT 100;

-- TAB: T20 Pub-Sub resources
-- The 100 most expensive Pub/Sub topics and subscriptions, last 30 days, with their storage and backlog share.
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  resource_kind,
  resource_id,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(gib), 1) AS gib_30d,
  ROUND(SUM(IF(cost_type IN ('RETAINED_ACKED', 'TOPIC_RETENTION', 'SNAPSHOT', 'SUBSCRIPTION_BACKLOG'), net_cost, 0)), 2) AS storage_net_30d,
  ROUND(SUM(IF(cost_type = 'SUBSCRIPTION_BACKLOG', net_cost, 0)), 2) AS unacked_backlog_net_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, resource_kind, resource_id
ORDER BY net_cost_30d DESC
LIMIT 100;

-- TAB: T21 Spanner instances
-- Spanner instances, last 30 days: compute vs. storage vs. backup, and whether compute had CUD coverage.
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  instance_id,
  ANY_VALUE(location) AS location,
  ANY_VALUE(edition) AS edition,
  ROUND(SUM(compute_net_cost), 2) AS compute_net_30d,
  ROUND(SUM(storage_net_cost), 2) AS storage_net_30d,
  ROUND(SUM(backup_net_cost), 2) AS backup_net_30d,
  ROUND(SUM(other_net_cost), 2) AS other_net_30d,
  ROUND(SAFE_DIVIDE(SUM(compute_net_cost), SUM(storage_net_cost)), 1) AS compute_to_storage,
  LOGICAL_OR(cud_covered) AS cud_covered
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, instance_id
ORDER BY compute_net_30d DESC;

-- TAB: T22 Dataflow jobs
-- The 100 most expensive Dataflow job names, last 30 days: runs (job IDs), days, cost and vCPU-hours. Batch
-- pipelines that run often show up here even when each run is cheap.
SELECT
  project_id,
  ANY_VALUE(sbo_name) AS sbo_name,
  job_name,
  ANY_VALUE(job_type) AS job_type,
  COUNT(DISTINCT job_id) AS runs,
  COUNT(DISTINCT usage_date) AS days,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(IF(cost_type = 'VCPU', usage_amount, 0)), 1) AS vcpu_hours_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, job_name
ORDER BY net_cost_30d DESC
LIMIT 100;

-- TAB: T23 Recommender summary
-- What the latest Recommender snapshot recommends: ACTIVE recommendations by service, recommender and subtype,
-- with Google's projected monthly savings. is_stale = the snapshot is more than 3 days old.
SELECT
  service, recommender, recommender_subtype,
  COUNT(*) AS recommendations,
  COUNT(DISTINCT project_id) AS projects,
  ROUND(SUM(est_monthly_savings), 2) AS est_monthly_savings,
  ANY_VALUE(currency) AS currency,
  MIN(snapshot_date) AS snapshot_date,
  LOGICAL_OR(is_stale) AS is_stale
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender`
GROUP BY service, recommender, recommender_subtype
ORDER BY est_monthly_savings DESC NULLS LAST, recommendations DESC;
