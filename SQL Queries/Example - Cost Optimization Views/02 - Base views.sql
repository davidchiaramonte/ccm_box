/* =====================================================================================
   02 - Base views: the billing data every other file reads
   -------------------------------------------------------------------------------------
   Creates:
     co_resource_cost_daily_src  The DETAILED billing export, last 35 days: one row per usage day x project x
                             service x SKU x resource x region / zone (+ GKE and Dataflow labels), with gross
                             cost, net cost and credits by type.
     co_resource_cost_daily  What every service file reads: a view of co_resource_cost_daily_src, or of the
                             table co_resource_cost_daily_t once you materialize it [B1].
     co_project_daily        The STANDARD billing export, last 35 days: one row per usage day x project x
                             service x SKU. Cheaper for project-level questions.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{DETAILED_EXPORT}}, {{STANDARD_EXPORT}}, {{TIME_ZONE}},
                 {{ENV_LABEL_KEY}}

   Net cost = cost + all credits except promotions (the CCM toolkit's definition). Tax rows are left out.

   svc (the service bucket the other files filter on):
     networking  the Networking service, plus the network SKUs of Compute Engine and Cloud Storage (data
                 transfer, egress, load balancing, Cloud NAT, Interconnect, VPN, CDN, IP addresses) and BigQuery's
                 network data transfer SKUs (cross-region replication and transfer). Checked first, so those SKUs
                 are not counted under compute, storage or bigquery [B2].
     gke         Kubernetes Engine fees, plus the Compute Engine VMs and disks of GKE nodes (label
                 goog-k8s-cluster-name) [B3].
     compute, bigtable, spanner, pubsub, dataflow, storage, logging, bigquery, cloudsql, run: by service.
     other       everything else.

   CAVEATS
     [B1] Cost of querying. Each query on a view built on co_resource_cost_daily scans the last ~37 days of
          the detailed export (only the columns used). File 01 shows the size with a dry run. To query many
          times (dashboards, the audit workbook), materialize it with the commented statements at the end of
          this file: one scan of the export, then every view reads the much smaller daily table. Re-run the
          CREATE TABLE statement to refresh it; the 30-day windows end at the table's newest day.
     [B2] The network SKU match is a regular expression on the SKU description, the same as the alerting
          toolkit's utilization views. [REVIEW REQUIRED - B2] if your network spend shows up under compute.
     [B3] k8s_namespace / k8s_workload / k8s_workload_type are filled only when GKE cost allocation is on
          (file 01, check 6). Cost allocation splits node cost by Pod requests, not usage, and the idle part
          of nodes appears as namespace 'kube:unallocated'.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily_src`
OPTIONS (description = 'Detailed billing export, last 35 days, per day x project x service x SKU x resource; net cost = cost + credits except promotions')
AS
WITH x AS (
  SELECT
    DATE(usage_start_time, '{{TIME_ZONE}}') AS usage_date,
    project.id AS project_id,
    project.name AS project_name,
    (SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = '{{ENV_LABEL_KEY}}' LIMIT 1) AS env_label,
    service.id AS service_id,
    service.description AS service_description,
    sku.id AS sku_id,
    sku.description AS sku_description,
    usage.pricing_unit AS pricing_unit,
    NULLIF(location.region, '') AS region,
    NULLIF(location.zone, '') AS zone,
    NULLIF(resource.name, '') AS resource_name,                -- some SKUs (NAT, Cloud Armor, PSC) carry '' here
    NULLIF(resource.global_name, '') AS resource_global_name,
    usage.amount_in_pricing_units AS usage_amount,
    cost,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') != 'PROMOTION') AS credits_ex_promo,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
     WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE', 'FEE_UTILIZATION_OFFSET')) AS cud_credits,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'SUSTAINED_USAGE_DISCOUNT') AS sud_credits,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'PROMOTION') AS promotion_credits,
    IFNULL(consumption_model.description, 'Default') NOT IN ('Default', '') AS spend_cud_usage,
    (SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'goog-k8s-cluster-name' LIMIT 1) AS k8s_cluster,
    (SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'goog-k8s-node-pool-name' LIMIT 1) AS k8s_node_pool,
    (SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'k8s-namespace' LIMIT 1) AS k8s_namespace,
    (SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'k8s-workload-name' LIMIT 1) AS k8s_workload,
    (SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'k8s-workload-type' LIMIT 1) AS k8s_workload_type,
    (SELECT l.value FROM UNNEST(labels) AS l WHERE l.key = 'goog-dataflow-job-id' LIMIT 1) AS dataflow_job_id
  FROM `{{DETAILED_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 37 DAY)
    AND DATE(usage_start_time, '{{TIME_ZONE}}') >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 35 DAY)
    AND IFNULL(cost_type, 'regular') != 'tax'
)
SELECT
  usage_date,
  project_id,
  ANY_VALUE(project_name) AS project_name,
  ANY_VALUE(env_label) AS env_label,
  CASE
    WHEN service_description = 'Networking'
      OR (service_description IN ('Compute Engine', 'Cloud Storage')
          AND REGEXP_CONTAINS(LOWER(sku_description), r'network|data transfer|egress|download|load balanc|cloud nat|interconnect|vpn|cdn|external ip|static ip|ip charge|ip address'))
      OR (service_description = 'BigQuery' AND REGEXP_CONTAINS(LOWER(sku_description), r'network|data transfer'))
      THEN 'networking'
    WHEN service_description = 'Kubernetes Engine' OR (service_description = 'Compute Engine' AND k8s_cluster IS NOT NULL) THEN 'gke'
    WHEN service_description = 'Compute Engine' THEN 'compute'
    WHEN service_description = 'Cloud Bigtable' THEN 'bigtable'
    WHEN service_description IN ('Cloud Spanner', 'Spanner') THEN 'spanner'
    WHEN service_description = 'Cloud Pub/Sub' THEN 'pubsub'
    WHEN service_description IN ('Dataflow', 'Cloud Dataflow') THEN 'dataflow'
    WHEN service_description = 'Cloud Storage' THEN 'storage'
    WHEN service_description = 'Cloud Logging' THEN 'logging'
    WHEN service_description = 'BigQuery' THEN 'bigquery'
    WHEN service_description = 'Cloud SQL' THEN 'cloudsql'
    WHEN service_description = 'Cloud Run' THEN 'run'
    ELSE 'other' END AS svc,
  service_id,
  service_description,
  sku_id,
  sku_description,
  pricing_unit,
  region,
  zone,
  resource_name,
  resource_global_name,
  k8s_cluster,
  k8s_node_pool,
  k8s_namespace,
  k8s_workload,
  k8s_workload_type,
  dataflow_job_id,
  SUM(usage_amount) AS usage_amount,
  SUM(cost) AS gross_cost,
  SUM(cost) + SUM(credits_ex_promo) AS net_cost,
  SUM(cud_credits) AS cud_credits,
  SUM(sud_credits) AS sud_credits,
  SUM(promotion_credits) AS promotion_credits,
  LOGICAL_OR(spend_cud_usage) AS spend_cud_usage
FROM x
GROUP BY usage_date, project_id, svc, service_id, service_description, sku_id, sku_description, pricing_unit, region, zone,
         resource_name, resource_global_name, k8s_cluster, k8s_node_pool, k8s_namespace, k8s_workload, k8s_workload_type,
         dataflow_job_id;

-- What the other files read. Live by default; see the optional block at the end of this file to point it at a
-- materialized table [B1].
CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
OPTIONS (description = 'Per-resource daily cost read by the cost optimization views (live: co_resource_cost_daily_src)')
AS
SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily_src`;

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.co_project_daily`
OPTIONS (description = 'Standard billing export, last 35 days, per day x project x service x SKU; net cost = cost + credits except promotions')
AS
SELECT
  DATE(usage_start_time, '{{TIME_ZONE}}') AS usage_date,
  project.id AS project_id,
  ANY_VALUE(project.name) AS project_name,
  ANY_VALUE((SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = '{{ENV_LABEL_KEY}}' LIMIT 1)) AS env_label,
  service.id AS service_id,
  service.description AS service_description,
  sku.id AS sku_id,
  sku.description AS sku_description,
  usage.pricing_unit AS pricing_unit,
  SUM(usage.amount_in_pricing_units) AS usage_amount,
  SUM(cost) AS gross_cost,
  SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE IFNULL(c.type, '') != 'PROMOTION')) AS net_cost,
  SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
       WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE', 'FEE_UTILIZATION_OFFSET'))) AS cud_credits,
  SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'SUSTAINED_USAGE_DISCOUNT')) AS sud_credits,
  SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c WHERE c.type = 'PROMOTION')) AS promotion_credits,
  LOGICAL_OR(IFNULL(consumption_model.description, 'Default') NOT IN ('Default', '')) AS spend_cud_usage
FROM `{{STANDARD_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 37 DAY)
  AND DATE(usage_start_time, '{{TIME_ZONE}}') >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 35 DAY)
  AND IFNULL(cost_type, 'regular') != 'tax'
GROUP BY usage_date, project_id, service_id, service_description, sku_id, sku_description, pricing_unit;

/* Optional [B1]: read the detailed export once instead of on every query. Recommended before the audit workbook
   (file 15) or any dashboard. Uncomment and run the statements one at a time.

   a. Materialize (one scan of the export). Re-run this statement whenever you want fresher data:

CREATE OR REPLACE TABLE `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily_t`
PARTITION BY usage_date
CLUSTER BY svc, project_id
OPTIONS (description = 'Materialized co_resource_cost_daily_src; refresh by re-running this statement (file 02)')
AS SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily_src`;

   b. Point every view at the table (once):

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily` AS
SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily_t`;

   c. Back to live data (and then you can drop the table). Re-running this whole file does the same.

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily` AS
SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily_src`;
*/
