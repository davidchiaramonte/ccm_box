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
   EXAMPLE: COST NOWCAST - FILE 06 of 07
   Backtest + accuracy: how close were the estimates to what the hours finally cost?
   -------------------------------------------------------------------------------------
   Part A replays history: for past as_of times it runs the nowcast exactly as it would have run
   then (export_time <= as_of) and stores BACKTEST snapshots. Part B compares every snapshot
   (BACKTEST and LIVE) with the settled cost of the same hours.

   Error metrics by age bucket (hours between the usage hour and the snapshot):
     ACCOUNT_HOUR level: total net per usage hour (dashboard / budget-burn view)
       pct_hours_within_5pct, p50/p90 absolute % error
     PROJECT_SKU level: WAPE = sum |estimate - final| / sum |final|
   Each is reported for the nowcast estimate AND for the naive "observed so far" number.

   [REVIEW REQUIRED - K8] Run this before relying on the nowcast: the method was validated only in
   a test environment with steady spend and no resource CUDs. Watch est_bias and
   est_pct_within_5pct in the 3-6h and 6-12h buckets.
   [REVIEW REQUIRED - K9] Part A replays 29 runs over 7 days; it is the most expensive file here.
   [REVIEW REQUIRED - K6] "Final" = cost + all credits for hours >= 5 days old (tax excluded).
   ===================================================================================== */

-- Part A: backtest. Replays every 6 hours across a past window whose hours have all settled.
BEGIN
  DECLARE v_end   TIMESTAMP DEFAULT TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), HOUR), INTERVAL 7 DAY);
  DECLARE v_start TIMESTAMP DEFAULT TIMESTAMP_SUB(v_end, INTERVAL 7 DAY);
  DECLARE v_as_of TIMESTAMP;

  DELETE FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_snapshots`
  WHERE snapshot_type = 'BACKTEST' AND as_of BETWEEN v_start AND v_end;

  FOR t IN (SELECT a FROM UNNEST(GENERATE_TIMESTAMP_ARRAY(v_start, v_end, INTERVAL 6 HOUR)) AS a) DO
    SET v_as_of = t.a;
    INSERT INTO `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_snapshots`
      (as_of, snapshot_type, usage_hour, billing_account_id, project_id, service, sku_id, region,
       state, row_source, gross_cost, observed_net, estimated_net, uncovered_on_demand_cost)
    SELECT as_of, 'BACKTEST', usage_hour, billing_account_id, project_id, service, sku_id, region,
           state, row_source, gross_cost, observed_net, estimated_net, uncovered_on_demand_cost
    FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_nowcast_project_sku`(v_as_of)
    WHERE usage_hour >= TIMESTAMP_SUB(v_as_of, INTERVAL 72 HOUR);
  END FOR;
END;

