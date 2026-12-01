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
   EXAMPLE: COST NOWCAST - FILE 04 of 07
   tvf_nowcast_namespace: provisional net cost per usage hour x GKE cluster x namespace x SKU
   -------------------------------------------------------------------------------------
   Source: the DETAILED (resource-level) export, which carries GKE cost allocation labels
   (goog-k8s-cluster-name, k8s-namespace). Rows for a cluster without a namespace label (cluster
   management fee, node boot disks, licenses, network) are kept as
   'cluster-shared (not namespace-attributed)' so namespace totals still add up to the cluster.

   Gross cost per namespace uses the same run-rate floor as file 03: for hours younger than
   maturing_after_hours, GREATEST(observed gross, median hourly gross of the namespace x SKU over
   the run_rate_hours matured hours before that). Namespace-labeled rows trail the cluster-fee
   rows by ~1-2 hours, which the floor absorbs. Credits are carried over from the project x SKU
   nowcast for the same hour (estimated_net / gross ratio), so resource-CUD coverage and other
   discounts are allocated to namespaces proportionally to their gross cost.

   [REVIEW REQUIRED - K5] Requires the detailed (resource-level) export with GKE cost allocation
   enabled. Covers GKE Standard (Compute Engine node SKUs) and Autopilot (Kubernetes Engine pod
   SKUs) alike - both carry the same labels. Namespace attribution is by resource REQUESTS.
   [REVIEW REQUIRED - K2] Same caveats as file 03: a namespace that scales down is floored at its
   run rate until its hours mature; a namespace spike is invisible until exported.
   ===================================================================================== */

