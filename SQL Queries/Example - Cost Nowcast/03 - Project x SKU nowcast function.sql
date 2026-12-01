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
   EXAMPLE: COST NOWCAST - FILE 03 of 07
   tvf_nowcast_project_sku: provisional net cost per usage hour x project x SKU x region
   -------------------------------------------------------------------------------------
   For every key-hour in the last 96 hours (as of as_of):
     SETTLED        age >= settled_after_hours               -> observed net (final)
     MATURING       age >= maturing_after_hours              -> observed gross + estimated credits
     RECENT         younger, observed gross >= run rate      -> observed gross + estimated credits
     RECENT_FILLED  younger, not exported yet or exported    -> run-rate gross + estimated credits
                    below the key's run rate (partial)

   Gross for recent hours ("run-rate floor"): usage hours younger than maturing_after_hours are
   still arriving - a key-hour can land in several export batches, and some keys land hours
   after others. For those hours:  estimated gross = GREATEST(observed gross, key run rate).
   The key run rate is the MEDIAN hourly gross of the key over the run_rate_hours hours just
   before the maturing boundary (or since the key first appeared in that window, for new keys),
   counting hours with no usage as 0. The median (not the mean) keeps periodic spikes (batch
   jobs) out of the floor, and keys used in fewer than half of those hours get no floor.
   [REVIEW REQUIRED - K2] Keys younger than ~maturing_after_hours + 3 hours (e.g. a project launched this
   morning) have no matured history yet, so they show only what has been exported. Hours above the floor (spikes) use the observed value once exported.
   A metrics-based near-real-time estimate (planned follow-up) can replace the run-rate floor.
   [REVIEW REQUIRED - K2] A key that stops (or shrinks) within the last maturing_after_hours keeps being
   floored at its run rate until its hours mature: over-estimate for that window.
   [REVIEW REQUIRED - K2] A spike that has not been exported yet is invisible here (under-estimate);
   that needs the metrics-based follow-up.

   Credits:
     Resource CUD (COMMITTED_USAGE_DISCOUNT): commitment-aware. Committed quantity per bucket-hour
       comes from "Commitment v1:" fee SKU usage (carried forward when fee rows have not landed)
       plus cud_commitments_override. coverage = min(1, committed / eligible usage) across all
       projects (billing-account sharing); each eligible row gets -coverage x gross, and the rest is
       uncovered_on_demand_cost (the spend-CUD purchase signal).
     Other credits (SUD, discounts, spend-based CUD, promotions...): gross x factor learned from
       settled hours (project+sku+region, then the key's own not-yet-settled observed credits for
       new keys, then sku, then service).  [REVIEW REQUIRED - K4]
     Observed credits are kept when they are already larger in magnitude than the estimate.

   [REVIEW REQUIRED - K1] settled_after_hours / maturing_after_hours / run_rate_hours come from
   nowcast_config.
   [REVIEW REQUIRED - K3] Custom-machine CUD priority and per-project prioritized attribution (PAC) are not
   modeled; coverage is applied proportionally, matching default billing-account sharing.
   ===================================================================================== */

