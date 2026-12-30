/* =====================================================================================
   11 - Cloud Logging: ingestion and retention cost per log bucket, and volume / retention rules
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_logging_daily            Cloud Logging cost per usage day x project x log bucket x cost type, from
                                    co_resource_cost_daily (svc = 'logging').
     vw_co_logging_recommendations  Billing-based rules per project and per log bucket, in the pack's 32-column
                                    contract (source = BILLING).

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}

   How rows are classified (from the SKU description and pricing unit [L1]):
     cost_type  RETENTION  storage past the default 30 days ("Log Retention" SKUs, per GiB-month)
                ANALYTICS  SKUs named Log Analytics, if any
                INGESTION  per-GiB ingestion ("Log Storage cost": a one-time charge per GiB written to a log bucket
                           that includes 30 days of storage; the first 50 GiB per project per month are free)
                OTHER      anything else
     log_bucket / location  from resource.global_name (.../locations/<location>/buckets/<bucket>)
     gib        usage of per-GiB SKUs (GiB ingested); gib_month = usage of per-GiB-month SKUs (GiB-months retained)

   Rules (window: the last 30 days; monthly = window total x 30.4 / days with cost; each threshold is in the settings
   CTE of vw_co_logging_recommendations):
     INGESTION_HEAVY_PROJECT  REVIEW. A project whose ingestion net cost is at least 100 per month. Lists its GiB
                              ingested, the net price per paid GiB and its top log buckets. The fix is exclusion
                              filters or sampling on noisy logs, and a review of the _Default sink; which logs are
                              noisy is not in the billing export [L2].
     LONG_RETENTION           COST, or REVIEW when the cost has no log bucket. A log bucket (not _Required) whose
                              retention past 30 days costs at least 10 per month. Savings = that monthly retention
                              cost (retention shortened to the default 30 days).
   Rows need spend above the rule's threshold. hours_observed = days with cost x 24. cud_covered is FALSE.

   CAVEATS
     [L1] SKU text. The classification uses regular expressions on the SKU description and the pricing unit.
          [REVIEW REQUIRED - L1] Run example query 11a and check for OTHER rows.
     [L2] No per-log detail. The billing export bills per log bucket, not per log name or severity. To find the logs
          to exclude, use the Logs Storage page, Log Analytics (SQL on the log bucket), or the Cloud Monitoring metric
          logging.googleapis.com/byte_count by log name. The alerting toolkit's EXCLUSION_CANDIDATE rule needs those
          metrics; this pack does not have them.
     [L3] Ingestion is billed per bucket: an entry routed to two buckets (e.g. _Default and a custom bucket) is billed
          twice. Logs of the free _Required bucket (Admin Activity, System Event, Access Transparency) cost nothing.
     [L4] The free allotment (50 GiB per project per month) makes early-month days look free; the net price per paid
          GiB uses only days with a charge.
     [L5] Retention can be a compliance requirement. LONG_RETENTION savings assume the logs are not needed in Cloud
          Logging after 30 days (a sink to Cloud Storage or BigQuery can keep a cheaper copy).
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_daily`
OPTIONS (description = 'Cloud Logging cost per day x project x log bucket x cost type: ingestion, retention past 30 days, analytics, other (detailed export)')
AS
WITH r AS (
  SELECT
    usage_date,
    project_id,
    env_label,
    REGEXP_EXTRACT(resource_global_name, r'/locations/([^/]+)/buckets/') AS location,
    COALESCE(REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$'), NULLIF(resource_name, '')) AS log_bucket,
    LOWER(IFNULL(sku_description, '')) AS sku,
    LOWER(IFNULL(pricing_unit, '')) AS unit,
    usage_amount,
    gross_cost,
    net_cost
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'logging'
),
agg AS (
  SELECT
    usage_date,
    project_id,
    ANY_VALUE(env_label) AS env_label,
    location,
    log_bucket,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'retention') OR REGEXP_CONTAINS(unit, r'month') THEN 'RETENTION'
      WHEN REGEXP_CONTAINS(sku, r'analytics') THEN 'ANALYTICS'
      WHEN REGEXP_CONTAINS(sku, r'storage cost|ingest|log volume|logging storage') OR unit = 'gibibyte' THEN 'INGESTION'
      ELSE 'OTHER' END AS cost_type,
    SUM(IF(unit = 'gibibyte', usage_amount, 0)) AS gib,
    SUM(IF(REGEXP_CONTAINS(unit, r'^gibibyte.?month'), usage_amount, 0)) AS gib_month,
    SUM(gross_cost) AS gross_cost,
    SUM(net_cost) AS net_cost
  FROM r
  GROUP BY usage_date, project_id, location, log_bucket, cost_type
)
SELECT
  a.usage_date,
  project_id,
  COALESCE(a.env_label, o.service_class) AS environment,
  a.location,
  a.log_bucket,
  a.cost_type,
  a.gib,
  a.gib_month,
  a.gross_cost,
  a.net_cost,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM agg AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_recommendations`
OPTIONS (description = 'Cloud Logging rules per project and log bucket from the billing export (cost optimization pack, 32-column contract)')
AS
WITH settings AS (
  SELECT
    100.0 AS ingestion_min_monthly_cost,  -- INGESTION_HEAVY_PROJECT: the project's ingestion net cost per month at least this
    10.0 AS retention_min_monthly_cost     -- LONG_RETENTION: the bucket's retention (past 30 days) net cost per month at least this
),
d AS (
  SELECT *
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
    AND project_id IS NOT NULL
),
as_of AS (
  SELECT TIMESTAMP(DATE_ADD(MAX(usage_date), INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of FROM d
),
proj AS (
  -- One row per project: ingestion GiB and cost over the window
  SELECT
    project_id,
    ANY_VALUE(environment) AS environment,
    COUNT(DISTINCT usage_date) AS days,
    SUM(net_cost) AS net,
    SUM(IF(cost_type = 'INGESTION', gib, 0)) AS ingest_gib,
    SUM(IF(cost_type = 'INGESTION', net_cost, 0)) AS ingest_net,
    SUM(IF(cost_type = 'INGESTION' AND net_cost > 0, gib, 0)) AS paid_gib,
    SUM(IF(cost_type = 'INGESTION' AND net_cost > 0, net_cost, 0)) AS paid_net,
    COUNT(DISTINCT IF(cost_type = 'INGESTION', log_bucket, NULL)) AS buckets
  FROM d
  GROUP BY project_id
),
top_buckets AS (
  -- The project's three log buckets with the most GiB ingested, with their share
  SELECT
    project_id,
    STRING_AGG(FORMAT('%s %.0f%%', IFNULL(log_bucket, '(no bucket)'), 100 * IFNULL(SAFE_DIVIDE(gib, total_gib), 0)), ', ' ORDER BY gib DESC LIMIT 3) AS top_buckets
  FROM (
    SELECT project_id, log_bucket, SUM(gib) AS gib, SUM(SUM(gib)) OVER (PARTITION BY project_id) AS total_gib
    FROM d
    WHERE cost_type = 'INGESTION'
    GROUP BY project_id, log_bucket
  )
  GROUP BY project_id
),
lb AS (
  -- One row per log bucket: retention GiB-months and cost over the window
  SELECT
    project_id,
    location,
    log_bucket,
    ANY_VALUE(environment) AS environment,
    COUNT(DISTINCT usage_date) AS days,
    SUM(net_cost) AS net,
    SUM(IF(cost_type = 'RETENTION', gib_month, 0)) AS ret_gib_month,
    SUM(IF(cost_type = 'RETENTION', net_cost, 0)) AS ret_net
  FROM d
  GROUP BY project_id, location, log_bucket
),
recs AS (
  SELECT
    p.project_id, p.environment,
    CAST(NULL AS STRING) AS location,
    'logging_project' AS resource_type,
    p.project_id AS resource_id,
    CONCAT(p.project_id, ' (Cloud Logging ingestion)') AS resource_label,
    'INGESTION_HEAVY_PROJECT' AS rule,
    'REVIEW' AS category,
    p.ingest_gib * 30.4 / p.days AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB ingested per month' AS unit,
    FORMAT('%.0f GiB ingested per month, ingestion %.2f per month (net %.4f per paid GiB); %d log bucket(s); top: %s',
           p.ingest_gib * 30.4 / p.days, p.ingest_net * 30.4 / p.days, IFNULL(SAFE_DIVIDE(p.paid_net, p.paid_gib), 0),
           p.buckets, IFNULL(t.top_buckets, 'n/a')) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    p.net * 30.4 / p.days AS current_monthly_cost,
    SAFE_DIVIDE(p.paid_net, p.paid_gib) AS unit_price,
    'net ingestion price per paid GiB, billing export' AS price_basis,
    p.days,
    'Ingestion is billed per GiB written to each log bucket (the first 50 GiB per project per month are free). The billing export has no per-log detail: find the noisiest logs with the Logs Storage page, Log Analytics or the logging.googleapis.com/byte_count metric by log name. Then add exclusion filters on the _Default sink (or the sink that routes them) for logs you do not need, such as DEBUG / INFO application logs, health checks, load balancer request logs, VPC flow logs and Data Access audit logs, or sample them. Entries routed to two buckets are billed twice: review the _Default sink and custom sinks.' AS details
  FROM proj AS p
  CROSS JOIN settings AS s
  LEFT JOIN top_buckets AS t USING (project_id)
  WHERE p.ingest_net * 30.4 / p.days >= s.ingestion_min_monthly_cost

  UNION ALL
  SELECT
    b.project_id, b.environment,
    b.location,
    'log_bucket',
    b.log_bucket,
    CONCAT(IFNULL(b.location, '?'), '/', IFNULL(b.log_bucket, '(no bucket)')),
    'LONG_RETENTION',
    IF(b.log_bucket IS NOT NULL, 'COST', 'REVIEW'),
    b.ret_gib_month * 30.4 / b.days,
    CAST(0 AS FLOAT64),
    'GiB retained past 30 days (monthly average)',
    FORMAT('%.0f GiB retained past the default 30 days; retention %.2f per month; bucket net cost %.2f per month',
           b.ret_gib_month * 30.4 / b.days, b.ret_net * 30.4 / b.days, b.net * 30.4 / b.days),
    IF(b.log_bucket IS NOT NULL, b.ret_net * 30.4 / b.days, NULL),
    b.net * 30.4 / b.days,
    SAFE_DIVIDE(b.ret_net, b.ret_gib_month),
    IF(b.log_bucket IS NOT NULL, 'monthly net retention cost of the bucket, billing export',
       'retention cost without a log bucket in the export, so no estimate'),
    b.days,
    FORMAT('The bucket keeps logs past the default 30 days (retention about %.2f per month). If older logs are not needed in Cloud Logging, shorten its retention to 30 days and keep long-term copies through a sink to Cloud Storage (Archive class) or BigQuery, which cost less per GiB-month. Check compliance and audit requirements first.',
           b.ret_net * 30.4 / b.days)
  FROM lb AS b
  CROSS JOIN settings AS s
  WHERE IFNULL(b.log_bucket, '') != '_Required'
    AND b.ret_net * 30.4 / b.days >= s.retention_min_monthly_cost
)
SELECT
  a.as_of,
  'logging' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(x.environment, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  x.location,
  x.resource_type,
  CAST(NULL AS STRING) AS parent_id,
  x.resource_id,
  x.resource_label,
  x.rule,
  x.category,
  CAST(ROUND(x.current_value, 4) AS FLOAT64) AS current_value,
  CAST(x.recommended_value AS FLOAT64) AS recommended_value,
  x.unit,
  x.utilization_summary,
  CAST(ROUND(x.est_monthly_savings, 2) AS FLOAT64) AS est_monthly_savings,
  CAST(ROUND(x.current_monthly_cost, 2) AS FLOAT64) AS current_monthly_cost,
  CAST(ROUND(x.unit_price, 6) AS FLOAT64) AS unit_price,
  x.price_basis,
  FALSE AS cud_covered,
  30 AS window_days,
  x.days * 24 AS hours_observed,
  x.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM recs AS x
CROSS JOIN as_of AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- ---------------------------------------------------------------------------------------
-- Example queries (read-only)
-- ---------------------------------------------------------------------------------------

-- 11a. Cloud Logging cost by cost type, last 30 days. OTHER rows show SKUs the classification does not know [L1].
SELECT cost_type, ROUND(SUM(net_cost), 2) AS net_cost_30d, ROUND(SUM(gib), 1) AS gib, ROUND(SUM(gib_month), 1) AS gib_months,
       COUNT(DISTINCT project_id) AS projects, COUNT(DISTINCT log_bucket) AS log_buckets
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY cost_type
ORDER BY net_cost_30d DESC;

-- 11b. The 25 projects with the most log ingestion, last 30 days (GiB, cost, and the share above the free allotment).
SELECT project_id, ROUND(SUM(IF(cost_type = 'INGESTION', gib, 0)), 1) AS gib_ingested_30d,
       ROUND(SUM(IF(cost_type = 'INGESTION', net_cost, 0)), 2) AS ingestion_net_30d,
       ROUND(SUM(IF(cost_type = 'RETENTION', net_cost, 0)), 2) AS retention_net_30d,
       COUNT(DISTINCT log_bucket) AS log_buckets
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id
ORDER BY ingestion_net_30d DESC, gib_ingested_30d DESC
LIMIT 25;

-- 11c. Daily GiB ingested and cost per log bucket for one project (set the project ID).
SELECT usage_date, location, log_bucket, ROUND(SUM(gib), 2) AS gib_ingested, ROUND(SUM(net_cost), 2) AS net_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_daily`
WHERE project_id = 'your-project-id' AND cost_type = 'INGESTION'
GROUP BY usage_date, location, log_bucket
ORDER BY usage_date, gib_ingested DESC;
