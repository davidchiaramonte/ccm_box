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
   EXAMPLE: COST NOWCAST - FILE 00 of 07
   Measure billing export latency and settlement (read-only, run first)
   -------------------------------------------------------------------------------------
   Read-only. Measures how quickly usage and credits (CUDs, SUDs, discounts) land in the
   Cloud Billing export, so provisional-cost models can be calibrated with real numbers.
   Run each query (P0-1 ... P0-6) on its own and keep the output.

   [REVIEW REQUIRED - K1] Use the output to set nowcast_config (file 01):
     maturing_after_hours = smallest lag where P0-2 gross_visible >= ~0.97 for ALL SERVICES
     settled_after_hours  = smallest lag where P0-2 net_visible >= ~0.995 for ALL SERVICES and
                            P0-3 shows COMMITTED_USAGE_DISCOUNT credits >= ~0.99 visible
   Re-run file 06 after changing them to confirm accuracy improved.

   Placeholders (find-and-replace):
     {{STANDARD_EXPORT}}   project.dataset.gcp_billing_export_v1_XXXXXX_XXXXXX_XXXXXX
     {{DETAILED_EXPORT}}   project.dataset.gcp_billing_export_resource_v1_XXXXXX_XXXXXX_XXXXXX

   Definitions
     lag_hours   = export_time - usage_end_time, in hours (when a row became visible)
     "final"     = totals for usage hours that ended 7-35 days ago (treated as settled)
     visible @L  = share of the final amount that had been exported within L hours
   ===================================================================================== */

-- P0-1. When does usage first appear? First-arrival lag per usage hour, by service.
SELECT
  service,
  COUNT(*)                                             AS usage_hours,
  ROUND(APPROX_QUANTILES(first_lag_hours, 100)[OFFSET(50)], 1) AS p50_first_arrival_h,
  ROUND(APPROX_QUANTILES(first_lag_hours, 100)[OFFSET(90)], 1) AS p90_first_arrival_h,
  ROUND(APPROX_QUANTILES(first_lag_hours, 100)[OFFSET(99)], 1) AS p99_first_arrival_h
FROM (
  SELECT
    service.description AS service,
    TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour,
    MIN(GREATEST(0, TIMESTAMP_DIFF(export_time, usage_end_time, MINUTE)) / 60) AS first_lag_hours
  FROM `{{STANDARD_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
    AND usage_end_time BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 35 DAY)
                           AND TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
    AND cost != 0
  GROUP BY 1, 2
)
GROUP BY 1
ORDER BY usage_hours DESC;

-- P0-2. Settlement curve: share of final gross cost, credits, and net cost visible after L hours.
--       net_error_if_naive = how wrong "use whatever is visible" would be at that lag.
WITH base AS (
  SELECT
    service.description AS service,
    GREATEST(0, TIMESTAMP_DIFF(export_time, usage_end_time, MINUTE)) / 60 AS lag_hours,
    cost,
    (SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c) AS credits
  FROM `{{STANDARD_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
    AND usage_end_time BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 35 DAY)
                           AND TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
),
scoped AS (
  SELECT 'ALL SERVICES' AS service, lag_hours, cost, credits FROM base
  UNION ALL
  SELECT service, lag_hours, cost, credits FROM base
)
SELECT
  service,
  lag AS lag_hours,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= lag, cost, 0)), SUM(cost)), 4)                   AS gross_visible,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= lag, credits, 0)), SUM(credits)), 4)             AS credits_visible,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= lag, cost + credits, 0)), SUM(cost + credits)), 4) AS net_visible,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= lag, cost + credits, 0)) - SUM(cost + credits),
                    ABS(SUM(cost + credits))), 4)                                         AS net_error_if_naive,
  ROUND(SUM(cost + credits), 2)                                                           AS final_net_cost
FROM scoped
CROSS JOIN UNNEST([0, 1, 2, 3, 4, 6, 8, 12, 18, 24, 36, 48, 72, 96, 120]) AS lag
GROUP BY 1, 2
HAVING SUM(cost) > 0
ORDER BY service = 'ALL SERVICES' DESC, final_net_cost DESC, lag_hours;