-- Part B: accuracy view (hours count once they are >= 5 days old, i.e. settled)
CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.vw_nowcast_accuracy`
OPTIONS (description = 'Nowcast vs. naive (observed-so-far) error by age bucket, against settled cost')
AS
WITH
final AS (
  SELECT usage_hour, billing_account_id, project_id, service, sku_id, region,
         SUM(gross_cost + resource_cud_credits + other_credits) AS final_net
  FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_export_hourly`(CURRENT_TIMESTAMP(), TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 60 DAY))
  WHERE usage_hour < TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 5 DAY)
  GROUP BY 1, 2, 3, 4, 5, 6
),
runs AS (
  SELECT DISTINCT as_of, snapshot_type
  FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_snapshots`
  WHERE as_of < TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 5 DAY)
),
snap AS (
  SELECT as_of, snapshot_type, usage_hour, billing_account_id, project_id, service, sku_id, region,
         SUM(estimated_net) AS est_net, SUM(observed_net) AS naive_net
  FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_snapshots`
  WHERE as_of < TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 5 DAY)
  GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
),
final_in_window AS (
  -- Hours each run should have covered (so keys missing from the snapshot count as 0 estimated)
  SELECT r.as_of, r.snapshot_type, f.*
  FROM runs AS r
  JOIN final AS f
    ON f.usage_hour >= TIMESTAMP_SUB(r.as_of, INTERVAL 72 HOUR)
   AND f.usage_hour <  TIMESTAMP_SUB(TIMESTAMP_TRUNC(r.as_of, HOUR), INTERVAL 1 HOUR)
),
joined AS (
  SELECT
    COALESCE(s.as_of, f.as_of) AS as_of,
    COALESCE(s.snapshot_type, f.snapshot_type) AS snapshot_type,
    COALESCE(s.usage_hour, f.usage_hour) AS usage_hour,
    COALESCE(s.service, f.service) AS service,
    COALESCE(s.project_id, f.project_id) AS project_id,
    COALESCE(s.sku_id, f.sku_id) AS sku_id,
    IFNULL(f.final_net, 0) AS final_net,
    IFNULL(s.est_net, 0)   AS est_net,
    IFNULL(s.naive_net, 0) AS naive_net
  FROM snap AS s
  FULL OUTER JOIN final_in_window AS f
    ON  f.as_of = s.as_of AND f.snapshot_type = s.snapshot_type AND f.usage_hour = s.usage_hour
    AND f.billing_account_id IS NOT DISTINCT FROM s.billing_account_id
    AND f.project_id IS NOT DISTINCT FROM s.project_id
    AND f.service = s.service AND f.sku_id = s.sku_id AND f.region = s.region
  WHERE COALESCE(s.usage_hour, f.usage_hour) < TIMESTAMP_SUB(TIMESTAMP_TRUNC(COALESCE(s.as_of, f.as_of), HOUR), INTERVAL 1 HOUR)
),
bucketed AS (
  SELECT *,
    TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 AS age_hours,
    CASE
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 < 3  THEN '1) 0-3h'
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 < 6  THEN '2) 3-6h'
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 < 12 THEN '3) 6-12h'
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 < 24 THEN '4) 12-24h'
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 < 48 THEN '5) 24-48h'
      ELSE '6) 48-72h'
    END AS age_bucket
  FROM joined
),
account_hour AS (
  SELECT snapshot_type, age_bucket, as_of, usage_hour,
         SUM(final_net) AS final_net, SUM(est_net) AS est_net, SUM(naive_net) AS naive_net
  FROM bucketed AS b GROUP BY 1, 2, 3, 4
  HAVING ABS(SUM(b.final_net)) > 0
)
SELECT
  'ACCOUNT_HOUR' AS level, snapshot_type, age_bucket,
  COUNT(*) AS n,
  ROUND(SUM(final_net), 2) AS final_net, ROUND(SUM(est_net), 2) AS est_net, ROUND(SUM(naive_net), 2) AS naive_net,
  ROUND(SAFE_DIVIDE(SUM(est_net) - SUM(final_net), ABS(SUM(final_net))), 4)   AS est_bias,
  ROUND(SAFE_DIVIDE(SUM(naive_net) - SUM(final_net), ABS(SUM(final_net))), 4) AS naive_bias,
  ROUND(COUNTIF(ABS(SAFE_DIVIDE(est_net - final_net, final_net)) <= 0.05) / COUNT(*), 4)   AS est_pct_within_5pct,
  ROUND(COUNTIF(ABS(SAFE_DIVIDE(naive_net - final_net, final_net)) <= 0.05) / COUNT(*), 4) AS naive_pct_within_5pct,
  ROUND(APPROX_QUANTILES(ABS(SAFE_DIVIDE(est_net - final_net, final_net)), 100)[OFFSET(50)], 4)   AS est_p50_abs_err,
  ROUND(APPROX_QUANTILES(ABS(SAFE_DIVIDE(est_net - final_net, final_net)), 100)[OFFSET(90)], 4)   AS est_p90_abs_err,
  ROUND(APPROX_QUANTILES(ABS(SAFE_DIVIDE(naive_net - final_net, final_net)), 100)[OFFSET(50)], 4) AS naive_p50_abs_err,
  CAST(NULL AS FLOAT64) AS est_wape,
  CAST(NULL AS FLOAT64) AS naive_wape
FROM account_hour
GROUP BY 1, 2, 3
UNION ALL
SELECT
  'PROJECT_SKU' AS level, snapshot_type, age_bucket,
  COUNT(*) AS n,
  ROUND(SUM(final_net), 2), ROUND(SUM(est_net), 2), ROUND(SUM(naive_net), 2),
  ROUND(SAFE_DIVIDE(SUM(est_net) - SUM(final_net), ABS(SUM(final_net))), 4),
  ROUND(SAFE_DIVIDE(SUM(naive_net) - SUM(final_net), ABS(SUM(final_net))), 4),
  NULL, NULL, NULL, NULL, NULL,
  ROUND(SAFE_DIVIDE(SUM(ABS(est_net - final_net)), SUM(ABS(final_net))), 4),
  ROUND(SAFE_DIVIDE(SUM(ABS(naive_net - final_net)), SUM(ABS(final_net))), 4)
FROM bucketed
GROUP BY 1, 2, 3;