CREATE OR REPLACE TABLE FUNCTION `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_nowcast_project_sku`(as_of TIMESTAMP)
OPTIONS (description = 'Provisional hourly net cost by project x SKU x region as of as_of')
AS (
  WITH
  cfg AS (
    SELECT * FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_config` WHERE config_id = 'default'
  ),
  src AS (
    SELECT e.*, TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(e.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 AS age_hours
    FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_export_hourly`(as_of, TIMESTAMP_SUB(as_of, INTERVAL 35 DAY)) AS e
  ),

  -- 1. Credit factors (non-resource-CUD credits / gross) learned from settled hours
  settled AS (
    SELECT s.* FROM src AS s CROSS JOIN cfg
    WHERE s.age_hours >= cfg.settled_after_hours
      AND s.usage_hour >= TIMESTAMP_SUB(as_of, INTERVAL cfg.factor_lookback_days DAY)
  ),
  f_key AS (
    SELECT project_id, sku_id, region, SAFE_DIVIDE(SUM(other_credits), SUM(gross_cost)) AS f
    FROM settled GROUP BY 1, 2, 3 HAVING SUM(gross_cost) > 0
  ),
  -- New keys (e.g. a cluster created < settled_after_hours ago) have no settled history: fall back
  -- to the credits already observed on their not-yet-settled exported hours. Free-tier and
  -- negotiated DISCOUNT credits arrive with usage, so this is close; late credits (e.g. SUD) are
  -- under-estimated until the key has settled history.
  f_key_recent AS (
    SELECT s.project_id, s.sku_id, s.region, SAFE_DIVIDE(SUM(s.other_credits), SUM(s.gross_cost)) AS f
    FROM src AS s CROSS JOIN cfg
    WHERE s.age_hours < cfg.settled_after_hours
      AND s.usage_hour >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(as_of, HOUR), INTERVAL 96 HOUR)
    GROUP BY 1, 2, 3 HAVING SUM(s.gross_cost) > 0
  ),
  f_sku AS (
    SELECT sku_id, SAFE_DIVIDE(SUM(other_credits), SUM(gross_cost)) AS f
    FROM settled GROUP BY 1 HAVING SUM(gross_cost) > 0
  ),
  f_svc AS (
    SELECT service, SAFE_DIVIDE(SUM(other_credits), SUM(gross_cost)) AS f
    FROM settled GROUP BY 1 HAVING SUM(gross_cost) > 0
  ),

  -- 2. Nowcast window and run-rate floor for hours that are still arriving
  win AS (
    SELECT * FROM src WHERE usage_hour >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(as_of, HOUR), INTERVAL 96 HOUR)
  ),
  key_rate_raw AS (
    SELECT
      w.billing_account_id, w.project_id, w.service, w.sku_id, w.region, w.consumption_model_id,
      ANY_VALUE(w.sku_description) AS sku_description, ANY_VALUE(w.pricing_unit) AS pricing_unit,
      LOGICAL_OR(w.is_resource_cud_fee) AS is_resource_cud_fee, ANY_VALUE(w.cud_series) AS cud_series,
      ANY_VALUE(w.cud_resource) AS cud_resource, LOGICAL_OR(w.is_cud_eligible_usage) AS is_cud_eligible_usage,
      COUNT(*) AS present_hours,
      MIN(w.usage_hour) AS first_hour,
      ARRAY_AGG(STRUCT(w.gross_cost AS g, w.usage_amount AS u) ORDER BY w.gross_cost) AS vals
    FROM win AS w CROSS JOIN cfg
    WHERE w.age_hours >= cfg.maturing_after_hours
      AND w.age_hours <  cfg.maturing_after_hours + cfg.run_rate_hours
    GROUP BY 1, 2, 3, 4, 5, 6
  ),
  key_rate AS (
    -- Median over eff_hours hours with absent hours counted as 0: the sorted series is
    -- (eff_hours - present_hours) zeros followed by vals, so the median is 0 unless the key
    -- was present in more than half of the hours.
    SELECT k.* EXCEPT (vals, present_hours, first_hour, eff_hours),
      k.vals[SAFE_OFFSET(CAST(CEIL(k.eff_hours / 2) AS INT64) - (k.eff_hours - k.present_hours) - 1)].g AS rate_gross,
      k.vals[SAFE_OFFSET(CAST(CEIL(k.eff_hours / 2) AS INT64) - (k.eff_hours - k.present_hours) - 1)].u AS rate_usage
    FROM (
      -- eff_hours: hours from the key's first appearance in the window to the last matured hour,
      -- so a key that started part-way through the window (new project / cluster) is not diluted
      -- by the hours before it existed
      SELECT r.*,
        TIMESTAMP_DIFF(TIMESTAMP_TRUNC(TIMESTAMP_SUB(as_of, INTERVAL c.maturing_after_hours + 1 HOUR), HOUR),
                       r.first_hour, HOUR) + 1 AS eff_hours
      FROM key_rate_raw AS r CROSS JOIN cfg AS c
    ) AS k
    WHERE k.eff_hours >= 3  -- [REVIEW REQUIRED - K2] keys need >= 3 matured hours of history to get a floor
  ),
  recent_grid AS (
    SELECT k.*, h AS usage_hour
    FROM key_rate AS k
    CROSS JOIN cfg
    CROSS JOIN UNNEST(GENERATE_TIMESTAMP_ARRAY(
        TIMESTAMP_ADD(TIMESTAMP_TRUNC(TIMESTAMP_SUB(as_of, INTERVAL cfg.maturing_after_hours + 1 HOUR), HOUR), INTERVAL 1 HOUR),
        TIMESTAMP_SUB(TIMESTAMP_TRUNC(as_of, HOUR), INTERVAL 1 HOUR),
        INTERVAL 1 HOUR)) AS h
    WHERE k.rate_gross > 0
  ),
  recent_obs AS (
    SELECT w.* FROM win AS w CROSS JOIN cfg WHERE w.age_hours < cfg.maturing_after_hours
  ),
  rows_all AS (
    -- Matured hours: observed gross as-is
    SELECT usage_hour, billing_account_id, project_id, service, sku_id, sku_description, region,
           consumption_model_id, pricing_unit, usage_amount,
           gross_cost AS observed_gross, gross_cost AS est_gross, resource_cud_credits, other_credits,
           is_resource_cud_fee, cud_series, cud_resource, is_cud_eligible_usage, age_hours,
           'EXPORT' AS row_source
    FROM win CROSS JOIN cfg
    WHERE age_hours >= cfg.maturing_after_hours
    UNION ALL
    -- Recent hours: GREATEST(observed, run rate)
    SELECT
      COALESCE(o.usage_hour, g.usage_hour), COALESCE(o.billing_account_id, g.billing_account_id),
      COALESCE(o.project_id, g.project_id), COALESCE(o.service, g.service), COALESCE(o.sku_id, g.sku_id),
      COALESCE(o.sku_description, g.sku_description), COALESCE(o.region, g.region),
      COALESCE(o.consumption_model_id, g.consumption_model_id), COALESCE(o.pricing_unit, g.pricing_unit),
      IF(IFNULL(o.gross_cost, 0) >= IFNULL(g.rate_gross, 0), o.usage_amount, g.rate_usage),
      IFNULL(o.gross_cost, 0),
      GREATEST(IFNULL(o.gross_cost, 0), IFNULL(g.rate_gross, 0)),
      IFNULL(o.resource_cud_credits, 0), IFNULL(o.other_credits, 0),
      COALESCE(o.is_resource_cud_fee, g.is_resource_cud_fee), COALESCE(o.cud_series, g.cud_series),
      COALESCE(o.cud_resource, g.cud_resource), COALESCE(o.is_cud_eligible_usage, g.is_cud_eligible_usage),
      TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(COALESCE(o.usage_hour, g.usage_hour), INTERVAL 1 HOUR), MINUTE) / 60,
      CASE WHEN o.usage_hour IS NULL THEN 'RUN_RATE_FILL'
           WHEN o.gross_cost < IFNULL(g.rate_gross, 0) THEN 'RUN_RATE_FLOOR'
           ELSE 'EXPORT' END
    FROM recent_obs AS o
    FULL OUTER JOIN recent_grid AS g
      ON  g.usage_hour = o.usage_hour AND g.billing_account_id = o.billing_account_id
      AND IFNULL(g.project_id, '') = IFNULL(o.project_id, '') AND g.service = o.service
      AND g.sku_id = o.sku_id AND g.region = o.region AND g.consumption_model_id = o.consumption_model_id
  ),

  -- 3. Resource CUD coverage per commitment bucket-hour (billing-account-wide)
  fee_hourly AS (
    SELECT cud_series, cud_resource, region, usage_hour, SUM(usage_amount) AS qty
    FROM src
    WHERE is_resource_cud_fee AND cud_series IS NOT NULL AND cud_resource IS NOT NULL
      AND usage_hour >= TIMESTAMP_SUB(as_of, INTERVAL 7 DAY)
    GROUP BY 1, 2, 3, 4
  ),
  fee_latest AS (
    SELECT cud_series, cud_resource, region,
           ARRAY_AGG(qty ORDER BY usage_hour DESC LIMIT 1)[OFFSET(0)] AS latest_qty
    FROM fee_hourly GROUP BY 1, 2, 3
  ),
  eligible_hourly AS (
    SELECT usage_hour, cud_series, cud_resource, region, SUM(usage_amount) AS eligible_usage
    FROM rows_all WHERE is_cud_eligible_usage
    GROUP BY 1, 2, 3, 4
  ),
  override_hourly AS (
    SELECT e.usage_hour, e.cud_series, e.cud_resource, e.region, SUM(o.committed_quantity) AS override_qty
    FROM eligible_hourly AS e
    JOIN `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.cud_commitments_override` AS o
      ON  o.cud_series = e.cud_series AND o.cud_resource = e.cud_resource AND o.region = e.region
      AND e.usage_hour >= o.start_time AND e.usage_hour < IFNULL(o.end_time, TIMESTAMP '9999-12-31')
    GROUP BY 1, 2, 3, 4
  ),
  coverage AS (
    SELECT
      e.usage_hour, e.cud_series, e.cud_resource, e.region, e.eligible_usage,
      COALESCE(fh.qty, fl.latest_qty, 0) + IFNULL(oh.override_qty, 0) AS committed_qty
    FROM eligible_hourly AS e
    LEFT JOIN fee_hourly      AS fh USING (usage_hour, cud_series, cud_resource, region)
    LEFT JOIN fee_latest      AS fl USING (cud_series, cud_resource, region)
    LEFT JOIN override_hourly AS oh USING (usage_hour, cud_series, cud_resource, region)
  ),

  -- 4. Per-row estimates
  est AS (
    SELECT
      r.*,
      IF(r.is_cud_eligible_usage, LEAST(1.0, IFNULL(SAFE_DIVIDE(c.committed_qty, c.eligible_usage), 0)), NULL) AS coverage_ratio,
      c.committed_qty,
      COALESCE(fk.f, fr.f, fs.f, fv.f, 0) AS credit_factor,
      CASE WHEN fk.f IS NOT NULL THEN 'project+sku+region' WHEN fr.f IS NOT NULL THEN 'project+sku+region (recent)'
           WHEN fs.f IS NOT NULL THEN 'sku' WHEN fv.f IS NOT NULL THEN 'service' ELSE 'none' END AS factor_level,
      CASE
        WHEN r.age_hours >= cfg.settled_after_hours  THEN 'SETTLED'
        WHEN r.age_hours >= cfg.maturing_after_hours THEN 'MATURING'
        WHEN r.row_source != 'EXPORT'                THEN 'RECENT_FILLED'
        ELSE 'RECENT'
      END AS state
    FROM rows_all AS r
    CROSS JOIN cfg
    LEFT JOIN coverage AS c
      ON  r.is_cud_eligible_usage AND c.usage_hour = r.usage_hour AND c.cud_series = r.cud_series
      AND c.cud_resource = r.cud_resource AND c.region = r.region
    LEFT JOIN f_key AS fk
      ON fk.project_id IS NOT DISTINCT FROM r.project_id AND fk.sku_id = r.sku_id AND fk.region = r.region
    LEFT JOIN f_key_recent AS fr
      ON fr.project_id IS NOT DISTINCT FROM r.project_id AND fr.sku_id = r.sku_id AND fr.region = r.region
    LEFT JOIN f_sku AS fs ON fs.sku_id = r.sku_id
    LEFT JOIN f_svc AS fv ON fv.service = r.service
  ),
  final AS (
    SELECT
      e.*,
      CASE
        WHEN e.state = 'SETTLED' THEN e.resource_cud_credits
        WHEN e.is_cud_eligible_usage THEN LEAST(e.resource_cud_credits, -e.coverage_ratio * e.est_gross)
        ELSE e.resource_cud_credits
      END AS est_resource_cud_credits,
      IF(e.state = 'SETTLED', e.other_credits, LEAST(e.other_credits, e.est_gross * e.credit_factor)) AS est_other_credits
    FROM est AS e
  )
  SELECT
    as_of,
    usage_hour, billing_account_id, project_id, service, sku_id, sku_description, region,
    consumption_model_id, pricing_unit,
    state, row_source, ROUND(age_hours, 2) AS age_hours,
    usage_amount,
    est_gross                                                                AS gross_cost,
    observed_gross,
    resource_cud_credits + other_credits                                     AS observed_credits,
    observed_gross + resource_cud_credits + other_credits                    AS observed_net,
    est_resource_cud_credits,
    est_other_credits,
    est_gross + est_resource_cud_credits + est_other_credits                 AS estimated_net,
    IF(is_cud_eligible_usage,
       IF(state = 'SETTLED', GREATEST(0, est_gross + resource_cud_credits), est_gross * (1 - coverage_ratio)),
       NULL)                                                                 AS uncovered_on_demand_cost,
    is_cud_eligible_usage, is_resource_cud_fee, cud_series, cud_resource,
    coverage_ratio, committed_qty, credit_factor, factor_level,
    CASE
      WHEN state = 'SETTLED' THEN 'HIGH'
      WHEN state IN ('MATURING', 'RECENT') AND factor_level IN ('project+sku+region', 'sku') THEN 'MEDIUM'
      ELSE 'LOW'
    END AS confidence
  FROM final
);
