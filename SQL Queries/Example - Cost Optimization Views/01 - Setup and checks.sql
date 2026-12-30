/* =====================================================================================
   01 - Setup and checks (run first)
   -------------------------------------------------------------------------------------
   1. Creates the dataset for the pack's views (a change; everything else in this file is read-only).
   2. Read-only checks on the inputs. Run each query on its own and keep the results: they explain
      what the later views can and can't show.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{LOCATION}}, {{STANDARD_EXPORT}}, {{DETAILED_EXPORT}},
                 {{RECOMMENDER_DATASET}}

   Each check scans only a few days of the exports (a few MB to a few GB, depending on the account's size).
   To see a query's scan size before running it, use the console's query validator (top right of the
   editor) or `bq query --dry_run`.
   ===================================================================================== */

-- 1. Dataset for the views. Use the same location as the billing export, or the views can't read it.
CREATE SCHEMA IF NOT EXISTS `{{PROJECT_ID}}.{{DATASET}}`
OPTIONS (location = '{{LOCATION}}', description = 'Cost optimization views (BigQuery only): see SQL Queries/Example - Cost Optimization Views');

-- 2. Are both billing exports live? newest_export_time should be from today (UTC); days_old > 1 means stale.
SELECT 'standard' AS export_type, MAX(export_time) AS newest_export_time,
       DATE_DIFF(CURRENT_DATE(), DATE(MAX(export_time)), DAY) AS days_old, COUNT(*) AS rows_last_3_days
FROM `{{STANDARD_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 3 DAY)
UNION ALL
SELECT 'detailed', MAX(export_time), DATE_DIFF(CURRENT_DATE(), DATE(MAX(export_time)), DAY), COUNT(*)
FROM `{{DETAILED_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 3 DAY);

-- 3. Do the two exports agree? Gross cost per usage day for the last 7 settled days; diff_pct should be ~0.
WITH s AS (
  SELECT DATE(usage_start_time) AS d, SUM(cost) AS cost FROM `{{STANDARD_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 12 DAY)
    AND DATE(usage_start_time) BETWEEN DATE_SUB(CURRENT_DATE(), INTERVAL 9 DAY) AND DATE_SUB(CURRENT_DATE(), INTERVAL 3 DAY)
  GROUP BY d
),
r AS (
  SELECT DATE(usage_start_time) AS d, SUM(cost) AS cost FROM `{{DETAILED_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 12 DAY)
    AND DATE(usage_start_time) BETWEEN DATE_SUB(CURRENT_DATE(), INTERVAL 9 DAY) AND DATE_SUB(CURRENT_DATE(), INTERVAL 3 DAY)
  GROUP BY d
)
SELECT d AS usage_date_utc, ROUND(s.cost, 2) AS standard_cost, ROUND(r.cost, 2) AS detailed_cost,
       ROUND(100 * SAFE_DIVIDE(r.cost - s.cost, s.cost), 3) AS diff_pct
FROM s FULL JOIN r USING (d)
ORDER BY d;

-- 4. Recommender export: is it there and fresh? days_old above 3 means the transfer has stopped (check
--    BigQuery > Data transfers). No rows: the export doesn't exist in {{RECOMMENDER_DATASET}}.
SELECT table_name, MAX(partition_id) AS newest_partition,
       DATE_DIFF(CURRENT_DATE(), PARSE_DATE('%Y%m%d', MAX(partition_id)), DAY) AS days_old,
       MAX(last_modified_time) AS last_modified, SUM(total_rows) AS total_rows
FROM `{{RECOMMENDER_DATASET}}.INFORMATION_SCHEMA.PARTITIONS`
WHERE table_name IN ('recommendations_export', 'insights_export')
  AND partition_id NOT IN ('__NULL__', '__UNPARTITIONED__')
GROUP BY table_name;

-- 5. How much network cost has no resource name (it can't be attributed to a VM, bucket or load balancer)?
--    Last 7 days, by SKU. Load balancing, Cloud NAT, Cloud Armor and some egress SKUs carry none (or an empty
--    string); those show only per project.
SELECT service.description AS service, sku.description AS sku,
       ROUND(SUM(cost), 2) AS cost_7d,
       ROUND(SUM(IF(IFNULL(resource.global_name, '') = '' AND IFNULL(resource.name, '') = '', cost, 0)), 2) AS cost_without_resource,
       ROUND(100 * SAFE_DIVIDE(SUM(IF(IFNULL(resource.global_name, '') = '' AND IFNULL(resource.name, '') = '', cost, 0)), SUM(cost)), 1) AS pct_without_resource
FROM `{{DETAILED_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 8 DAY)
  AND DATE(usage_start_time) >= DATE_SUB(CURRENT_DATE(), INTERVAL 7 DAY)
  AND (service.description = 'Networking'
       OR (service.description IN ('Compute Engine', 'Cloud Storage')
           AND REGEXP_CONTAINS(LOWER(sku.description), r'network|data transfer|egress|download|load balanc|cloud nat|interconnect|vpn|cdn|external ip|static ip|ip charge|ip address'))
       OR (service.description = 'BigQuery' AND REGEXP_CONTAINS(LOWER(sku.description), r'network|data transfer')))
GROUP BY service, sku
HAVING cost_7d > 0
ORDER BY cost_7d DESC
LIMIT 50;

-- 6. Is GKE cost allocation on? (It splits node cost by namespace and workload, by Pod requests.)
--    No rows: it's off, and the GKE views show clusters and node pools only.
SELECT l.key, COUNT(DISTINCT l.value) AS values_seen, ROUND(SUM(cost), 2) AS cost_7d
FROM `{{DETAILED_EXPORT}}`, UNNEST(labels) AS l
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 8 DAY)
  AND l.key IN ('goog-k8s-cluster-name', 'goog-k8s-node-pool-name', 'k8s-namespace', 'k8s-workload-name', 'k8s-workload-type')
GROUP BY l.key
ORDER BY l.key;

-- 7. Optional log sources: datasets in this project whose names suggest logs (log sinks to BigQuery, a Log
--    Analytics linked dataset, legacy GKE usage metering). Used only by the optional parts of file 05. The
--    name match is a guess: confirm with whoever owns logging which dataset, if any, holds audit or flow logs.
SELECT schema_name, location, creation_time
FROM `{{PROJECT_ID}}`.`region-{{LOCATION}}`.INFORMATION_SCHEMA.SCHEMATA
WHERE REGEXP_CONTAINS(LOWER(schema_name), r'log|audit|flow|gke_usage|usage_metering')
ORDER BY schema_name;
