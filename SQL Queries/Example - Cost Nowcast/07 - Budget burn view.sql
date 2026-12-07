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
   EXAMPLE: COST NOWCAST - FILE 07 of 07
   Budget burn: month-to-date and projected month-end net cost, using the nowcast
   -------------------------------------------------------------------------------------
   Month-to-date = settled history (usage before the 96-hour nowcast window) + nowcast estimates
   for the window. Shown next to the naive "observed so far" number, so the dashboard can show
   how much spend is not yet visible in the export. Projection = MTD + run rate (average of the
   last 72 complete hours of estimated net) x hours left in the month.
   Months follow US/Pacific time, matching Cloud Billing invoice months.
   [REVIEW REQUIRED - K6] Net cost = cost + all credits (tax excluded). This is NOT the CCM toolkit's
   current total_net_cost (only some credit types); align them once one definition is settled.
   [REVIEW REQUIRED - K7] The run rate is a simple 3-day average; swap in a forecast (e.g. forecast_fact from
   the metadata enrichment example) for finance-grade projections.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.vw_budget_burn`
OPTIONS (description = 'Month-to-date and projected month-end net cost (nowcast vs. naive), by project and total')
AS
WITH
nc AS (
  SELECT * FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_hourly_project_sku`
),
bounds AS (
  SELECT
    MAX(as_of) AS as_of,
    MIN(usage_hour) AS window_start,
    TIMESTAMP(DATE_TRUNC(DATE(MAX(as_of), 'America/Los_Angeles'), MONTH), 'America/Los_Angeles') AS month_start,
    TIMESTAMP(DATE_ADD(DATE_TRUNC(DATE(MAX(as_of), 'America/Los_Angeles'), MONTH), INTERVAL 1 MONTH), 'America/Los_Angeles') AS month_end
  FROM nc
),
history AS (
  -- Usage this month before the nowcast window: treated as settled
  SELECT project.id AS project_id,
         SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c)) AS net
  FROM `{{STANDARD_EXPORT}}`, bounds AS b
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
    AND usage_start_time >= b.month_start
    AND usage_start_time <  b.window_start
    AND IFNULL(cost_type, 'regular') != 'tax'
  GROUP BY 1
),
window_mtd AS (
  SELECT project_id,
         SUM(estimated_net) AS est_net,
         SUM(observed_net)  AS naive_net,
         SUM(IF(state != 'SETTLED', estimated_net, 0)) AS not_yet_settled_est
  FROM nc, bounds AS b
  WHERE nc.usage_hour >= b.month_start
  GROUP BY 1
),
run_rate AS (
  SELECT project_id, SUM(estimated_net) / 72 AS est_net_per_hour
  FROM nc, bounds AS b
  WHERE nc.usage_hour >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(b.as_of, HOUR), INTERVAL 73 HOUR)
    AND nc.usage_hour <  TIMESTAMP_SUB(TIMESTAMP_TRUNC(b.as_of, HOUR), INTERVAL 1 HOUR)
  GROUP BY 1
),
per_project AS (
  SELECT
    COALESCE(w.project_id, h.project_id, r.project_id) AS project_id,
    IFNULL(h.net, 0) + IFNULL(w.est_net, 0)   AS mtd_estimated_net,
    IFNULL(h.net, 0) + IFNULL(w.naive_net, 0) AS mtd_observed_net_naive,
    IFNULL(w.not_yet_settled_est, 0)          AS mtd_not_yet_settled_est,
    IFNULL(r.est_net_per_hour, 0) * 24        AS run_rate_per_day
  FROM window_mtd AS w
  FULL OUTER JOIN history AS h USING (project_id)
  FULL OUTER JOIN run_rate AS r USING (project_id)
)
SELECT
  b.as_of,
  DATE(b.month_start, 'America/Los_Angeles') AS invoice_month,
  IFNULL(p.project_id, '(no project)') AS project_id,
  ROUND(p.mtd_estimated_net, 2) AS mtd_estimated_net,
  ROUND(p.mtd_observed_net_naive, 2) AS mtd_observed_net_naive,
  ROUND(p.mtd_estimated_net - p.mtd_observed_net_naive, 2) AS not_yet_visible_in_export,
  ROUND(p.mtd_not_yet_settled_est, 2) AS mtd_provisional_portion,
  ROUND(p.run_rate_per_day, 2) AS run_rate_per_day,
  ROUND(TIMESTAMP_DIFF(b.month_end, b.as_of, MINUTE) / 1440, 2) AS days_remaining,
  ROUND(p.mtd_estimated_net + p.run_rate_per_day * TIMESTAMP_DIFF(b.month_end, b.as_of, MINUTE) / 1440, 2)
    AS projected_month_end_net
FROM per_project AS p CROSS JOIN bounds AS b
UNION ALL
SELECT
  b.as_of, DATE(b.month_start, 'America/Los_Angeles'), 'TOTAL',
  ROUND(SUM(p.mtd_estimated_net), 2), ROUND(SUM(p.mtd_observed_net_naive), 2),
  ROUND(SUM(p.mtd_estimated_net - p.mtd_observed_net_naive), 2), ROUND(SUM(p.mtd_not_yet_settled_est), 2),
  ROUND(SUM(p.run_rate_per_day), 2),
  ROUND(ANY_VALUE(TIMESTAMP_DIFF(b.month_end, b.as_of, MINUTE)) / 1440, 2),
  ROUND(SUM(p.mtd_estimated_net) + SUM(p.run_rate_per_day) * ANY_VALUE(TIMESTAMP_DIFF(b.month_end, b.as_of, MINUTE)) / 1440, 2)
FROM per_project AS p CROSS JOIN bounds AS b
GROUP BY b.as_of, b.month_start;
