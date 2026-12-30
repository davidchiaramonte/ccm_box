/* =====================================================================================
   14 - Combined view: every recommendation in one shape
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_recommendations      UNION ALL of the per-service recommendation views (files 04, 06-13).
     vw_co_summary              findings, estimated monthly savings and current monthly cost per service x
                                category x source.
     vw_co_summary_by_owner     the same per service budget owner (SBO) and FinOps member.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}

   The first 28 columns match vw_util_recommendations, the alerting toolkit's utilization module, so a
   dashboard built on this view can later switch to the deployed module. The last four columns (sbo_name,
   finops_member, service_name, service_class) come from the owner mapping (file 03).

   Skipped an optional file (no Bigtable metrics table, no GKE autoscaler tables)? Delete its line from the
   UNION below. Every view has the same 32 columns in the same order; check 14a lists any that don't.

   CAVEATS
     [X1] Savings don't add up across rows of the same resource: a Recommender row and a billing rule can
          describe the same VM, and a smaller node pool also lowers its idle capacity. Sum per service or use
          the top items, not a grand total. [REVIEW REQUIRED - X1]
     [X2] REVIEW rows have no savings figure by design: they need an engineer's look (architecture, traffic
          patterns, utilization that billing can't show).
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommendations`
OPTIONS (description = 'All cost optimization findings (billing rules, customer metrics tables, Recommender) in one shape')
AS
SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_commitment_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_storage_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_logging_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_recommendations`
UNION ALL SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender_recommendations`;

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_summary`
OPTIONS (description = 'Cost optimization findings per service x category x source')
AS
SELECT
  service,
  category,
  source,
  COUNT(*) AS findings,
  COUNT(DISTINCT project_id) AS projects,
  ROUND(SUM(est_monthly_savings), 2) AS est_monthly_savings,
  ROUND(SUM(current_monthly_cost), 2) AS current_monthly_cost,
  MAX(as_of) AS as_of
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommendations`
GROUP BY service, category, source;

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_summary_by_owner`
OPTIONS (description = 'Cost optimization findings per service budget owner and FinOps member')
AS
SELECT
  IFNULL(sbo_name, '(unmapped)') AS sbo_name,
  IFNULL(finops_member, '(none)') AS finops_member,
  service,
  COUNT(*) AS findings,
  COUNTIF(category = 'COST') AS cost_findings,
  ROUND(SUM(est_monthly_savings), 2) AS est_monthly_savings,
  ROUND(SUM(current_monthly_cost), 2) AS current_monthly_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommendations`
GROUP BY sbo_name, finops_member, service;

-- ---------------------------------------------------------------------------------------
-- Checks (read-only)
-- ---------------------------------------------------------------------------------------

-- 14a. Do all recommendation views match the 32-column contract? Each row is a column that is missing,
--      extra, renamed, retyped or out of place. No rows means the UNION above will work.
WITH contract AS (
  SELECT pos AS ordinal_position, name AS column_name, type AS data_type
  FROM UNNEST([
    STRUCT(1 AS pos, 'as_of' AS name, 'TIMESTAMP' AS type),
    (2, 'service', 'STRING'), (3, 'source', 'STRING'), (4, 'project_id', 'STRING'),
    (5, 'environment', 'STRING'), (6, 'owner_email', 'STRING'), (7, 'department_name', 'STRING'),
    (8, 'location', 'STRING'), (9, 'resource_type', 'STRING'), (10, 'parent_id', 'STRING'),
    (11, 'resource_id', 'STRING'), (12, 'resource_label', 'STRING'), (13, 'rule', 'STRING'),
    (14, 'category', 'STRING'), (15, 'current_value', 'FLOAT64'), (16, 'recommended_value', 'FLOAT64'),
    (17, 'unit', 'STRING'), (18, 'utilization_summary', 'STRING'), (19, 'est_monthly_savings', 'FLOAT64'),
    (20, 'current_monthly_cost', 'FLOAT64'), (21, 'unit_price', 'FLOAT64'), (22, 'price_basis', 'STRING'),
    (23, 'cud_covered', 'BOOL'), (24, 'window_days', 'INT64'), (25, 'hours_observed', 'INT64'),
    (26, 'details', 'STRING'), (27, 'recommender_name', 'STRING'), (28, 'recommender_subtype', 'STRING'),
    (29, 'sbo_name', 'STRING'), (30, 'finops_member', 'STRING'), (31, 'service_name', 'STRING'),
    (32, 'service_class', 'STRING')
  ])
),
actual AS (
  SELECT table_name, ordinal_position, column_name, data_type
  FROM `{{PROJECT_ID}}.{{DATASET}}.INFORMATION_SCHEMA.COLUMNS`
  WHERE table_name = 'vw_co_recommendations' OR table_name LIKE 'vw\\_co\\_%\\_recommendations'
),
expected AS (
  SELECT v.table_name, c.*
  FROM (SELECT DISTINCT table_name FROM actual) AS v
  CROSS JOIN contract AS c
)
SELECT table_name, ordinal_position, a.column_name, a.data_type,
       e.column_name AS expected_column, e.data_type AS expected_type
FROM actual AS a
FULL JOIN expected AS e USING (table_name, ordinal_position)
WHERE a.column_name IS DISTINCT FROM e.column_name OR a.data_type IS DISTINCT FROM e.data_type
ORDER BY table_name, ordinal_position;

-- 14b. Top 50 findings by estimated monthly savings, then by current cost.
SELECT service, rule, category, project_id, resource_label, est_monthly_savings, current_monthly_cost,
       sbo_name, finops_member, details
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommendations`
ORDER BY est_monthly_savings DESC NULLS LAST, current_monthly_cost DESC NULLS LAST
LIMIT 50;