CREATE OR REPLACE TABLE FUNCTION `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_nowcast_namespace`(as_of TIMESTAMP)
OPTIONS (description = 'Provisional hourly net cost by GKE cluster x namespace x SKU as of as_of')
AS (
  WITH
  cfg AS (
    SELECT * FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_config` WHERE config_id = 'default'
  ),
  ns_src AS (
    SELECT
      TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour,
      project.id AS project_id,
      (SELECT value FROM UNNEST(labels) WHERE key = 'goog-k8s-cluster-name') AS cluster_name,
      IFNULL((SELECT value FROM UNNEST(labels) WHERE key = 'k8s-namespace'),
             'cluster-shared (not namespace-attributed)') AS namespace,
      service.description AS service,
      sku.id AS sku_id,
      sku.description AS sku_description,
      COALESCE(NULLIF(location.region, ''), 'global') AS region,
      SUM(usage.amount_in_pricing_units) AS usage_amount,
      SUM(cost) AS gross_cost,
      SUM((SELECT IFNULL(SUM(c.amount), 0) FROM UNNEST(credits) AS c)) AS observed_credits
    FROM `{{DETAILED_EXPORT}}`
    WHERE _PARTITIONTIME >= TIMESTAMP_SUB(as_of, INTERVAL 6 DAY)
      AND export_time <= as_of
      AND usage_start_time >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(as_of, HOUR), INTERVAL 96 HOUR)
      AND usage_start_time < as_of
      AND IFNULL(cost_type, 'regular') != 'tax'
      AND EXISTS (SELECT 1 FROM UNNEST(labels) WHERE key = 'goog-k8s-cluster-name')
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  ),
  src AS (
    SELECT s.*, TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(s.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 AS age_hours
    FROM ns_src AS s
  ),
  -- Run-rate floor: median hourly gross (absent hours = 0) over the matured run-rate window
  key_rate_raw AS (
    SELECT s.project_id, s.cluster_name, s.namespace, s.service, s.sku_id, s.region,
           ANY_VALUE(s.sku_description) AS sku_description,
           COUNT(*) AS present_hours,
           MIN(s.usage_hour) AS first_hour,
           ARRAY_AGG(STRUCT(s.gross_cost AS g, s.usage_amount AS u) ORDER BY s.gross_cost) AS vals
    FROM src AS s CROSS JOIN cfg
    WHERE s.age_hours >= cfg.maturing_after_hours
      AND s.age_hours <  cfg.maturing_after_hours + cfg.run_rate_hours
    GROUP BY 1, 2, 3, 4, 5, 6
  ),
  key_rate AS (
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
    SELECT s.* FROM src AS s CROSS JOIN cfg WHERE s.age_hours < cfg.maturing_after_hours
  ),
  rows_all AS (
    SELECT usage_hour, project_id, cluster_name, namespace, service, sku_id, sku_description, region,
           usage_amount, gross_cost AS observed_gross, gross_cost AS est_gross, observed_credits,
           'EXPORT' AS row_source
    FROM src CROSS JOIN cfg
    WHERE age_hours >= cfg.maturing_after_hours
    UNION ALL
    SELECT
      COALESCE(o.usage_hour, g.usage_hour), COALESCE(o.project_id, g.project_id),
      COALESCE(o.cluster_name, g.cluster_name), COALESCE(o.namespace, g.namespace),
      COALESCE(o.service, g.service), COALESCE(o.sku_id, g.sku_id),
      COALESCE(o.sku_description, g.sku_description), COALESCE(o.region, g.region),
      IF(IFNULL(o.gross_cost, 0) >= IFNULL(g.rate_gross, 0), o.usage_amount, g.rate_usage),
      IFNULL(o.gross_cost, 0),
      GREATEST(IFNULL(o.gross_cost, 0), IFNULL(g.rate_gross, 0)),
      IFNULL(o.observed_credits, 0),
      CASE WHEN o.usage_hour IS NULL THEN 'RUN_RATE_FILL'
           WHEN o.gross_cost < IFNULL(g.rate_gross, 0) THEN 'RUN_RATE_FLOOR'
           ELSE 'EXPORT' END
    FROM recent_obs AS o
    FULL OUTER JOIN recent_grid AS g
      ON  g.usage_hour = o.usage_hour AND IFNULL(g.project_id, '') = IFNULL(o.project_id, '')
      AND g.cluster_name = o.cluster_name AND g.namespace = o.namespace AND g.service = o.service
      AND g.sku_id = o.sku_id AND g.region = o.region
  ),
  -- Net/gross and uncovered/gross ratios from the project x SKU nowcast for the same hour
  pxs AS (
    SELECT * FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_nowcast_project_sku`(as_of)
  ),
  ratios AS (
    SELECT usage_hour, project_id, sku_id, region,
           SAFE_DIVIDE(SUM(estimated_net), SUM(gross_cost))            AS est_net_ratio,
           SAFE_DIVIDE(SUM(uncovered_on_demand_cost), SUM(gross_cost)) AS uncovered_ratio
    FROM pxs
    GROUP BY 1, 2, 3, 4
  ),
  -- Fallback when the detailed export is ahead of the standard export for an hour: the key's
  -- ratio over its non-settled hours
  key_ratios AS (
    SELECT project_id, sku_id, region,
           SAFE_DIVIDE(SUM(estimated_net), SUM(gross_cost))            AS est_net_ratio,
           SAFE_DIVIDE(SUM(uncovered_on_demand_cost), SUM(gross_cost)) AS uncovered_ratio
    FROM pxs WHERE state != 'SETTLED'
    GROUP BY 1, 2, 3
  )
  SELECT
    as_of,
    r.usage_hour, r.project_id, r.cluster_name, r.namespace, r.service, r.sku_id, r.sku_description, r.region,
    CASE
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(r.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 >= cfg.settled_after_hours  THEN 'SETTLED'
      WHEN TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(r.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 >= cfg.maturing_after_hours THEN 'MATURING'
      WHEN r.row_source != 'EXPORT' THEN 'RECENT_FILLED'
      ELSE 'RECENT'
    END AS state,
    r.row_source,
    ROUND(TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(r.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60, 2) AS age_hours,
    r.usage_amount,
    r.est_gross AS gross_cost,
    r.observed_gross,
    r.observed_gross + r.observed_credits AS observed_net,
    IF(TIMESTAMP_DIFF(as_of, TIMESTAMP_ADD(r.usage_hour, INTERVAL 1 HOUR), MINUTE) / 60 >= cfg.settled_after_hours,
       r.observed_gross + r.observed_credits,
       r.est_gross + LEAST(r.observed_credits,
                           r.est_gross * (COALESCE(x.est_net_ratio, kx.est_net_ratio, 1) - 1))) AS estimated_net,
    r.est_gross * COALESCE(x.uncovered_ratio, kx.uncovered_ratio) AS uncovered_on_demand_cost
  FROM rows_all AS r
  CROSS JOIN cfg
  LEFT JOIN ratios AS x
    ON x.usage_hour = r.usage_hour AND x.project_id IS NOT DISTINCT FROM r.project_id
   AND x.sku_id = r.sku_id AND x.region = r.region
  LEFT JOIN key_ratios AS kx
    ON kx.project_id IS NOT DISTINCT FROM r.project_id AND kx.sku_id = r.sku_id AND kx.region = r.region
);