-- P0-3. Credit settlement by credit type (CUD, SUD, discounts, promotions, ...).
WITH credit_rows AS (
  SELECT
    c.type AS credit_type,
    GREATEST(0, TIMESTAMP_DIFF(export_time, usage_end_time, MINUTE)) / 60 AS lag_hours,
    c.amount
  FROM `{{STANDARD_EXPORT}}`, UNNEST(credits) AS c
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
    AND usage_end_time BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 35 DAY)
                           AND TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
)
SELECT
  credit_type,
  ROUND(SUM(amount), 2) AS final_amount,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= 6,  amount, 0)), SUM(amount)), 4) AS visible_6h,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= 12, amount, 0)), SUM(amount)), 4) AS visible_12h,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= 24, amount, 0)), SUM(amount)), 4) AS visible_24h,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= 48, amount, 0)), SUM(amount)), 4) AS visible_48h,
  ROUND(SAFE_DIVIDE(SUM(IF(lag_hours <= 72, amount, 0)), SUM(amount)), 4) AS visible_72h,
  ROUND(APPROX_QUANTILES(lag_hours, 100)[OFFSET(50)], 1) AS p50_lag_h,
  ROUND(APPROX_QUANTILES(lag_hours, 100)[OFFSET(90)], 1) AS p90_lag_h
FROM credit_rows
GROUP BY 1
ORDER BY final_amount;

-- P0-4. Top networking SKUs (last 30 days) - answers "which network costs dominate".
SELECT
  service.description AS service,
  sku.description     AS sku,
  sku.id              AS sku_id,
  ROUND(SUM(cost), 2) AS gross_cost_30d,
  ROUND(SUM(cost) + SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c)), 2) AS net_cost_30d,
  ANY_VALUE(usage.pricing_unit) AS pricing_unit
FROM `{{STANDARD_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 33 DAY)
  AND usage_start_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
  AND (service.description = 'Networking'
       OR REGEXP_CONTAINS(LOWER(sku.description), r'egress|ingress|network|data transfer|load balanc|nat|interconnect|vpn|inter-?region|inter-?zone'))
GROUP BY 1, 2, 3
ORDER BY gross_cost_30d DESC
LIMIT 30;

-- P0-5. GKE: cluster mode (Standard vs Autopilot) and namespace label coverage (detailed export).
SELECT
  (SELECT value FROM UNNEST(labels) WHERE key = 'goog-k8s-cluster-name') AS cluster_name,
  service.description AS service,
  CASE
    WHEN REGEXP_CONTAINS(LOWER(sku.description), r'autopilot') THEN 'AUTOPILOT'
    WHEN service.description = 'Compute Engine' THEN 'STANDARD (GCE node SKUs)'
    ELSE 'OTHER'
  END AS billing_mode,
  ROUND(SUM(cost), 2) AS gross_cost_30d,
  ROUND(SAFE_DIVIDE(SUM(IF(EXISTS(SELECT 1 FROM UNNEST(labels) WHERE key = 'k8s-namespace'), cost, 0)), SUM(cost)), 4)
    AS share_with_namespace_label,
  COUNT(DISTINCT (SELECT value FROM UNNEST(labels) WHERE key = 'k8s-namespace')) AS namespaces
FROM `{{DETAILED_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 33 DAY)
  AND usage_start_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
  AND EXISTS(SELECT 1 FROM UNNEST(labels) WHERE key = 'goog-k8s-cluster-name')
GROUP BY 1, 2, 3
ORDER BY gross_cost_30d DESC;

-- P0-6. GKE namespace attribution lag (detailed export): how long until namespace-labeled cost lands.
SELECT
  IF(EXISTS(SELECT 1 FROM UNNEST(labels) WHERE key = 'k8s-namespace'), 'namespace-labeled', 'cluster cost without namespace') AS row_kind,
  ROUND(SUM(cost), 2) AS gross_cost,
  ROUND(APPROX_QUANTILES(GREATEST(0, TIMESTAMP_DIFF(export_time, usage_end_time, MINUTE)) / 60, 100)[OFFSET(50)], 1) AS p50_lag_h,
  ROUND(APPROX_QUANTILES(GREATEST(0, TIMESTAMP_DIFF(export_time, usage_end_time, MINUTE)) / 60, 100)[OFFSET(90)], 1) AS p90_lag_h
FROM `{{DETAILED_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 40 DAY)
  AND usage_end_time BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 35 DAY)
                         AND TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
  AND EXISTS(SELECT 1 FROM UNNEST(labels) WHERE key = 'goog-k8s-cluster-name')
GROUP BY 1;
