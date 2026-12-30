/* =====================================================================================
   07 - Commitments: committed use discount (CUD) utilization per commitment pool, and checks
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_commitment_utilization     One row per day x commitment pool, last 30 days, from the STANDARD billing
                                      export (hourly rows, credits by type). Billing-account level: the export
                                      covers every project that shares the commitments. Same logic as the alerting
                                      toolkit's vw_cud_utilization_daily, plus the commitment's project and the
                                      eligible usage left outside each resource commitment.
     vw_co_commitment_recommendations UNDERUSED_COMMITMENT and COVERAGE_GAP per pool, in the common 32-column shape
                                      (source = BILLING, service = 'commitment').

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{STANDARD_EXPORT}}, {{TIME_ZONE}}

   Pools (utilization is computed per hour, as a commitment applies hour by hour, then summed per day):
     Resource CUDs ("Commitment v1: <series> Cpu / Ram in <geo>"), one pool per series x vCPU / RAM x region:
       committed = fee SKU usage (vCPUs or GiB per hour)
       used      = usage covered by COMMITTED_USAGE_DISCOUNT credits (usage x |credit| / cost)
       idle cost = fee x unused share, per hour
     Spend-based CUDs, new data model (e.g. Compute flexible, Cloud SQL, Cloud Run), one pool per fee SKU name, i.e.
     per commitment including its region and term ("cloud sql us west1 3y"):
       committed = fee ($/h); used = FEE_UTILIZATION_OFFSET credits; idle = fee + offset (exact, as billed)
     Spend-based CUDs, legacy model ("Commitment - dollar based ..." fees):
       used = COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE credits x (1 - the term's discount), matched to the fee pool by
       name (approximate) [K2]
   is_settled = the day is at least settle_days (2) old: credits and fee offsets can arrive late.
   uncovered_avg / uncovered_cost (resource pools only) = Compute Engine vCPU or RAM usage of the pool's series and
   region that no CUD covered: not Spot / preemptible / free tier, not billed under a spend-based CUD, minus any CUD
   credit; its cost is at on-demand prices before sustained-use discounts.

   Rules (settled days of the last 30; monthly = total x 30.4 / settled days; thresholds in the settings CTE):
     UNDERUSED_COMMITMENT (COST)  unused share of the pool's fees >= min_unused_pct (10%, the alerting toolkit's
                                  default) and unused fees >= min_monthly_idle (100) per month.
                                  est_monthly_savings = the unused fees per month: what committing less at renewal
                                  would save at the current usage (or what moving eligible usage onto it saves now).
     COVERAGE_GAP (REVIEW)        resource pools only: eligible usage left outside the commitment of the same series,
                                  vCPU / RAM and region costs >= gap_min_monthly (500) per month at on-demand prices.

   CAVEATS
     [K1] [REVIEW REQUIRED - K1] GPU, local SSD and other commitments without a vCPU / RAM resource are not covered.
          C2 ("Compute optimized") fees are mapped to C2; memory-optimized (M1 / M2) and other fee SKUs without a
          series are skipped (never treated as spend-based).
     [K2] [REVIEW REQUIRED - K2] Legacy spend-based figures assume the default flexible CUD discounts (28% for
          1 year, 46% for 3 years); set legacy_discount_1y / _3y if the account has other terms.
     [K3] Unlike the alerting toolkit's view, N1 custom machine types ("Custom Instance Core / Ram running in ...")
          count as N1 usage, so N1 commitments used by custom VMs don't look idle.
     [K4] The project of a pool is the project billed for most of its fee (fee_projects = how many projects it is
          spread over). With CUD sharing the commitment serves the whole billing account; owners come from that
          project.
     [K5] Commitments can't be cancelled: savings come at renewal, or now by moving eligible usage onto them.
          Spend-based pools whose usage spans several services (Compute flexible) show the fee side only.
     [K6] Cost of querying: one pass over the standard export's last ~33 daily partitions (a few columns), on every
          query. Credits arriving more than 3 days late are missed.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_commitment_utilization`
OPTIONS (description = 'Committed use discount utilization per day x commitment pool (resource and spend-based CUDs), from the standard billing export (cost optimization pack)')
AS
WITH
settings AS (
  SELECT
    2 AS settle_days,            -- a day is settled (credits and fee offsets have arrived) once it is this many days old
    0.28 AS legacy_discount_1y,  -- [K2] legacy spend-based CUDs: 1-year discount, turns dollar-based credits into commitment dollars
    0.46 AS legacy_discount_3y   -- [K2] legacy spend-based CUDs: 3-year discount
),
base AS (
  SELECT
    TIMESTAMP_TRUNC(e.usage_start_time, HOUR) AS usage_hour,
    e.project.id AS project_id,
    e.service.description AS service,
    e.sku.id AS sku_id,
    e.sku.description AS sku_description,
    COALESCE(NULLIF(e.location.region, ''), 'global') AS region,
    e.usage.amount_in_pricing_units AS usage_amount,
    e.cost,
    IFNULL(e.consumption_model.description, 'Default') NOT IN ('Default', '') AS spend_cud_usage,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(e.credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT') AS rcud_credits,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(e.credits) AS c WHERE c.type = 'FEE_UTILIZATION_OFFSET') AS fee_offset,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(e.credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE') AS legacy_credits,
    (SELECT ANY_VALUE(c.name) FROM UNNEST(e.credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE') AS legacy_credit_name,
    (SELECT IFNULL(SUM(c.amount * (1 - IF(REGEXP_CONTAINS(LOWER(c.name), r'\b3[ -]?years?\b'),
                                          s.legacy_discount_3y, s.legacy_discount_1y))), 0)
     FROM UNNEST(e.credits) AS c WHERE c.type = 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE') AS legacy_fee_credits
  FROM `{{STANDARD_EXPORT}}` AS e
  CROSS JOIN settings AS s
  WHERE e._PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 33 DAY)
    AND e.usage_start_time >= TIMESTAMP(DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY), '{{TIME_ZONE}}')
    AND IFNULL(e.cost_type, 'regular') != 'tax'
    -- Commitment fees, rows that consumed a commitment, and Compute Engine vCPU / RAM usage (for uncovered usage)
    AND (STARTS_WITH(LOWER(e.sku.description), 'commitment')
         OR EXISTS (SELECT 1 FROM UNNEST(e.credits) AS c
                    WHERE c.type IN ('COMMITTED_USAGE_DISCOUNT', 'FEE_UTILIZATION_OFFSET', 'COMMITTED_USAGE_DISCOUNT_DOLLAR_BASE'))
         OR (e.service.description = 'Compute Engine' AND REGEXP_CONTAINS(LOWER(e.sku.description), r'\b(core|cpu|ram)\b')))
),
classified AS (
  SELECT b.*,
    IF(b.service = 'Compute Engine',
       COALESCE(REGEXP_EXTRACT(b.sku_description, r'^(?:Commitment v1: )?([A-Z][0-9]+[A-Z]?)\b'),
                IF(REGEXP_CONTAINS(b.sku_description, r'^Commitment v1: (Cpu|Ram) in '), 'N1', NULL),
                -- [K3] N1 custom machine types draw on N1 commitments
                IF(REGEXP_CONTAINS(b.sku_description, r'^Custom (Extended )?Instance (Core|Ram) running in '), 'N1', NULL),
                -- C2 SKUs have no series prefix ("Compute optimized Core running in ...", fee
                -- "Commitment: Compute optimized Core running in ... for 1 Year")
                IF(REGEXP_CONTAINS(b.sku_description, r'(?i)^(?:Commitment: )?Compute optimized (Core|Ram) running in '), 'C2', NULL)),
       NULL) AS cud_series,
    CASE WHEN REGEXP_CONTAINS(LOWER(b.sku_description), r'\b(core|cpu)\b') THEN 'Core'
         WHEN REGEXP_CONTAINS(LOWER(b.sku_description), r'\bram\b') THEN 'Ram' END AS cud_resource,
    -- Resource fee: "Commitment v1: ...", or the older "Commitment: <family> Core|Ram running in ..." naming (C2)
    (STARTS_WITH(b.sku_description, 'Commitment v1:') OR REGEXP_CONTAINS(b.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in ')) AS is_resource_fee,
    (NOT (STARTS_WITH(b.sku_description, 'Commitment v1:') OR REGEXP_CONTAINS(b.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in '))
     AND (REGEXP_CONTAINS(b.sku_description, r'(?i)^commitment\s*(:|-\s*dollar)')
          OR LOGICAL_OR(b.fee_offset != 0) OVER (PARTITION BY b.sku_id))) AS is_spend_fee,
    -- vCPU / RAM usage a resource CUD could cover: not a fee, not Spot / preemptible / free tier, not under a spend-based CUD
    (b.service = 'Compute Engine' AND b.cost > 0 AND NOT b.spend_cud_usage
     AND NOT STARTS_WITH(LOWER(b.sku_description), 'commitment')
     AND NOT REGEXP_CONTAINS(LOWER(b.sku_description), r'preemptible|spot|free tier')) AS is_eligible_usage
  FROM base AS b
),
pool_names AS (
  -- Commitment pool name: description without "Commitment", "CUD", "dollar based", the term, etc. A region in
  -- the name (regional commitments, "Cloud SQL Committed Use Discounts - us-west1 - 3 Year") and the term
  -- follow ("cloud sql us west1 3y"), so each commitment is its own pool. Legacy dollar-based names get no term
  -- (their credits don't name one reliably).
  SELECT s,
         CONCAT(TRIM(REGEXP_REPLACE(
           REGEXP_REPLACE(LOWER(IFNULL(s, '')),
             r'committed use discounts?|commitments?|\bcuds?\b|\bdiscounts?\b|dollar[ -]based|spend[ -]based|\bv1\b|\bfee\b|\bfor\b|\b[0-9]+[ -]?(years?|yr)\b|\bterm\b|\b(?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+\b',
             ' '),
           r'[^a-z0-9]+', ' ')),
           IFNULL(CONCAT(' ', REPLACE(REGEXP_EXTRACT(LOWER(IFNULL(s, '')),
             r'\b((?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+)\b'), '-', ' ')), ''),
           IFNULL(CONCAT(' ', IF(REGEXP_CONTAINS(LOWER(IFNULL(s, '')), r'dollar[ -]based'), NULL,
             CONCAT(REGEXP_EXTRACT(LOWER(IFNULL(s, '')), r'\b([0-9]+)[ -]?(?:years?|yr)\b'), 'y'))), '')) AS pool_name,
         REGEXP_EXTRACT(LOWER(IFNULL(s, '')),
           r'\b((?:us|europe|asia|australia|northamerica|southamerica|me|africa)-[a-z]+[0-9]+)\b') AS pool_region
  FROM (SELECT DISTINCT sku_description AS s FROM classified WHERE is_spend_fee
        UNION DISTINCT
        SELECT DISTINCT legacy_credit_name FROM classified WHERE legacy_credit_name IS NOT NULL)
),

-- Resource CUDs ------------------------------------------------------------------------------
res_hourly AS (
  SELECT usage_hour, cud_series, cud_resource, region,
         SUM(IF(is_resource_fee, usage_amount, 0)) AS committed,
         SUM(IF(is_resource_fee, cost, 0)) AS committed_cost,
         SUM(IF(NOT is_resource_fee AND rcud_credits != 0 AND cost > 0, usage_amount * LEAST(1, -rcud_credits / cost), 0)) AS used,
         -- eligible usage no CUD credit covered (resource or legacy spend-based)
         SUM(IF(is_eligible_usage, usage_amount * GREATEST(0, 1 - LEAST(1, SAFE_DIVIDE(-(rcud_credits + legacy_credits), cost))), 0)) AS uncovered,
         SUM(IF(is_eligible_usage, cost * GREATEST(0, 1 - LEAST(1, SAFE_DIVIDE(-(rcud_credits + legacy_credits), cost))), 0)) AS uncovered_cost
  FROM classified
  WHERE cud_series IS NOT NULL AND cud_resource IS NOT NULL
    AND (is_resource_fee OR rcud_credits != 0 OR is_eligible_usage)
  GROUP BY 1, 2, 3, 4
),
res_daily AS (
  SELECT DATE(usage_hour, '{{TIME_ZONE}}') AS usage_date, 'RESOURCE' AS commitment_type, 'RESOURCE' AS pricing_model,
         CONCAT('RESOURCE|', cud_series, '|', cud_resource, '|', region) AS pool_key,
         CONCAT(cud_series, IF(cud_resource = 'Core', ' vCPU', ' RAM')) AS commitment_label,
         region, IF(cud_resource = 'Core', 'vCPU', 'GiB') AS unit,
         COUNT(*) AS commitment_hours,
         AVG(committed) AS committed_avg,
         AVG(LEAST(committed, used)) AS used_avg,
         SUM(committed_cost) AS committed_cost,
         SUM(committed_cost * SAFE_DIVIDE(GREATEST(0, committed - used), committed)) AS idle_cost,
         AVG(uncovered) AS uncovered_avg,
         SUM(uncovered_cost) AS uncovered_cost
  FROM res_hourly
  WHERE committed > 0
  GROUP BY 1, 2, 3, 4, 5, 6, 7
),

-- Spend-based CUDs ---------------------------------------------------------------------------
spend_fee_hourly AS (
  SELECT c.usage_hour, CONCAT('SPEND|', n.pool_name) AS pool_key, ANY_VALUE(n.pool_region) AS fee_region,
         STRING_AGG(DISTINCT c.sku_description, ' + ' ORDER BY c.sku_description) AS label,
         SUM(c.cost) AS committed_cost, -SUM(c.fee_offset) AS offset_used,
         LOGICAL_AND(REGEXP_CONTAINS(c.sku_description, r'(?i)dollar[ -]based')) AS legacy_name
  FROM classified AS c JOIN pool_names AS n ON n.s = c.sku_description
  WHERE c.is_spend_fee
  GROUP BY 1, 2
),
spend_pools AS (
  SELECT pool_key, LOGICAL_AND(legacy_name) AND SUM(offset_used) = 0 AS is_legacy
  FROM spend_fee_hourly GROUP BY 1
),
legacy_used AS (
  -- Legacy credits matched to the fee pool with the same name, or to the only legacy pool there is
  SELECT c.usage_hour, CONCAT('SPEND|', n.pool_name) AS credit_pool, -SUM(c.legacy_fee_credits) AS used
  FROM classified AS c JOIN pool_names AS n ON n.s = c.legacy_credit_name
  WHERE c.legacy_credit_name IS NOT NULL
  GROUP BY 1, 2
),
legacy_map AS (
  SELECT DISTINCT u.credit_pool, p.pool_key
  FROM (SELECT DISTINCT credit_pool FROM legacy_used) AS u
  CROSS JOIN (SELECT (SELECT COUNTIF(is_legacy) FROM spend_pools) = 1
                     AND (SELECT COUNT(DISTINCT credit_pool) FROM legacy_used) = 1 AS is_single) AS one
  JOIN spend_pools AS p
    ON p.is_legacy AND (p.pool_key = u.credit_pool OR one.is_single)
),
spend_hourly AS (
  SELECT f.usage_hour, f.pool_key, ANY_VALUE(f.label) AS label, ANY_VALUE(f.fee_region) AS fee_region,
         ANY_VALUE(p.is_legacy) AS is_legacy,
         ANY_VALUE(f.committed_cost) AS committed_cost,
         LEAST(ANY_VALUE(f.committed_cost),
               IF(ANY_VALUE(p.is_legacy), IFNULL(SUM(l.used), 0), ANY_VALUE(f.offset_used))) AS used
  FROM spend_fee_hourly AS f
  JOIN spend_pools AS p USING (pool_key)
  LEFT JOIN legacy_map AS m ON m.pool_key = f.pool_key
  LEFT JOIN legacy_used AS l ON l.credit_pool = m.credit_pool AND l.usage_hour = f.usage_hour
  GROUP BY 1, 2
),
spend_daily AS (
  SELECT DATE(usage_hour, '{{TIME_ZONE}}') AS usage_date, 'SPEND' AS commitment_type,
         IF(ANY_VALUE(is_legacy), 'SPEND_LEGACY', 'SPEND_NEW') AS pricing_model, pool_key,
         ANY_VALUE(label) AS commitment_label, IFNULL(ANY_VALUE(fee_region), 'global') AS region, '$/h' AS unit,
         COUNT(*) AS commitment_hours,
         AVG(committed_cost) AS committed_avg,
         AVG(GREATEST(0, used)) AS used_avg,
         SUM(committed_cost) AS committed_cost,
         SUM(GREATEST(0, committed_cost - GREATEST(0, used))) AS idle_cost,
         CAST(NULL AS FLOAT64) AS uncovered_avg,
         CAST(NULL AS FLOAT64) AS uncovered_cost
  FROM spend_hourly
  WHERE committed_cost > 0
  GROUP BY usage_date, pool_key
),

-- [K4] The project billed for most of each pool's fee ------------------------------------------
fee_projects AS (
  SELECT pool_key,
         ARRAY_AGG(project_id IGNORE NULLS ORDER BY fee DESC LIMIT 1)[SAFE_OFFSET(0)] AS project_id,
         COUNT(DISTINCT project_id) AS fee_projects
  FROM (
    SELECT CONCAT('RESOURCE|', cud_series, '|', cud_resource, '|', region) AS pool_key, project_id, SUM(cost) AS fee
    FROM classified
    WHERE is_resource_fee AND cud_series IS NOT NULL AND cud_resource IS NOT NULL
    GROUP BY 1, 2
    UNION ALL
    SELECT CONCAT('SPEND|', n.pool_name), c.project_id, SUM(c.cost)
    FROM classified AS c JOIN pool_names AS n ON n.s = c.sku_description
    WHERE c.is_spend_fee
    GROUP BY 1, 2
  )
  GROUP BY pool_key
),
pools AS (
  SELECT usage_date, commitment_type, pricing_model, pool_key, commitment_label, region, unit, commitment_hours,
         committed_avg, used_avg, committed_cost, idle_cost, uncovered_avg, uncovered_cost
  FROM res_daily
  UNION ALL
  SELECT usage_date, commitment_type, pricing_model, pool_key, commitment_label, region, unit, commitment_hours,
         committed_avg, used_avg, committed_cost, idle_cost, uncovered_avg, uncovered_cost
  FROM spend_daily
)
SELECT
  p.usage_date, p.commitment_type, p.pricing_model, p.pool_key, p.commitment_label, p.region, p.unit,
  f.project_id, f.fee_projects,
  p.commitment_hours,
  p.committed_avg, p.used_avg, p.committed_avg - p.used_avg AS idle_avg,
  p.committed_cost, p.committed_cost - p.idle_cost AS used_cost, p.idle_cost,
  SAFE_DIVIDE(p.committed_cost - p.idle_cost, p.committed_cost) AS utilization_pct,
  SAFE_DIVIDE(p.idle_cost, p.committed_cost) AS idle_pct,
  p.uncovered_avg, p.uncovered_cost,
  p.usage_date <= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL s.settle_days DAY) AS is_settled
FROM pools AS p
CROSS JOIN settings AS s
LEFT JOIN fee_projects AS f USING (pool_key);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_commitment_recommendations`
OPTIONS (description = 'Commitment checks (under-used commitments, coverage gaps) in the common recommendations shape (cost optimization pack)')
AS
WITH settings AS (
  SELECT
    0.10 AS min_unused_pct,     -- UNDERUSED_COMMITMENT: unused share of the pool's fees over its settled days (0.10 = under 90% used)
    100.0 AS min_monthly_idle,  -- UNDERUSED_COMMITMENT: and at least this much unused fee per month
    500.0 AS gap_min_monthly    -- COVERAGE_GAP: on-demand cost per month of eligible usage outside a resource commitment
),
u AS (
  SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_commitment_utilization`
  WHERE is_settled AND usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
),
span AS (
  SELECT MAX(usage_date) AS last_date FROM u
),
pools AS (
  SELECT
    pool_key,
    ANY_VALUE(commitment_type) AS commitment_type,
    ANY_VALUE(pricing_model) AS pricing_model,
    ANY_VALUE(commitment_label) AS commitment_label,
    ANY_VALUE(region) AS region,
    ANY_VALUE(unit) AS unit,
    ANY_VALUE(project_id) AS project_id,
    ANY_VALUE(fee_projects) AS fee_projects,
    COUNT(*) AS days,
    SUM(commitment_hours) AS hours,
    AVG(committed_avg) AS committed_avg,
    AVG(used_avg) AS used_avg,
    SUM(committed_cost) AS committed_cost,
    SUM(idle_cost) AS idle_cost,
    AVG(uncovered_avg) AS uncovered_avg,
    SUM(uncovered_cost) AS uncovered_cost,
    SAFE_DIVIDE(SUM(committed_cost), SUM(committed_avg * commitment_hours)) AS fee_per_unit_hour,
    STRING_AGG(FORMAT('%.0f%%', 100 * IFNULL(utilization_pct, 0)), ', ' ORDER BY usage_date DESC LIMIT 7) AS last_days
  FROM u
  GROUP BY pool_key
),
p AS (
  SELECT
    pools.*,
    SAFE_DIVIDE(committed_cost - idle_cost, committed_cost) AS utilization,
    idle_cost * 30.4 / days AS monthly_idle,
    committed_cost * 30.4 / days AS monthly_fee,
    uncovered_cost * 30.4 / days AS monthly_uncovered,
    CONCAT(commitment_label, IF(commitment_type = 'RESOURCE', CONCAT(' in ', region), '')) AS label
  FROM pools
),
r_under AS (
  SELECT
    p.project_id, p.region AS location, IF(p.commitment_type = 'RESOURCE', 'resource commitment', 'spend-based commitment') AS resource_type,
    p.pool_key AS resource_id, p.label AS resource_label,
    'UNDERUSED_COMMITMENT' AS rule, 'COST' AS category,
    p.committed_avg AS current_value, p.used_avg AS recommended_value, p.unit,
    FORMAT('%.0f%% used: %.2f of %.2f %s on average over %d settled days', 100 * p.utilization, p.used_avg, p.committed_avg, p.unit, p.days) AS utilization_summary,
    ROUND(p.monthly_idle, 2) AS est_monthly_savings,
    p.monthly_fee AS current_monthly_cost,
    IF(p.commitment_type = 'RESOURCE', p.fee_per_unit_hour, NULL) AS unit_price,
    CONCAT('commitment fee, standard export',
           IF(p.pricing_model = 'SPEND_LEGACY', ' (legacy spend-based: approximate)', '')) AS price_basis,
    CONCAT(
      CASE p.commitment_type
        WHEN 'RESOURCE' THEN FORMAT('Resource CUD %s: on average %.1f of %.1f %s used (%.0f%%) over %d settled days; unused fees about %.2f per month. ',
                                    p.label, p.used_avg, p.committed_avg, p.unit, 100 * p.utilization, p.days, p.monthly_idle)
        ELSE FORMAT('Spend-based CUD %s: on average %.2f of %.2f per hour used (%.0f%%) over %d settled days; unused fees about %.2f per month%s. ',
                    p.label, p.used_avg, p.committed_avg, 100 * p.utilization, p.days, p.monthly_idle,
                    IF(p.pricing_model = 'SPEND_LEGACY', ' (legacy model: approximate, from dollar-based credits and the default discounts)', ' (fee minus fee utilization offsets, as billed)'))
      END,
      FORMAT('Last days, newest first: %s. ', IFNULL(p.last_days, 'n/a')),
      IF(p.commitment_type = 'RESOURCE',
         'Resource CUDs cannot be cancelled: move eligible VMs onto it (same series and region, in any project that shares the CUD), or commit less at renewal.',
         'Shift eligible spend under it, check that the projects using it share the CUD, or commit less at the next purchase or renewal.'),
      IF(IFNULL(p.fee_projects, 0) > 1, FORMAT(' The fee is spread over %d projects.', p.fee_projects), '')) AS details,
    p.hours
  FROM p CROSS JOIN settings AS s
  WHERE SAFE_DIVIDE(p.idle_cost, p.committed_cost) >= s.min_unused_pct
    AND p.monthly_idle >= s.min_monthly_idle
),
r_gap AS (
  SELECT
    p.project_id, p.region AS location, 'resource commitment' AS resource_type,
    p.pool_key AS resource_id, p.label AS resource_label,
    'COVERAGE_GAP' AS rule, 'REVIEW' AS category,
    p.uncovered_avg AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, p.unit,
    FORMAT('%.1f %s on demand next to %.1f %s committed (%.0f%% used)', p.uncovered_avg, p.unit, p.committed_avg, p.unit, 100 * p.utilization) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    p.monthly_uncovered AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'on-demand cost of eligible usage outside commitments, before sustained-use discounts, standard export' AS price_basis,
    CONCAT(
      FORMAT('On average %.1f %s of %s usage in %s ran on demand (%.2f per month at on-demand prices) while the account has a resource commitment for it (%.1f %s, %.0f%% used). ',
             p.uncovered_avg, p.unit, p.commitment_label, p.region, p.monthly_uncovered, p.committed_avg, p.unit, 100 * p.utilization),
      IF(p.utilization >= 1 - s.min_unused_pct,
         'The commitment is fully used: consider a larger commitment for the steady part at the next purchase (see the Recommender commitment recommendations in vw_co_recommender).',
         'The commitment is not fully used at the same time: check CUD sharing, since usage in projects that do not share the commitment cannot draw on it.')) AS details,
    p.hours
  FROM p CROSS JOIN settings AS s
  WHERE p.commitment_type = 'RESOURCE'
    AND p.monthly_uncovered >= s.gap_min_monthly
),
rules AS (
  SELECT * FROM r_under
  UNION ALL
  SELECT * FROM r_gap
),
proj AS (
  SELECT project_id, ANY_VALUE(env_label) AS env_label
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  GROUP BY project_id
)
SELECT
  TIMESTAMP(DATE_ADD(sp.last_date, INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of,
  'commitment' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(pj.env_label, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  r.location,
  r.resource_type,
  CAST(NULL AS STRING) AS parent_id,
  r.resource_id,
  r.resource_label,
  r.rule,
  r.category,
  ROUND(r.current_value, 2) AS current_value,
  ROUND(r.recommended_value, 2) AS recommended_value,
  r.unit,
  r.utilization_summary,
  r.est_monthly_savings,
  ROUND(r.current_monthly_cost, 2) AS current_monthly_cost,
  ROUND(r.unit_price, 6) AS unit_price,
  r.price_basis,
  TRUE AS cud_covered,
  30 AS window_days,
  r.hours AS hours_observed,
  r.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM rules AS r
CROSS JOIN span AS sp
LEFT JOIN proj AS pj USING (project_id)
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- ---------------------------------------------------------------------------------------
-- Checks (read-only; run each on its own)
-- ---------------------------------------------------------------------------------------

-- 7a. How well are the commitments used? Each pool over its settled days in the last 30: average committed and
--     used amount, utilization, fees and unused fees per month, and eligible usage left on demand next to it.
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

-- 7b. Where does Compute Engine vCPU / RAM run without a commitment? Account-wide (GKE nodes included) coverage per
--     series x vCPU / RAM x region, last 30 days, from the standard export. covered = CUD credits (resource and legacy
--     spend-based) or usage billed under a spend-based CUD; on-demand cost is before sustained-use discounts.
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
