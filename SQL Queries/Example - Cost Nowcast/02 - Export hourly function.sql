/*
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
*/

/* =====================================================================================
   EXAMPLE: COST NOWCAST - FILE 02 of 07
   tvf_export_hourly: the billing export "as it looked" at any point in time
   -------------------------------------------------------------------------------------
   Aggregates the standard export to usage hour x billing account x project x service x SKU x
   region x consumption model, using ONLY rows with export_time <= as_of. Passing a past as_of
   replays exactly what was visible then, which is what makes backtesting possible.

   Also classifies resource-CUD fee SKUs ("Commitment v1: ...") and CUD-eligible Compute Engine
   core/RAM usage into commitment buckets (machine series x Core/Ram x region).
   [REVIEW REQUIRED - K6] Net cost = cost + all credits except promotions; tax rows are excluded. This matches
   the CCM toolkit's total_net_cost (definitions/output/03_reporting_view.sqlx). If you change that
   definition, change other_credits below the same way.
   [REVIEW REQUIRED - K3] Bucket parsing relies on SKU description wording (e.g. "N2D AMD Instance Core
   running in ..."). Spot/preemptible, extended memory and sole-tenancy SKUs are excluded.
   ===================================================================================== */

CREATE OR REPLACE TABLE FUNCTION `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_export_hourly`(as_of TIMESTAMP, window_start TIMESTAMP)
OPTIONS (description = 'Standard billing export aggregated hourly as visible at as_of (export_time <= as_of)')
AS (
  WITH hourly AS (
    SELECT
      TIMESTAMP_TRUNC(usage_start_time, HOUR)               AS usage_hour,
      billing_account_id,
      project.id                                            AS project_id,
      service.description                                   AS service,
      sku.id                                                AS sku_id,
      sku.description                                       AS sku_description,
      COALESCE(NULLIF(location.region, ''), 'global')       AS region,
      IFNULL(consumption_model.id, '')                      AS consumption_model_id,
      ANY_VALUE(usage.pricing_unit)                         AS pricing_unit,
      SUM(usage.amount_in_pricing_units)                    AS usage_amount,
      SUM(cost)                                             AS gross_cost,
      SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
           WHERE c.type = 'COMMITTED_USAGE_DISCOUNT'))      AS resource_cud_credits,
      SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c
           WHERE IFNULL(c.type, '') NOT IN ('COMMITTED_USAGE_DISCOUNT', 'PROMOTION'))) AS other_credits,  -- K6
      MIN(export_time)                                      AS first_export_time,
      MAX(export_time)                                      AS last_export_time
    FROM `{{STANDARD_EXPORT}}`
    WHERE _PARTITIONTIME >= TIMESTAMP_SUB(window_start, INTERVAL 1 DAY)
      AND export_time <= as_of
      AND usage_start_time >= window_start
      AND usage_start_time < as_of
      AND IFNULL(cost_type, 'regular') != 'tax'
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  )
  SELECT
    h.*,
    -- Resource fee: "Commitment v1: ...", or the older "Commitment: <family> Core|Ram running in ..." naming (C2)
    (STARTS_WITH(h.sku_description, 'Commitment v1:')
     OR REGEXP_CONTAINS(h.sku_description, r'(?i)^Commitment: .+ (Core|Ram) running in ')) AS is_resource_cud_fee,
    IF(h.service = 'Compute Engine',
       COALESCE(REGEXP_EXTRACT(h.sku_description, r'^(?:Commitment v1: )?([A-Z][0-9]+[A-Z]?)\b'),
                IF(REGEXP_CONTAINS(h.sku_description, r'^Commitment v1: (Cpu|Ram) in '), 'N1', NULL),
                -- C2 SKUs have no series prefix ("Compute optimized Core running in ...")
                IF(REGEXP_CONTAINS(h.sku_description, r'(?i)^(?:Commitment: )?Compute optimized (Core|Ram) running in '), 'C2', NULL)),
       NULL) AS cud_series,
    CASE
      WHEN h.service != 'Compute Engine' THEN NULL
      WHEN REGEXP_CONTAINS(LOWER(h.sku_description), r'\b(core|cpu)\b') THEN 'Core'
      WHEN REGEXP_CONTAINS(LOWER(h.sku_description), r'\bram\b') THEN 'Ram'
    END AS cud_resource,
    (h.service = 'Compute Engine'
     AND NOT STARTS_WITH(h.sku_description, 'Commitment')
     AND NOT REGEXP_CONTAINS(LOWER(h.sku_description), r'spot|preemptible|extended|sole tenancy|licens')
     AND (   (REGEXP_CONTAINS(h.sku_description, r'^[A-Z][0-9]+[A-Z]? ')
              AND REGEXP_CONTAINS(LOWER(h.sku_description), r'instance (core|ram)|custom instance (core|ram)'))
          OR REGEXP_CONTAINS(h.sku_description, r'(?i)^Compute optimized (Core|Ram) running in '))
     AND h.pricing_unit IN ('hour', 'gibibyte hour')) AS is_cud_eligible_usage
  FROM hourly AS h
);

-- Diagnostic: how far behind real time each service's export currently is.
CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.vw_export_freshness`
OPTIONS (description = 'Latest usage hour visible per service and hours behind now')
AS
SELECT
  service.description AS service,
  MAX(usage_end_time) AS latest_usage_end,
  ROUND(TIMESTAMP_DIFF(CURRENT_TIMESTAMP(), MAX(usage_end_time), MINUTE) / 60, 1) AS hours_behind_now,
  MAX(export_time) AS latest_export_time
FROM `{{STANDARD_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 3 DAY)
GROUP BY 1;
