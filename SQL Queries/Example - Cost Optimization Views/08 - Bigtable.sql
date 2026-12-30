/* =====================================================================================
   08 - Bigtable: cluster sizing from a daily Bigtable metrics table, priced from billing
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_bigtable_daily            One row per day x Bigtable cluster, last 35 days: nodes, autoscaling limits, CPU,
                                     hottest-node CPU, storage utilization, the autoscaler's recommended node counts,
                                     and the cluster's net node / storage / backup cost from the detailed export when
                                     it matches (match_status). Billing rows with no metrics row stay as COST_ONLY
                                     rows, so the view's cost adds up to all Bigtable spend.
     vw_co_bigtable_recommendations  Sizing rules over the last 30 days, in the pack's 32-column shape.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}, {{BIGTABLE_METRICS_TABLE}}

   Inputs
     {{BIGTABLE_METRICS_TABLE}}  The organization's daily table of Bigtable metrics (Cloud Monitoring values), one row
                                 per day x cluster: ds, project_id, zone, instance_id, cluster_id, node_count,
                                 min_node_count, max_node_count, cpu_load, cpu_load_hottest_node_high_granularity,
                                 storage_utilization, recommended_node_count_for_cpu, recommended_node_count_for_storage.
                                 Utilization is a fraction (0.25 = 25%). Rows per app profile / method / table repeat
                                 the cluster's values; MAX collapses them to one row per day x cluster.
     co_resource_cost_daily      svc = 'bigtable'. Bigtable bills per instance and zone: resource_global_name =
                                 //bigtable.googleapis.com/projects/<project>/instances/<instance id> and zone = the
                                 cluster's zone (resource_name is the instance's display name; not used). An instance
                                 has at most one cluster per zone, so cost matches on day + project + instance + zone.
                                 SKU classes: node (priced per hour), storage (per GiB-month), backup, other
                                 (replication, Data Boost and the rest) [BT6].

   Rules (vw_co_bigtable_recommendations; thresholds in its settings CTE). The metrics are daily, so "share of days"
   replaces the hourly rules' "share of hours", and sizes come from the highest daily values [BT1]:
     LOWER_MIN_NODES (COST)        Autoscaled; on >= 50% of days the average node count was within half a node of the
                                   minimum, and the minimum is above the autoscaler's highest daily recommendation,
                                   max(for CPU, for storage). Recommended minimum = that recommendation, rounded up.
                                   Savings = the node-hours released on the days at the minimum.
     RAISE_MAX_NODES (PERFORMANCE) Autoscaled; at its maximum (or the autoscaler wanted more) on >= 5% of days, and the
                                   highest daily recommendation is above the maximum. Recommended maximum = that
                                   recommendation, rounded up. Savings are negative (extra node-hours).
     RESIZE_NODES (COST / PERF.)   Manual scaling. Nodes needed = max(1, busiest day's CPU in node-equivalents x
                                   cpu_peak_factor / CPU target, fullest day's storage in node-equivalents / storage
                                   target). COST when fewer than today, PERFORMANCE when more, REVIEW (no savings) when
                                   fewer but HOT_NODE also fires: fix the hotspot before removing nodes.
     HOT_NODE (PERFORMANCE)        Hottest-node CPU at or above its target on >= 2 days, while the busiest day's average
                                   CPU is at most half the CPU target: a row-key hotspot, not a size problem.
   CPU targets follow Google's guidance (https://cloud.google.com/bigtable/docs/performance#cpu-usage): 70% average
   and 90% hottest node, 35% / 45% when the instance has 2+ clusters [BT2]; storage at most 70%.
   est_monthly_savings = node-hours per month x the cluster's net node-hour price (net node cost / node-hours in the
   window), else its region's average, else the account's. A cluster needs >= 7 days of metrics in the window,
   metrics in the last 3 days, Bigtable spend in its project and >= 100 net cost per month.

   CAVEATS
     [BT1] Daily values hide intraday peaks. A day's average CPU or recommended node count is lower than its busiest
           hour, so the rules lean conservative: highest daily values instead of percentiles; manual clusters'
           CPU is multiplied by cpu_peak_factor (1.5, an assumption: [REVIEW REQUIRED - BT1] compare a few clusters
           with hourly Cloud Monitoring data and adjust); a lower minimum only lets the autoscaler scale down, it
           still scales up on demand. LOWER_MIN_NODES savings assume the cluster would sit at the new minimum
           whenever it sat at the old one; intraday peaks above the new minimum make the real saving smaller.
     [BT2] Instances with 2+ clusters are assumed to use multi-cluster routing (35% CPU target). If their app
           profiles use single-cluster routing, set cpu_target_replicated = cpu_target. Routing isn't in the data.
     [BT3] Clusters with no billing rows in this export (another billing account, or created in the last day) are
           priced at their region's or the account's average net node-hour price (price_basis). Rules run only in
           projects with Bigtable spend in the window.
     [BT4] The metrics table's `metric` column isn't used. If the table has several rows per cluster and day that
           differ by `metric` (for example a mean and a max), filter it in the first CTE. The hottest node keeps
           the day's highest row value. [REVIEW REQUIRED - BT4] confirm whether
           cpu_load_hottest_node_high_granularity is a daily mean or a daily max: the 90% target is meant for the
           peak, so a daily mean makes HOT_NODE fire less often. A cluster is autoscaled when min_node_count > 0.
     [BT5] Storage need = storage_utilization x node_count (node-equivalents), so it follows each cluster's own
           per-node storage limit without needing bytes or capacity columns.
     [BT6] SKU classes come from the SKU description and pricing unit. [REVIEW REQUIRED - BT6] run the first
           example query at the end of this file and check that node SKUs show node-hours.
     [BT7] cud_covered = the cluster's node usage received committed use discount credits: savings appear only
           when the commitment is reduced too.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_daily`
OPTIONS (description = 'Bigtable: one row per day x cluster with nodes, CPU, storage, autoscaler recommendations and net cost (cost optimization pack)')
AS
WITH m AS (
  -- One row per day x cluster. Rows per app profile / method / table repeat the cluster's values, so MAX returns
  -- them once; for the hottest node it keeps the day's highest value. [REVIEW REQUIRED - BT4] the `metric` column
  -- isn't used, and the hottest-node column is assumed to be a daily value comparable to a 90% peak target.
  SELECT
    DATE(ds) AS ds,
    project_id,
    zone,
    instance_id,
    cluster_id,
    COUNT(*) AS metric_rows,
    MAX(node_count) AS node_count,
    MAX(min_node_count) AS min_node_count,
    MAX(max_node_count) AS max_node_count,
    MAX(cpu_load) AS cpu_load,
    MAX(cpu_load_hottest_node_high_granularity) AS cpu_load_hottest_node_high_granularity,
    MAX(storage_utilization) AS storage_utilization,
    MAX(recommended_node_count_for_cpu) AS recommended_node_count_for_cpu,
    MAX(recommended_node_count_for_storage) AS recommended_node_count_for_storage
  FROM `{{BIGTABLE_METRICS_TABLE}}`
  WHERE DATE(ds) >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 35 DAY)
    AND cluster_id IS NOT NULL
  GROUP BY 1, 2, 3, 4, 5
),
cost AS (
  -- Net cost per day x project x instance x zone (= one cluster)
  SELECT
    usage_date AS ds,
    project_id,
    zone,
    REGEXP_EXTRACT(resource_global_name, r'/instances/([^/]+)') AS instance_id,
    ANY_VALUE(region) AS region,
    ANY_VALUE(env_label) AS env_label,
    SUM(IF(cost_class = 'node', usage_amount, 0)) AS node_hours,
    SUM(IF(cost_class = 'node', net_cost, 0)) AS node_net_cost,
    SUM(IF(cost_class = 'storage', net_cost, 0)) AS storage_net_cost,
    SUM(IF(cost_class = 'backup', net_cost, 0)) AS backup_net_cost,
    SUM(IF(cost_class = 'other', net_cost, 0)) AS other_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    LOGICAL_OR(cost_class = 'node' AND (cud_credits != 0 OR spend_cud_usage)) AS cud_covered
  FROM (
    SELECT
      usage_date, project_id, zone, region, resource_global_name, env_label, usage_amount, net_cost, gross_cost,
      cud_credits, spend_cud_usage,
      CASE  -- [REVIEW REQUIRED - BT6]
        WHEN REGEXP_CONTAINS(LOWER(sku_description), r'backup') THEN 'backup'
        WHEN REGEXP_CONTAINS(LOWER(pricing_unit), r'month') THEN 'storage'
        WHEN LOWER(pricing_unit) = 'hour' AND NOT REGEXP_CONTAINS(LOWER(sku_description), r'data boost|serverless|commit') THEN 'node'
        ELSE 'other' END AS cost_class
    FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
    WHERE svc = 'bigtable'
  )
  GROUP BY 1, 2, 3, 4
),
env AS (
  SELECT project_id, ANY_VALUE(env_label) AS env_label FROM cost GROUP BY project_id
)
SELECT
  COALESCE(m.ds, c.ds) AS ds,
  COALESCE(m.project_id, c.project_id) AS project_id,
  COALESCE(c.region, REGEXP_EXTRACT(m.zone, r'^(.+)-[a-z]$')) AS region,
  COALESCE(m.zone, c.zone) AS zone,
  COALESCE(m.instance_id, c.instance_id) AS instance_id,
  m.cluster_id,
  CASE WHEN m.cluster_id IS NULL THEN 'COST_ONLY' WHEN c.ds IS NULL THEN 'METRICS_ONLY' ELSE 'MATCHED' END AS match_status,
  IF(m.cluster_id IS NULL, NULL, IFNULL(m.min_node_count, 0) > 0) AS is_autoscaling_enabled,
  m.node_count,
  m.min_node_count,
  m.max_node_count,
  m.cpu_load,
  m.cpu_load_hottest_node_high_granularity,
  m.storage_utilization,
  m.recommended_node_count_for_cpu,
  m.recommended_node_count_for_storage,
  -- The autoscaler's recommendation: the larger of the CPU and storage counts (NULL for manual clusters)
  IF(COALESCE(m.recommended_node_count_for_cpu, m.recommended_node_count_for_storage) IS NULL, NULL,
     GREATEST(IFNULL(m.recommended_node_count_for_cpu, 0), IFNULL(m.recommended_node_count_for_storage, 0))) AS recommended_node_count,
  m.cpu_load * m.node_count AS cpu_node_equivalents,              -- busy nodes' worth of CPU (daily average)
  m.storage_utilization * m.node_count AS storage_node_equivalents,  -- nodes' worth of storage [BT5]
  m.metric_rows,
  c.node_hours,
  c.node_net_cost,
  SAFE_DIVIDE(c.node_net_cost, c.node_hours) AS node_hour_net_price,
  c.storage_net_cost,
  c.backup_net_cost,
  c.other_net_cost,
  c.net_cost,
  c.gross_cost,
  c.cud_covered,
  e.env_label,
  COALESCE(e.env_label, o.service_class) AS environment,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM m
FULL OUTER JOIN cost AS c
  ON c.ds = m.ds AND c.project_id = m.project_id AND c.instance_id = m.instance_id AND c.zone = m.zone
LEFT JOIN env AS e ON e.project_id = COALESCE(m.project_id, c.project_id)
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o ON o.project_id = COALESCE(m.project_id, c.project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_recommendations`
OPTIONS (description = 'Bigtable sizing rules from daily metrics, priced at the net node-hour price; 32-column contract (cost optimization pack)')
AS
WITH settings AS (
  SELECT
    30 AS window_days,              -- days of metrics and billing the rules read
    7 AS min_days_observed,         -- clusters with fewer days of metrics in the window get no recommendation
    3 AS active_within_days,        -- ... nor clusters with no metrics in the last 3 days (deleted or renamed)
    0.70 AS cpu_target,             -- target average CPU, single-cluster routing (Google guidance)
    0.35 AS cpu_target_replicated,  -- target average CPU when the instance has 2+ clusters [BT2]
    1.5 AS cpu_peak_factor,         -- RESIZE_NODES: assumed busiest-hour CPU / daily average CPU [REVIEW REQUIRED - BT1]
    0.90 AS hot_target,             -- HOT_NODE: hottest-node CPU at or above this (single cluster)
    0.45 AS hot_target_replicated,  -- HOT_NODE threshold when the instance has 2+ clusters
    0.50 AS hotspot_avg_ratio,      -- HOT_NODE: the busiest day's average CPU at most this share of the CPU target
    2 AS hot_min_days,              -- HOT_NODE: the hottest node reached its target on at least this many days
    0.70 AS storage_target,         -- keep storage utilization at or below this
    0.50 AS min_binding_share,      -- LOWER_MIN_NODES: share of days at the minimum
    0.05 AS at_max_share,           -- RAISE_MAX_NODES: share of days at the maximum
    100 AS min_monthly_cost,        -- skip clusters costing less than this per month (net)
    50 AS min_monthly_savings       -- hide COST rows saving less than this per month
),
s AS (
  SELECT
    *,
    DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL window_days DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL active_within_days DAY) AS active_since
  FROM settings
),
b AS (
  SELECT b.*
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_daily` AS b
  CROSS JOIN s
  WHERE b.ds >= s.w_start
),
d AS (
  -- Daily metrics per cluster in the window
  SELECT
    project_id, zone, region, instance_id, cluster_id, ds,
    node_count, min_node_count, max_node_count, cpu_load,
    cpu_load_hottest_node_high_granularity AS hot,
    storage_utilization,
    recommended_node_count AS rec,
    cpu_node_equivalents,
    storage_node_equivalents
  FROM b
  WHERE cluster_id IS NOT NULL AND node_count IS NOT NULL
),
clusters_per_instance AS (
  SELECT d.project_id, d.instance_id, COUNT(DISTINCT d.cluster_id) AS clusters
  FROM d
  CROSS JOIN s
  WHERE d.ds >= s.active_since
  GROUP BY d.project_id, d.instance_id
),
agg AS (
  SELECT
    project_id, zone, instance_id, cluster_id,
    ANY_VALUE(region) AS region,
    COUNT(*) AS days,
    MAX(ds) AS last_ds,
    ARRAY_AGG(STRUCT(node_count, min_node_count, max_node_count) ORDER BY ds DESC LIMIT 1)[OFFSET(0)] AS latest,
    AVG(node_count) AS avg_nodes,
    APPROX_QUANTILES(cpu_load, 100)[OFFSET(50)] AS cpu_p50,     -- median day's average CPU (summary only)
    MAX(cpu_load) AS cpu_max,                                  -- busiest day's average CPU
    MAX(hot) AS hot_max,                                       -- highest daily hottest-node CPU
    MAX(storage_utilization) AS storage_max,
    MAX(cpu_node_equivalents) AS cpu_nodes_max,
    MAX(storage_node_equivalents) AS storage_nodes_max,
    MAX(rec) AS rec_max,                                       -- the autoscaler's highest daily recommendation
    COUNTIF(IFNULL(min_node_count, 0) > 0 AND node_count < min_node_count + 0.5) AS days_at_min,
    COUNTIF(IFNULL(max_node_count, 0) > 0 AND (node_count > max_node_count - 0.5 OR rec > max_node_count)) AS days_at_max
  FROM d
  GROUP BY project_id, zone, instance_id, cluster_id
),
sized AS (
  SELECT
    a.* EXCEPT (latest),
    ROUND(a.latest.node_count) AS cur_nodes,
    a.latest.min_node_count AS min_nodes,
    a.latest.max_node_count AS max_nodes,
    IFNULL(a.latest.min_node_count, 0) > 0 AS autoscaled,
    IF(IFNULL(ci.clusters, 1) > 1, s.cpu_target_replicated, s.cpu_target) AS cpu_tgt,
    IF(IFNULL(ci.clusters, 1) > 1, s.hot_target_replicated, s.hot_target) AS hot_tgt,
    GREATEST(1, CAST(CEIL(a.rec_max - 1e-9) AS INT64)) AS rec_nodes,
    CAST(CEIL(a.cpu_nodes_max * s.cpu_peak_factor / IF(IFNULL(ci.clusters, 1) > 1, s.cpu_target_replicated, s.cpu_target) - 1e-9) AS INT64) AS nodes_for_cpu,
    CAST(CEIL(a.storage_nodes_max / s.storage_target - 1e-9) AS INT64) AS nodes_for_storage
  FROM agg AS a
  CROSS JOIN s
  LEFT JOIN clusters_per_instance AS ci ON ci.project_id = a.project_id AND ci.instance_id = a.instance_id
  WHERE a.days >= s.min_days_observed
    AND a.last_ds >= s.active_since
),
daily_effect AS (
  -- Node-hours per window the rules change, day by day
  SELECT
    z.project_id, z.zone, z.instance_id, z.cluster_id,
    -- LOWER_MIN_NODES: hours at the old minimum x nodes released. A day averaging x nodes above the minimum
    -- counts (1 - x) of its 24 hours (the cluster steps by whole nodes).
    SUM(IF(IFNULL(d.min_node_count, 0) > 0 AND d.node_count < d.min_node_count + 0.5,
           GREATEST(0, d.min_node_count - z.rec_nodes) * LEAST(1, GREATEST(0, 1 - (d.node_count - d.min_node_count))) * 24,
           0)) AS lower_min_node_hours,
    -- RAISE_MAX_NODES: extra node-hours on the days the autoscaler wanted more than the maximum
    SUM(IF(IFNULL(d.max_node_count, 0) > 0 AND d.rec > d.max_node_count, (CEIL(d.rec - 1e-9) - d.max_node_count) * 24, 0)) AS raise_max_node_hours,
    COUNTIF(d.hot >= z.hot_tgt) AS days_hot
  FROM d
  JOIN sized AS z
    ON z.project_id = d.project_id AND z.zone = d.zone AND z.instance_id = d.instance_id AND z.cluster_id = d.cluster_id
  GROUP BY z.project_id, z.zone, z.instance_id, z.cluster_id
),
flags AS (
  SELECT
    z.*,
    e.lower_min_node_hours,
    e.raise_max_node_hours,
    e.days_hot,
    GREATEST(1, IFNULL(z.nodes_for_cpu, 0), IFNULL(z.nodes_for_storage, 0)) AS need_nodes,
    IFNULL(z.hot_max >= z.hot_tgt AND e.days_hot >= s.hot_min_days AND IFNULL(z.cpu_max, 0) <= z.cpu_tgt * s.hotspot_avg_ratio, FALSE) AS hot_node
  FROM sized AS z
  JOIN daily_effect AS e
    ON e.project_id = z.project_id AND e.zone = z.zone AND e.instance_id = z.instance_id AND e.cluster_id = z.cluster_id
  CROSS JOIN s
),
recs AS (
  SELECT
    f.project_id, f.zone, f.instance_id, f.cluster_id,
    'LOWER_MIN_NODES' AS rule,
    'COST' AS category,
    f.min_nodes AS current_value,
    CAST(f.rec_nodes AS FLOAT64) AS recommended_value,
    'min nodes' AS unit,
    f.lower_min_node_hours * 30.4 / f.days AS node_hours_per_month,
    FORMAT('Autoscaled cluster sat at its minimum of %d nodes on %d%% of days while the autoscaler recommended at most %.1f nodes (highest daily average). Lowering the minimum to %d lets it scale down; it still scales up when load rises.',
           CAST(f.min_nodes AS INT64), CAST(ROUND(100 * f.days_at_min / f.days) AS INT64), f.rec_max, f.rec_nodes) AS details
  FROM flags AS f
  CROSS JOIN s
  WHERE f.autoscaled AND f.rec_max IS NOT NULL AND f.min_nodes > f.rec_nodes AND f.days_at_min / f.days >= s.min_binding_share
  UNION ALL
  SELECT
    f.project_id, f.zone, f.instance_id, f.cluster_id,
    'RAISE_MAX_NODES',
    'PERFORMANCE',
    f.max_nodes,
    CAST(f.rec_nodes AS FLOAT64),
    'max nodes',
    -f.raise_max_node_hours * 30.4 / f.days,
    FORMAT('Autoscaled cluster at its maximum of %d nodes (or the autoscaler wanted more) on %d%% of days; the autoscaler recommended up to %d nodes (daily average). Raise the maximum or reduce load to avoid CPU or storage pressure; intraday peaks are not visible in daily data.',
           CAST(f.max_nodes AS INT64), CAST(ROUND(100 * f.days_at_max / f.days) AS INT64), f.rec_nodes)
  FROM flags AS f
  CROSS JOIN s
  WHERE f.autoscaled AND f.max_nodes IS NOT NULL AND f.rec_nodes > f.max_nodes AND f.days_at_max / f.days >= s.at_max_share
  UNION ALL
  SELECT
    f.project_id, f.zone, f.instance_id, f.cluster_id,
    'RESIZE_NODES',
    CASE WHEN f.need_nodes > f.cur_nodes THEN 'PERFORMANCE' WHEN f.hot_node THEN 'REVIEW' ELSE 'COST' END,
    f.cur_nodes,
    CAST(f.need_nodes AS FLOAT64),
    'nodes',
    IF(f.need_nodes < f.cur_nodes AND f.hot_node, NULL, (f.cur_nodes - f.need_nodes) * 24 * 30.4),
    FORMAT('Manually scaled cluster with %d nodes needs %d: %d for CPU (busiest day %d%% average CPU x %.1f peak factor, target %d%%) and %d for storage (fullest day %d%%, target %d%%).%s Consider autoscaling.',
           CAST(f.cur_nodes AS INT64), f.need_nodes, f.nodes_for_cpu, CAST(ROUND(100 * f.cpu_max) AS INT64), s.cpu_peak_factor,
           CAST(ROUND(100 * f.cpu_tgt) AS INT64), f.nodes_for_storage, CAST(ROUND(100 * f.storage_max) AS INT64),
           CAST(ROUND(100 * s.storage_target) AS INT64),
           IF(f.need_nodes < f.cur_nodes AND f.hot_node, ' The hottest node is at its target: fix the hotspot before removing nodes.', ''))
  FROM flags AS f
  CROSS JOIN s
  WHERE NOT f.autoscaled AND f.nodes_for_cpu IS NOT NULL AND f.nodes_for_storage IS NOT NULL AND f.need_nodes != f.cur_nodes
  UNION ALL
  SELECT
    f.project_id, f.zone, f.instance_id, f.cluster_id,
    'HOT_NODE',
    'PERFORMANCE',
    f.hot_max,
    f.hot_tgt,
    'hottest-node CPU (highest daily value)',
    CAST(NULL AS FLOAT64),
    FORMAT('Hottest-node CPU reached %d%% (target %d%%) on %d days while the busiest day had %d%% average CPU: load is concentrated on a few nodes (check row-key design and hot tablets); more nodes will not fix it.',
           CAST(ROUND(100 * f.hot_max) AS INT64), CAST(ROUND(100 * f.hot_tgt) AS INT64), f.days_hot, CAST(ROUND(100 * IFNULL(f.cpu_max, 0)) AS INT64))
  FROM flags AS f
  WHERE f.hot_node
),
cluster_cost AS (
  -- The cluster's billing in the window (project + instance + zone)
  SELECT
    project_id, instance_id, zone,
    SAFE_DIVIDE(SUM(node_net_cost), SUM(node_hours)) AS node_price,
    SUM(net_cost) AS net_cost_window,
    COUNT(DISTINCT ds) AS cost_days,
    LOGICAL_OR(IFNULL(cud_covered, FALSE)) AS cud_covered
  FROM b
  WHERE instance_id IS NOT NULL AND net_cost IS NOT NULL
  GROUP BY project_id, instance_id, zone
),
price_region AS (
  SELECT region, SAFE_DIVIDE(SUM(node_net_cost), SUM(node_hours)) AS node_price
  FROM b
  WHERE node_hours > 0
  GROUP BY region
),
price_any AS (
  SELECT SAFE_DIVIDE(SUM(node_net_cost), SUM(node_hours)) AS node_price
  FROM b
  WHERE node_hours > 0
),
projects AS (
  -- Rules run only in projects with Bigtable spend in the window
  SELECT project_id, ANY_VALUE(env_label) AS env_label
  FROM b
  GROUP BY project_id
  HAVING SUM(IFNULL(gross_cost, 0)) > 0
),
priced AS (
  SELECT
    r.*,
    f.region, f.days, f.last_ds, f.avg_nodes, f.cpu_p50, f.cpu_max, f.hot_max, f.storage_max,
    COALESCE(cc.node_price, pr.node_price, pa.node_price) AS node_price,
    CASE WHEN cc.node_price IS NOT NULL THEN 'cluster net node-hour price, last 30 days'
         WHEN pr.node_price IS NOT NULL THEN 'region average net node-hour price, last 30 days'
         WHEN pa.node_price IS NOT NULL THEN 'account average net node-hour price, last 30 days' END AS price_basis,
    -- The cluster's billed net cost per month; without billing rows, average nodes x the node-hour price
    COALESCE(SAFE_DIVIDE(cc.net_cost_window * 30.4, cc.cost_days),
             f.avg_nodes * 24 * 30.4 * COALESCE(cc.node_price, pr.node_price, pa.node_price)) AS current_monthly_cost,
    IFNULL(cc.cud_covered, FALSE) AS cud_covered
  FROM recs AS r
  JOIN flags AS f
    ON f.project_id = r.project_id AND f.zone = r.zone AND f.instance_id = r.instance_id AND f.cluster_id = r.cluster_id
  LEFT JOIN cluster_cost AS cc
    ON cc.project_id = r.project_id AND cc.instance_id = r.instance_id AND cc.zone = r.zone
  LEFT JOIN price_region AS pr ON pr.region = f.region
  CROSS JOIN price_any AS pa
)
SELECT
  TIMESTAMP(DATE_ADD(p.last_ds, INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of,
  'bigtable' AS service,
  'MONITORING' AS source,
  p.project_id,
  COALESCE(pj.env_label, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  p.zone AS location,
  'bigtable_cluster' AS resource_type,
  p.instance_id AS parent_id,
  p.cluster_id AS resource_id,
  CONCAT(p.instance_id, '/', p.cluster_id) AS resource_label,
  p.rule,
  p.category,
  CAST(p.current_value AS FLOAT64) AS current_value,
  CAST(p.recommended_value AS FLOAT64) AS recommended_value,
  p.unit,
  FORMAT('%d days; avg %.1f nodes; daily average CPU median %d%%, max %d%%; hottest node max %d%%; storage max %d%%',
         p.days, p.avg_nodes, CAST(ROUND(100 * IFNULL(p.cpu_p50, 0)) AS INT64), CAST(ROUND(100 * IFNULL(p.cpu_max, 0)) AS INT64),
         CAST(ROUND(100 * IFNULL(p.hot_max, 0)) AS INT64), CAST(ROUND(100 * IFNULL(p.storage_max, 0)) AS INT64)) AS utilization_summary,
  ROUND(p.node_hours_per_month * p.node_price, 2) AS est_monthly_savings,
  ROUND(p.current_monthly_cost, 2) AS current_monthly_cost,
  ROUND(p.node_price, 4) AS unit_price,
  p.price_basis,
  p.cud_covered,
  s.window_days,
  p.days * 24 AS hours_observed,
  p.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM priced AS p
JOIN projects AS pj USING (project_id)
CROSS JOIN s
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE IFNULL(p.current_monthly_cost, 0) >= s.min_monthly_cost
  AND (p.category != 'COST' OR p.node_hours_per_month * p.node_price >= s.min_monthly_savings);

-- ---------------------------------------------------------------------------------------
-- Example queries (read-only)
-- ---------------------------------------------------------------------------------------

-- 8a. [BT6] Bigtable SKUs in the last 30 days and the class each gets: node SKUs should show node-hours.
SELECT
  sku_description,
  pricing_unit,
  CASE
    WHEN REGEXP_CONTAINS(LOWER(sku_description), r'backup') THEN 'backup'
    WHEN REGEXP_CONTAINS(LOWER(pricing_unit), r'month') THEN 'storage'
    WHEN LOWER(pricing_unit) = 'hour' AND NOT REGEXP_CONTAINS(LOWER(sku_description), r'data boost|serverless|commit') THEN 'node'
    ELSE 'other' END AS cost_class,
  ROUND(SUM(usage_amount), 1) AS usage_amount,
  ROUND(SUM(net_cost), 2) AS net_cost_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
WHERE svc = 'bigtable'
  AND usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY sku_description, pricing_unit
ORDER BY net_cost_30d DESC;

-- 8b. How much Bigtable spend the metrics table covers: MATCHED = cost and metrics, COST_ONLY = spend with no
--     metrics row (instance-zone not in the table), METRICS_ONLY = metrics with no billing that day.
SELECT
  match_status,
  COUNT(DISTINCT CONCAT(project_id, '/', IFNULL(instance_id, '?'), '/', IFNULL(zone, '?'))) AS instance_zones,
  COUNT(*) AS cluster_days,
  ROUND(SUM(net_cost), 2) AS net_cost_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_daily`
WHERE ds >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY match_status
ORDER BY net_cost_30d DESC;

-- 8c. Clusters by net cost in the last 30 days, with average nodes, CPU and storage.
SELECT
  project_id,
  instance_id,
  cluster_id,
  zone,
  LOGICAL_OR(is_autoscaling_enabled) AS autoscaled,
  ROUND(AVG(node_count), 1) AS avg_nodes,
  ROUND(100 * AVG(cpu_load), 1) AS avg_cpu_pct,
  ROUND(100 * MAX(cpu_load_hottest_node_high_granularity), 1) AS max_hottest_node_pct,
  ROUND(100 * MAX(storage_utilization), 1) AS max_storage_pct,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SAFE_DIVIDE(SUM(node_net_cost), SUM(node_hours)), 4) AS net_price_per_node_hour
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_daily`
WHERE ds >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  AND cluster_id IS NOT NULL
GROUP BY project_id, instance_id, cluster_id, zone
ORDER BY net_cost_30d DESC
LIMIT 50;

-- 8d. Recommendations, largest savings first.
SELECT rule, category, project_id, resource_label, current_value, recommended_value, unit, est_monthly_savings,
       current_monthly_cost, price_basis, utilization_summary, details
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_bigtable_recommendations`
ORDER BY est_monthly_savings DESC NULLS LAST;
