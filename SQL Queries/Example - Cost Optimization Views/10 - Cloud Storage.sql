/* =====================================================================================
   10 - Cloud Storage: cost per bucket, and storage class / location rules
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_storage_daily            Cloud Storage cost per usage day x project x bucket x location x storage class x
                                    cost type, from co_resource_cost_daily (svc = 'storage'). Network SKUs (egress,
                                    data transfer, replication traffic) are not here: file 02 puts them under networking.
     vw_co_storage_recommendations  Billing-based rules per bucket, in the pack's 32-column contract (source = BILLING).

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}

   How rows are classified (from the SKU description [S1]):
     cost_type      EARLY_DELETE, SOFT_DELETE (rarely visible [S4]), AUTOCLASS, RETRIEVAL, CLASS_A_OPS (writes, lists),
                    CLASS_B_OPS (reads), REPLICATION (only when not a network SKU), STORAGE (per GiB-month), OTHER
     storage_class  STANDARD (incl. the legacy Multi-Regional, Regional and DRA classes), NEARLINE, COLDLINE, ARCHIVE;
                    NULL when the SKU names no class (e.g. the Autoclass fee)
     location_type  REGION, DUAL_REGION, MULTI_REGION
     location       the bucket's region, or its multi-region (US, EU, ASIA) / dual-region as named in its storage SKUs [S3]
     gib_month      usage of per-GiB-month SKUs (storage, early delete); gib_stored_est = gib_month x 30.4 (GiB stored
                    that day, approximate); gib = usage of per-GiB SKUs (retrieval); operations = class A / B operations

   Rules (window: the last 30 days; monthly = window total x 30.4 / days the bucket had cost; each threshold is in the
   settings CTE of vw_co_storage_recommendations):
     COLDER_CLASS_CANDIDATE     COST or REVIEW. A Standard-only bucket (no Nearline / Coldline / Archive storage and no
                                Autoclass fee, so not tiered yet) with at least 1,024 GiB in Standard, Standard storage
                                of at least 20 per month, and at most 1 class B (read) operation per GiB-month [S2].
                                COST when the export has a Nearline price in the same location:
                                  savings = Standard GiB x (bucket's net Standard price - net Nearline price),
                                both per GiB-month from the export. Otherwise REVIEW, with no estimate.
     EARLY_DELETION_CHARGES     HYGIENE. Early-delete fees of at least 10 per month: objects deleted, overwritten or
                                moved before the class minimum (Nearline 30, Coldline 90, Archive 365 days). No estimate:
                                the fee is an upper bound, since keeping the objects longer also costs storage.
     RETRIEVAL_HEAVY_COLD_DATA  REVIEW. Retrieval fees on Nearline / Coldline / Archive of at least 10 per month.
     REPLICATION_COST           REVIEW. Dual- or multi-region storage of at least 50 per month: the geo-redundancy
                                premium per bucket, compared with the account's average regional Standard price [S5].
     SOFT_DELETE                REVIEW. Soft-delete storage of at least 10 per month, only where a SKU shows it [S4].
   Rows need spend above the rule's threshold; buckets without a name in the export are skipped.
   hours_observed = days the bucket had cost x 24. cud_covered is FALSE (Cloud Storage has no CUDs).

   CAVEATS
     [S1] SKU text. Cost type, class and location come from regular expressions on the SKU description. A new SKU
          name may land in OTHER or in no class. [REVIEW REQUIRED - S1] Run example query 10a and check the OTHER rows.
     [S2] Reads are a proxy. The export has operation counts, not bytes read or object sizes, so "rarely read" means
          few class B operations per GiB stored. A bucket with few but very large reads can still pay more in Nearline
          retrieval fees. Nearline also has a 30-day minimum storage duration. Autoclass avoids retrieval and
          early-delete fees. The Nearline price is the account's own net price in the same location over the window;
          without Nearline usage there, the row is REVIEW.
     [S3] Multi- and dual-region buckets have no region in the export; their location is read from the storage SKU
          text (e.g. "Standard Storage US Multi-region" -> US) and copied to the bucket's other rows. A multi-region
          bucket with only operation rows in the window (no storage SKU) shows location NULL, since operations SKUs
          do not name the multi-region; its location_type still comes from the SKU (MULTI_REGION).
     [S4] Soft-deleted bytes are usually billed under the regular storage SKUs, so the SOFT_DELETE cost type and rule
          are often empty. For soft-delete costs, use Recommender's soft delete recommendations (file 13), or Cloud
          Monitoring (storage/v2/total_bytes, type soft-deleted-object).
     [S5] Network costs of buckets (egress, and inter-region replication of writes to dual- and multi-region buckets)
          are in the networking views (file 04). REPLICATION_COST shows the storage side; the premium figure in its
          summary uses the account's average regional Standard price, not the nearest region.
     [S6] Operations are usage in pricing units ('count' per operation in the export this pack was built on).
          [REVIEW REQUIRED - S6] Check the pricing_unit of your class A / B SKUs if the operation counts look off.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_daily`
OPTIONS (description = 'Cloud Storage cost per day x project x bucket x location x storage class x cost type (detailed export; network SKUs are under networking)')
AS
WITH r AS (
  SELECT
    usage_date,
    project_id,
    env_label,
    COALESCE(NULLIF(resource_name, ''), REGEXP_EXTRACT(resource_global_name, r'/buckets/([^/]+)$')) AS bucket,
    NULLIF(region, '') AS region,
    sku_description,
    LOWER(IFNULL(sku_description, '')) AS sku,
    LOWER(IFNULL(pricing_unit, '')) AS unit,
    usage_amount,
    gross_cost,
    net_cost
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'storage'
),
c AS (
  SELECT
    r.*,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'early.?delet') THEN 'EARLY_DELETE'
      WHEN REGEXP_CONTAINS(sku, r'soft.?delet') THEN 'SOFT_DELETE'
      WHEN REGEXP_CONTAINS(sku, r'autoclass') THEN 'AUTOCLASS'
      WHEN REGEXP_CONTAINS(sku, r'retrieval') THEN 'RETRIEVAL'
      WHEN REGEXP_CONTAINS(sku, r'\bclass a\b') THEN 'CLASS_A_OPS'
      WHEN REGEXP_CONTAINS(sku, r'\bclass b\b') THEN 'CLASS_B_OPS'
      WHEN REGEXP_CONTAINS(sku, r'replication') THEN 'REPLICATION'
      WHEN REGEXP_CONTAINS(unit, r'month') AND REGEXP_CONTAINS(sku, r'storage') THEN 'STORAGE'
      ELSE 'OTHER' END AS cost_type,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'nearline') THEN 'NEARLINE'
      WHEN REGEXP_CONTAINS(sku, r'coldline') THEN 'COLDLINE'
      WHEN REGEXP_CONTAINS(sku, r'archive') THEN 'ARCHIVE'
      WHEN REGEXP_CONTAINS(sku, r'standard|regional storage|durable reduced') THEN 'STANDARD' END AS storage_class,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'multi-?region') THEN 'MULTI_REGION'
      WHEN REGEXP_CONTAINS(sku, r'dual-?region') THEN 'DUAL_REGION'
      WHEN region IS NOT NULL OR REGEXP_CONTAINS(sku, r'\bregional\b') THEN 'REGION' END AS sku_location_type,
    -- Geography named in the SKU, e.g. "Standard Storage US Multi-region" -> US [S3]
    NULLIF(TRIM(REGEXP_REPLACE(REGEXP_REPLACE(IFNULL(sku_description, ''),
      r'(?i)\b(standard|nearline|coldline|archive|durable reduced availability|multi-regional|multi-region|dual-regional|dual-region|regional|storage|early delete)\b|[()]', ''),
      r'\s+', ' ')), '') AS sku_geo
  FROM r
),
l AS (
  SELECT
    c.*,
    CASE
      WHEN cost_type IN ('STORAGE', 'EARLY_DELETE', 'SOFT_DELETE') AND sku_location_type = 'REGION' THEN COALESCE(region, sku_geo)
      WHEN cost_type IN ('STORAGE', 'EARLY_DELETE', 'SOFT_DELETE') THEN COALESCE(sku_geo, region)
      ELSE region END AS row_location
  FROM c
),
bk AS (
  -- A bucket has one location: take it from its storage rows, else from any row
  SELECT
    l.*,
    COALESCE(MAX(IF(cost_type = 'STORAGE', row_location, NULL)) OVER bw, MAX(row_location) OVER bw) AS location,
    COALESCE(MAX(IF(cost_type = 'STORAGE', sku_location_type, NULL)) OVER bw, MAX(sku_location_type) OVER bw) AS location_type
  FROM l
  WINDOW bw AS (PARTITION BY project_id, bucket)
),
agg AS (
  SELECT
    usage_date,
    project_id,
    ANY_VALUE(env_label) AS env_label,
    bucket,
    location,
    location_type,
    storage_class,
    cost_type,
    SUM(IF(REGEXP_CONTAINS(unit, r'^gibibyte.?month'), usage_amount, 0)) AS gib_month,
    SUM(IF(unit = 'gibibyte', usage_amount, 0)) AS gib,
    SUM(IF(cost_type IN ('CLASS_A_OPS', 'CLASS_B_OPS'), usage_amount, 0)) AS operations,
    SUM(gross_cost) AS gross_cost,
    SUM(net_cost) AS net_cost
  FROM bk
  GROUP BY usage_date, project_id, bucket, location, location_type, storage_class, cost_type
)
SELECT
  a.usage_date,
  project_id,
  COALESCE(a.env_label, o.service_class) AS environment,
  a.bucket,
  a.location,
  a.location_type,
  a.storage_class,
  a.cost_type,
  a.gib_month,
  a.gib_month * 30.4 AS gib_stored_est,
  a.gib,
  a.operations,
  a.gross_cost,
  a.net_cost,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM agg AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_recommendations`
OPTIONS (description = 'Cloud Storage rules per bucket from the billing export (cost optimization pack, 32-column contract)')
AS
WITH settings AS (
  SELECT
    1024.0 AS colder_min_standard_gib,       -- COLDER_CLASS_CANDIDATE: at least this many GiB in Standard (monthly average)
    1.0 AS colder_max_reads_per_gib_month,   -- COLDER_CLASS_CANDIDATE: at most this many class B (read) operations per GiB-month
    20.0 AS colder_min_monthly_cost,         -- COLDER_CLASS_CANDIDATE: Standard storage net cost per month at least this
    10.0 AS early_delete_min_monthly_cost,   -- EARLY_DELETION_CHARGES: early-delete fees per month at least this
    10.0 AS retrieval_min_monthly_cost,      -- RETRIEVAL_HEAVY_COLD_DATA: retrieval fees per month at least this
    50.0 AS replication_min_monthly_cost,    -- REPLICATION_COST: dual- / multi-region storage net cost per month at least this
    10.0 AS soft_delete_min_monthly_cost     -- SOFT_DELETE: soft-delete storage net cost per month at least this
),
d AS (
  SELECT *
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
    AND project_id IS NOT NULL
),
as_of AS (
  SELECT TIMESTAMP(DATE_ADD(MAX(usage_date), INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of FROM d
),
b AS (
  -- One row per bucket over the window
  SELECT
    project_id,
    bucket,
    ANY_VALUE(environment) AS environment,
    ANY_VALUE(location) AS location,
    ANY_VALUE(location_type) AS location_type,
    COUNT(DISTINCT usage_date) AS days,
    SUM(net_cost) AS net,
    SUM(IF(cost_type = 'STORAGE' AND storage_class = 'STANDARD', gib_month, 0)) AS std_gib_month,
    SUM(IF(cost_type = 'STORAGE' AND storage_class = 'STANDARD', net_cost, 0)) AS std_net,
    SUM(IF(cost_type = 'STORAGE' AND storage_class IN ('NEARLINE', 'COLDLINE', 'ARCHIVE'), gib_month, 0)) AS cold_gib_month,
    SUM(IF(cost_type = 'STORAGE' AND storage_class IN ('NEARLINE', 'COLDLINE', 'ARCHIVE'), net_cost, 0)) AS cold_net,
    COUNTIF(cost_type = 'AUTOCLASS') > 0 AS has_autoclass,
    SUM(IF(cost_type = 'CLASS_A_OPS', operations, 0)) AS class_a_ops,
    SUM(IF(cost_type = 'CLASS_B_OPS', operations, 0)) AS class_b_ops,
    SUM(IF(cost_type = 'EARLY_DELETE', gib_month, 0)) AS early_gib_month,
    SUM(IF(cost_type = 'EARLY_DELETE', net_cost, 0)) AS early_net,
    STRING_AGG(DISTINCT IF(cost_type = 'EARLY_DELETE', storage_class, NULL), ', ') AS early_classes,
    SUM(IF(cost_type = 'RETRIEVAL', gib, 0)) AS retrieval_gib,
    SUM(IF(cost_type = 'RETRIEVAL', net_cost, 0)) AS retrieval_net,
    STRING_AGG(DISTINCT IF(cost_type = 'RETRIEVAL', storage_class, NULL), ', ') AS retrieval_classes,
    SUM(IF(cost_type = 'STORAGE' AND location_type IN ('MULTI_REGION', 'DUAL_REGION'), gib_month, 0)) AS geo_gib_month,
    SUM(IF(cost_type = 'STORAGE' AND location_type IN ('MULTI_REGION', 'DUAL_REGION'), net_cost, 0)) AS geo_net,
    SUM(IF(cost_type = 'REPLICATION', net_cost, 0)) AS replication_net,
    SUM(IF(cost_type = 'SOFT_DELETE', gib_month, 0)) AS soft_gib_month,
    SUM(IF(cost_type = 'SOFT_DELETE', net_cost, 0)) AS soft_net
  FROM d
  WHERE bucket IS NOT NULL
  GROUP BY project_id, bucket
),
bx AS (
  -- Monthly figures = window total x 30.4 / days the bucket had cost
  SELECT
    b.*,
    b.net * 30.4 / b.days AS monthly_net,
    b.std_gib_month * 30.4 / b.days AS std_gib,
    b.std_net * 30.4 / b.days AS std_monthly,
    SAFE_DIVIDE(b.std_net, b.std_gib_month) AS std_price,
    SAFE_DIVIDE(b.class_b_ops, b.std_gib_month) AS reads_per_gib_month,
    SAFE_DIVIDE(b.class_a_ops, b.std_gib_month) AS writes_per_gib_month,
    b.class_b_ops * 30.4 / b.days AS reads_month,
    b.cold_gib_month * 30.4 / b.days AS cold_gib,
    b.cold_net * 30.4 / b.days AS cold_monthly,
    b.early_gib_month * 30.4 / b.days AS early_gib_month_rate,
    b.early_net * 30.4 / b.days AS early_monthly,
    b.retrieval_gib * 30.4 / b.days AS retrieval_gib_month_rate,
    b.retrieval_net * 30.4 / b.days AS retrieval_monthly,
    b.geo_gib_month * 30.4 / b.days AS geo_gib,
    b.geo_net * 30.4 / b.days AS geo_monthly,
    b.replication_net * 30.4 / b.days AS replication_monthly,
    b.soft_gib_month * 30.4 / b.days AS soft_gib,
    b.soft_net * 30.4 / b.days AS soft_monthly
  FROM b
),
nearline AS (
  -- The account's net Nearline storage price per GiB-month, per location
  SELECT location_type, location, SUM(net_cost) / SUM(gib_month) AS price
  FROM d
  WHERE cost_type = 'STORAGE' AND storage_class = 'NEARLINE' AND location IS NOT NULL
  GROUP BY location_type, location
  HAVING SUM(gib_month) > 0 AND SUM(net_cost) > 0
),
regional_std AS (
  -- The account's average net Standard price per GiB-month in regional buckets (context for REPLICATION_COST)
  SELECT SUM(net_cost) / SUM(gib_month) AS price
  FROM d
  WHERE cost_type = 'STORAGE' AND storage_class = 'STANDARD' AND location_type = 'REGION'
  HAVING SUM(gib_month) > 0
),
recs AS (
  SELECT
    x.project_id, x.environment, x.location, x.bucket, x.days,
    'COLDER_CLASS_CANDIDATE' AS rule,
    IF(n.price < x.std_price, 'COST', 'REVIEW') AS category,
    x.std_gib AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB in Standard (monthly average)' AS unit,
    FORMAT('%.0f GiB in Standard; %.3f class B (read) ops per GiB-month (%.0f per month); %.3f class A (write / list) ops per GiB-month',
           x.std_gib, IFNULL(x.reads_per_gib_month, 0), x.reads_month, IFNULL(x.writes_per_gib_month, 0)) AS utilization_summary,
    IF(n.price < x.std_price, x.std_gib * (x.std_price - n.price), NULL) AS est_monthly_savings,
    x.monthly_net AS current_monthly_cost,
    x.std_price AS unit_price,
    IF(n.price < x.std_price,
       FORMAT('bucket net Standard price %.5f vs. account net Nearline price %.5f per GiB-month in %s, last 30 days',
              x.std_price, n.price, IFNULL(x.location, '?')),
       IF(n.price IS NULL,
          'bucket net Standard price per GiB-month; no Nearline storage billed in this location, so no estimate',
          'bucket net Standard price per GiB-month; Nearline is not cheaper in this location (net prices), so no estimate')) AS price_basis,
    FORMAT('Rarely read: %.0f GiB in Standard with %.3f read operations per GiB-month. Turn on Autoclass (moves objects by access; no retrieval or early-delete fees, a management fee per 1,000 objects) or add a lifecycle rule to Nearline (30-day minimum, retrieval fee per GiB read). Check object sizes and access first: the export counts operations, not bytes read.',
           x.std_gib, IFNULL(x.reads_per_gib_month, 0)) AS details
  FROM bx AS x
  CROSS JOIN settings AS s
  LEFT JOIN nearline AS n ON n.location_type = x.location_type AND n.location = x.location
  WHERE x.cold_gib_month = 0
    AND NOT x.has_autoclass
    AND x.std_gib >= s.colder_min_standard_gib
    AND x.std_monthly >= s.colder_min_monthly_cost
    AND x.reads_per_gib_month <= s.colder_max_reads_per_gib_month

  UNION ALL
  SELECT
    x.project_id, x.environment, x.location, x.bucket, x.days,
    'EARLY_DELETION_CHARGES', 'HYGIENE',
    x.early_monthly, CAST(NULL AS FLOAT64), 'early-delete net cost per month',
    FORMAT('early-delete fees %.2f per month (%.1f GiB-months billed early; classes %s); bucket net cost %.2f per month',
           x.early_monthly, x.early_gib_month_rate, IFNULL(x.early_classes, '?'), x.monthly_net),
    CAST(NULL AS FLOAT64),
    x.monthly_net,
    SAFE_DIVIDE(x.early_net, x.early_gib_month),
    'net early-delete price per GiB-month, billing export',
    'Objects in Nearline, Coldline or Archive were deleted, overwritten or moved before the class minimum (30, 90 or 365 days), so the remaining days were billed. Check lifecycle rules (a Delete or SetStorageClass action that fires before the minimum after a transition) and jobs that rewrite objects. Short-lived data belongs in Standard, or in an Autoclass bucket (no early-delete fees).'
  FROM bx AS x
  CROSS JOIN settings AS s
  WHERE x.early_monthly >= s.early_delete_min_monthly_cost

  UNION ALL
  SELECT
    x.project_id, x.environment, x.location, x.bucket, x.days,
    'RETRIEVAL_HEAVY_COLD_DATA', 'REVIEW',
    x.retrieval_gib_month_rate, CAST(NULL AS FLOAT64), 'GiB retrieved per month',
    FORMAT('retrieval %.2f per month for %.1f GiB (classes %s); cold storage %.0f GiB, %.2f per month; retrieval is %.0f%% of the cold storage cost',
           x.retrieval_monthly, x.retrieval_gib_month_rate, IFNULL(x.retrieval_classes, '?'), x.cold_gib, x.cold_monthly,
           IFNULL(100 * SAFE_DIVIDE(x.retrieval_monthly, x.cold_monthly), 0)),
    CAST(NULL AS FLOAT64),
    x.monthly_net,
    SAFE_DIVIDE(x.retrieval_net, x.retrieval_gib),
    'net retrieval price per GiB, billing export',
    'Data in a colder class is read often enough to pay retrieval fees. If the same data is read regularly, Standard or Autoclass (no retrieval fees) may cost less in total: compare retrieval plus cold storage with Standard storage for the data that is read, and check which objects or prefixes are read (Storage Insights, request logs).'
  FROM bx AS x
  CROSS JOIN settings AS s
  WHERE x.retrieval_monthly >= s.retrieval_min_monthly_cost

  UNION ALL
  SELECT
    x.project_id, x.environment, x.location, x.bucket, x.days,
    'REPLICATION_COST', 'REVIEW',
    x.geo_gib, CAST(NULL AS FLOAT64), 'GiB stored in a dual- or multi-region (monthly average)',
    FORMAT('%s bucket in %s: %.0f GiB, %.2f per month (%.5f per GiB-month)%s%s',
           IFNULL(x.location_type, '?'), IFNULL(x.location, '?'), x.geo_gib, x.geo_monthly, IFNULL(SAFE_DIVIDE(x.geo_net, x.geo_gib_month), 0),
           IFNULL(FORMAT('; account average regional Standard price %.5f per GiB-month', rs.price), ''),
           IF(x.replication_monthly > 0, FORMAT('; replication fees %.2f per month', x.replication_monthly), '')),
    CAST(NULL AS FLOAT64),
    x.monthly_net,
    SAFE_DIVIDE(x.geo_net, x.geo_gib_month),
    'bucket net dual- / multi-region storage price per GiB-month, billing export',
    'Dual- and multi-region buckets keep the data in two or more regions: a higher price per GiB, plus inter-region replication of writes (network SKUs, in the networking views). If this data does not need geo-redundancy (temporary, re-creatable, or already copied elsewhere), a regional bucket costs less. Moving it means copying to a new bucket (Storage Transfer Service).'
  FROM bx AS x
  CROSS JOIN settings AS s
  LEFT JOIN regional_std AS rs ON TRUE
  WHERE x.geo_monthly >= s.replication_min_monthly_cost

  UNION ALL
  SELECT
    x.project_id, x.environment, x.location, x.bucket, x.days,
    'SOFT_DELETE', 'REVIEW',
    x.soft_gib, CAST(NULL AS FLOAT64), 'GiB in soft-deleted objects (monthly average)',
    FORMAT('soft-delete storage %.2f per month for %.0f GiB; bucket net cost %.2f per month', x.soft_monthly, x.soft_gib, x.monthly_net),
    CAST(NULL AS FLOAT64),
    x.monthly_net,
    SAFE_DIVIDE(x.soft_net, x.soft_gib_month),
    'net soft-delete storage price per GiB-month, billing export',
    'Deleted and overwritten objects are kept, and billed, for the soft delete retention of the bucket (7 days by default). For buckets with heavy churn (temporary files, frequent overwrites), shorten the retention or turn soft delete off where versioning or backups already cover recovery.'
  FROM bx AS x
  CROSS JOIN settings AS s
  WHERE x.soft_monthly >= s.soft_delete_min_monthly_cost
)
SELECT
  a.as_of,
  'storage' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(x.environment, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  x.location,
  'gcs_bucket' AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  x.bucket AS resource_id,
  x.bucket AS resource_label,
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

-- 10a. Where does Cloud Storage money go? Net cost by cost type, storage class and location type, last 30 days.
--      Rows with cost_type OTHER or no storage_class show SKUs the classification does not know [S1].
SELECT cost_type, storage_class, location_type, ROUND(SUM(net_cost), 2) AS net_cost_30d, ROUND(SUM(gib_month), 1) AS gib_months,
       ROUND(SUM(operations)) AS operations, COUNT(DISTINCT bucket) AS buckets
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY cost_type, storage_class, location_type
ORDER BY net_cost_30d DESC;

-- 10b. The 25 most expensive buckets, last 30 days, with their split by cost type.
SELECT project_id, bucket, ANY_VALUE(location) AS location, ANY_VALUE(location_type) AS location_type,
       ROUND(SUM(net_cost), 2) AS net_cost_30d,
       ROUND(SUM(IF(cost_type = 'STORAGE', net_cost, 0)), 2) AS storage,
       ROUND(SUM(IF(cost_type IN ('CLASS_A_OPS', 'CLASS_B_OPS'), net_cost, 0)), 2) AS operations,
       ROUND(SUM(IF(cost_type NOT IN ('STORAGE', 'CLASS_A_OPS', 'CLASS_B_OPS'), net_cost, 0)), 2) AS other_fees,
       ROUND(SUM(IF(cost_type = 'STORAGE', gib_month, 0)) * 30.4 / COUNT(DISTINCT usage_date), 0) AS gib_stored_avg
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, bucket
ORDER BY net_cost_30d DESC
LIMIT 25;

-- 10c. What do the storage rules find? Rows and savings per rule.
SELECT rule, category, COUNT(*) AS buckets, ROUND(SUM(est_monthly_savings), 2) AS est_monthly_savings,
       ROUND(SUM(current_monthly_cost), 2) AS current_monthly_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_recommendations`
GROUP BY rule, category
ORDER BY est_monthly_savings DESC;
