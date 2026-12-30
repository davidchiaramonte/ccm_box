/* =====================================================================================
   09 - GKE: node pool idle capacity, system overhead and workload requests, from GKE cost allocation
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_gke_daily            Net cost per day x project x cluster x node pool x namespace x workload, last 35 days,
                                split into vCPU, memory, GPU and other SKUs, with vCPU-hours and GiB-hours.
                                allocation says what a row is:
                                  NAMESPACE        requested by the Pods of a namespace (workload = their controller)
                                  UNALLOCATED      kube:unallocated, node capacity no Pod requested (idle)
                                  SYSTEM_OVERHEAD  kube:system-overhead, capacity GKE reserves on each node
                                  UNKNOWN          goog-k8s-unknown, nodes starting or stopping
                                  CLUSTER_FEE      the cluster management fee
                                  NOT_ALLOCATED    not split by cost allocation: disks, licences, clusters without it
     vw_co_gke_workloads        One row per cluster x namespace x controller x container: the autoscaler's recommended
                                request per replica over the last 30 days, next to the workload's requested cost.
                                Workloads with cost but no recommendation are kept (match_status = COST_ONLY).
     vw_co_gke_recommendations  Rules over the last 30 days, in the pack's 32-column shape.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}, {{GKE_RECO_DAILY_TABLE}}
   (An hourly autoscaler table isn't needed: the daily table's percentiles are enough.)

   Inputs
     co_resource_cost_daily   svc = 'gke': Kubernetes Engine fees plus the Compute Engine VMs and disks of GKE nodes,
                              with the cost allocation labels k8s-namespace, k8s-workload-name and k8s-workload-type
                              (for example apps/v1-Deployment) [G1] [G2].
     {{GKE_RECO_DAILY_TABLE}} The autoscaler's recommended request per replica for each container, as daily statistics
                              (metric_avg, p50 ... p99) per metric: CPU (cores) and memory (bytes) [G5].

   Rules (vw_co_gke_recommendations; thresholds in its settings CTE). Each needs cost in the last 3 days, so
   deleted node pools and workloads are skipped:
     NODE_POOL_IDLE_CAPACITY (COST)  kube:unallocated is >= 20% of the pool's split cost (the vCPU / memory / GPU cost
                                     cost allocation divides) and >= 100 net per month. Savings = 50% of the idle cost
                                     per month [G4]: better bin-packing, a lower autoscaler minimum or smaller machine
                                     types rarely remove all of it.
     SYSTEM_OVERHEAD (REVIEW)        kube:system-overhead is >= 15% of the pool's split cost and >= 50 net per month:
                                     the machine type is small (or shared-core) for what it runs; larger nodes keep a
                                     smaller share for the system. No savings estimate.
     WORKLOAD_RIGHTSIZING (REVIEW)   The 10 workloads per cluster with the most requested cost (>= 50 net per month)
                                     that have autoscaler recommendations. The recommended request per replica of each
                                     container is in details (source MONITORING). No savings until current requests
                                     per replica are available [G7]; see the commented section after
                                     vw_co_gke_workloads.
   Idle clusters come from Recommender in file 13, not from here.

   CAVEATS
     [G1] Needs GKE cost allocation on each cluster (file 01, check 6). Clusters without it have only NOT_ALLOCATED
          and CLUSTER_FEE rows and get no rule here.
     [G2] Cost allocation splits node vCPU and memory cost by Pod requests, not usage. Pods that use more or less than
          they request don't change the split; idle capacity shows up as kube:unallocated. Disks, licences and fees
          aren't split. Autopilot clusters bill Pod requests directly, so they have no kube:unallocated or
          kube:system-overhead rows and only WORKLOAD_RIGHTSIZING applies (where it saves directly).
     [G3] Usage class from the SKU description: CPU (core, vCPU, mCPU), RAM (ram, memory), GPU (GPU, TPU), OTHER
          (licences, disks, fees). [REVIEW REQUIRED - G3] check custom or new SKUs with example query 9a.
     [G4] NODE_POOL_IDLE_CAPACITY savings are an assumption (idle_recoverable_share = 50%). Real savings depend on Pod
          sizes, node sizes, surge headroom and the autoscaler profile.
     [G5] [REVIEW REQUIRED - G5] The autoscaler table's metric names are matched with a case-insensitive regex:
          'cpu' -> CPU, 'mem' -> memory. CPU is read as cores (millicores when the unit says so) and memory as bytes
          (MiB or GiB when the unit says so). Confirm the names, units and values with example query 9c. The
          recommended request per replica = the highest daily p95 in the window; p99 and the average are shown too.
     [G6] Workloads match on project + cluster + namespace + controller name + kind (k8s-workload-type
          'apps/v1-Deployment' -> 'Deployment'). Location isn't compared: cluster names are assumed unique per project.
          Cost allocation reports one cost per workload (all containers and replicas), so vw_co_gke_workloads repeats
          it on every container row; sum cost columns only where is_workload_cost_row.
     [G7] Current requests per replica and replica counts aren't in billing. Once a table with them exists (Cloud
          Monitoring kubernetes.io/container/cpu/request_cores and memory/request_bytes per Pod), the commented
          section after vw_co_gke_workloads turns WORKLOAD_RIGHTSIZING into a COST rule. Lower requests save money
          only when the cluster autoscaler then removes nodes; until it does, the freed capacity becomes
          kube:unallocated.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_daily`
OPTIONS (description = 'GKE: net cost per day x cluster x node pool x namespace x workload, by vCPU / memory / GPU / other (cost optimization pack)')
AS
WITH g AS (
  SELECT
    usage_date,
    project_id,
    env_label,
    region,
    k8s_cluster,
    k8s_node_pool,
    NULLIF(k8s_namespace, '') AS k8s_namespace,
    NULLIF(k8s_workload, '') AS k8s_workload,
    NULLIF(k8s_workload_type, '') AS k8s_workload_type,
    CASE
      WHEN k8s_namespace = 'kube:unallocated' THEN 'UNALLOCATED'
      WHEN k8s_namespace = 'kube:system-overhead' THEN 'SYSTEM_OVERHEAD'
      WHEN k8s_namespace = 'goog-k8s-unknown' THEN 'UNKNOWN'
      WHEN IFNULL(k8s_namespace, '') != '' THEN 'NAMESPACE'
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'kubernetes clusters?\b|cluster management') THEN 'CLUSTER_FEE'
      ELSE 'NOT_ALLOCATED' END AS allocation,
    CASE  -- [REVIEW REQUIRED - G3]
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'licens') THEN 'OTHER'
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'\bgpu\b|nvidia|\btpu') THEN 'GPU'
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'\bcores?\b|vcpu|\bm?cpu\b') THEN 'CPU'
      WHEN REGEXP_CONTAINS(LOWER(sku_description), r'\bram\b|memory') THEN 'RAM'
      ELSE 'OTHER' END AS usage_class,
    usage_amount,
    net_cost,
    gross_cost,
    cud_credits,
    sud_credits,
    spend_cud_usage
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'gke'
),
agg AS (
  SELECT
    usage_date,
    project_id,
    region,
    k8s_cluster AS cluster_name,
    k8s_node_pool AS node_pool,
    k8s_namespace AS namespace,
    k8s_workload AS workload_name,
    k8s_workload_type AS workload_type,
    REGEXP_EXTRACT(k8s_workload_type, r'([^-/]+)$') AS workload_kind,
    allocation,
    ANY_VALUE(env_label) AS env_label,
    -- On split rows (NAMESPACE, UNALLOCATED, ...) these are requested (or idle) hours, not usage [G2]
    SUM(IF(usage_class = 'CPU', usage_amount, 0)) AS cpu_core_hours,
    SUM(IF(usage_class = 'RAM', usage_amount, 0)) AS ram_gib_hours,
    SUM(IF(usage_class = 'CPU', net_cost, 0)) AS cpu_net_cost,
    SUM(IF(usage_class = 'RAM', net_cost, 0)) AS ram_net_cost,
    SUM(IF(usage_class = 'GPU', net_cost, 0)) AS gpu_net_cost,
    SUM(IF(usage_class = 'OTHER', net_cost, 0)) AS other_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    SUM(cud_credits) AS cud_credits,
    SUM(sud_credits) AS sud_credits,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud_covered
  FROM g
  GROUP BY usage_date, project_id, region, cluster_name, node_pool, namespace, workload_name, workload_type, workload_kind, allocation
)
SELECT
  a.*,
  COALESCE(a.env_label, o.service_class) AS environment,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM agg AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_workloads`
OPTIONS (description = 'GKE: autoscaler recommended request per replica per container, next to the workload requested cost, last 30 days (cost optimization pack)')
AS
WITH s AS (
  SELECT DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY) AS w_start
),
reco_rows AS (
  SELECT
    r.usage_date,
    r.project_id,
    r.location,
    r.cluster_name,
    r.namespace,
    r.controller_api_group_name,
    r.controller_kind,
    r.controller_name,
    r.container_name,
    -- [REVIEW REQUIRED - G5] CPU or memory from the metric name; CPU in cores, memory in GiB
    CASE WHEN REGEXP_CONTAINS(LOWER(r.metric), r'cpu') THEN 'CPU'
         WHEN REGEXP_CONTAINS(LOWER(r.metric), r'mem') THEN 'MEMORY' END AS resource,
    CASE
      WHEN REGEXP_CONTAINS(LOWER(r.metric), r'cpu') THEN IF(LOWER(IFNULL(r.unit, '')) IN ('m', 'mcpu', 'millicore', 'millicores'), 0.001, 1)
      WHEN LOWER(IFNULL(r.unit, '')) IN ('gib', 'gi') THEN 1
      WHEN LOWER(IFNULL(r.unit, '')) IN ('mib', 'mi') THEN 1 / 1024
      ELSE 1 / POW(1024, 3) END AS to_unit,
    r.metric_avg,
    r.p95,
    r.p99
  FROM `{{GKE_RECO_DAILY_TABLE}}` AS r
  CROSS JOIN s
  WHERE r.usage_date >= s.w_start
),
reco AS (
  SELECT
    project_id, location, cluster_name, namespace, controller_api_group_name, controller_kind, controller_name, container_name,
    COUNT(DISTINCT usage_date) AS reco_days,
    MIN(usage_date) AS first_reco_date,
    MAX(usage_date) AS last_reco_date,
    MAX(IF(resource = 'CPU', p95 * to_unit, NULL)) AS rec_cpu_cores,          -- highest daily p95
    MAX(IF(resource = 'CPU', p99 * to_unit, NULL)) AS rec_cpu_cores_p99,      -- highest daily p99
    AVG(IF(resource = 'CPU', metric_avg * to_unit, NULL)) AS rec_cpu_cores_avg,
    MAX(IF(resource = 'MEMORY', p95 * to_unit, NULL)) AS rec_memory_gib,
    MAX(IF(resource = 'MEMORY', p99 * to_unit, NULL)) AS rec_memory_gib_p99,
    AVG(IF(resource = 'MEMORY', metric_avg * to_unit, NULL)) AS rec_memory_gib_avg
  FROM reco_rows
  WHERE resource IS NOT NULL
  GROUP BY project_id, location, cluster_name, namespace, controller_api_group_name, controller_kind, controller_name, container_name
),
cost AS (
  -- The workload's requested cost in the window (all containers and replicas) [G6]
  SELECT
    d.project_id,
    d.cluster_name,
    d.namespace,
    d.workload_name,
    d.workload_kind,
    LOWER(IFNULL(d.workload_kind, '')) AS kind_key,
    ANY_VALUE(d.workload_type) AS workload_type,
    ANY_VALUE(d.region) AS region,
    STRING_AGG(DISTINCT d.node_pool, ', ' ORDER BY d.node_pool) AS node_pools,
    COUNT(DISTINCT d.usage_date) AS cost_days,
    MAX(d.usage_date) AS last_cost_date,
    SUM(d.cpu_core_hours) AS cpu_request_core_hours,
    SUM(d.ram_gib_hours) AS ram_request_gib_hours,
    SUM(d.cpu_net_cost) AS cpu_net_cost,
    SUM(d.ram_net_cost) AS ram_net_cost,
    SUM(d.net_cost) AS net_cost,
    LOGICAL_OR(d.cud_covered) AS cud_covered
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_daily` AS d
  CROSS JOIN s
  WHERE d.usage_date >= s.w_start
    AND d.allocation = 'NAMESPACE'
    AND d.workload_name IS NOT NULL
  GROUP BY d.project_id, d.cluster_name, d.namespace, d.workload_name, d.workload_kind
),
j AS (
  SELECT
    COALESCE(r.project_id, c.project_id) AS project_id,
    COALESCE(r.location, c.region) AS location,
    COALESCE(r.cluster_name, c.cluster_name) AS cluster_name,
    COALESCE(r.namespace, c.namespace) AS namespace,
    r.controller_api_group_name,
    COALESCE(r.controller_kind, c.workload_kind) AS controller_kind,
    COALESCE(r.controller_name, c.workload_name) AS controller_name,
    r.container_name,
    CASE WHEN r.controller_name IS NULL THEN 'COST_ONLY'
         WHEN c.workload_name IS NULL THEN 'RECOMMENDATION_ONLY'
         ELSE 'MATCHED' END AS match_status,
    r.reco_days, r.first_reco_date, r.last_reco_date,
    r.rec_cpu_cores, r.rec_cpu_cores_p99, r.rec_cpu_cores_avg,
    r.rec_memory_gib, r.rec_memory_gib_p99, r.rec_memory_gib_avg,
    c.workload_type, c.node_pools, c.cost_days, c.last_cost_date,
    c.cpu_request_core_hours, c.ram_request_gib_hours, c.cpu_net_cost, c.ram_net_cost, c.net_cost, c.cud_covered
  FROM reco AS r
  FULL OUTER JOIN cost AS c
    ON c.project_id = r.project_id
   AND c.cluster_name = r.cluster_name
   AND c.namespace = r.namespace
   AND c.workload_name = r.controller_name
   AND c.kind_key = LOWER(r.controller_kind)
)
SELECT
  project_id,
  location,
  cluster_name,
  namespace,
  controller_api_group_name,
  controller_kind,
  controller_name,
  container_name,
  match_status,
  ROW_NUMBER() OVER (PARTITION BY project_id, cluster_name, namespace, controller_kind, controller_name ORDER BY container_name) = 1 AS is_workload_cost_row,
  COUNT(container_name) OVER wl AS workload_containers,
  reco_days,
  first_reco_date,
  last_reco_date,
  -- The autoscaler's recommended request per replica for this container (cores, GiB)
  rec_cpu_cores,
  rec_cpu_cores_p99,
  rec_cpu_cores_avg,
  rec_memory_gib,
  rec_memory_gib_p99,
  rec_memory_gib_avg,
  -- ... and for the whole Pod (all its containers)
  SUM(rec_cpu_cores) OVER wl AS workload_rec_cpu_cores,
  SUM(rec_memory_gib) OVER wl AS workload_rec_memory_gib,
  -- The workload's requested cost (cost allocation), repeated on each container row [G6]
  workload_type,
  node_pools,
  cost_days,
  last_cost_date,
  cpu_request_core_hours,
  ram_request_gib_hours,
  SAFE_DIVIDE(cpu_request_core_hours, cost_days * 24) AS avg_requested_cores,   -- all replicas and containers
  SAFE_DIVIDE(ram_request_gib_hours, cost_days * 24) AS avg_requested_gib,
  SAFE_DIVIDE(cpu_net_cost, cpu_request_core_hours) AS cpu_net_price_per_core_hour,
  SAFE_DIVIDE(ram_net_cost, ram_request_gib_hours) AS ram_net_price_per_gib_hour,
  cpu_net_cost,
  ram_net_cost,
  net_cost AS workload_net_cost_30d,
  SAFE_DIVIDE(net_cost * 30.4, cost_days) AS workload_monthly_net_cost,
  cud_covered
FROM j
WINDOW wl AS (PARTITION BY project_id, cluster_name, namespace, controller_kind, controller_name);

/* ---------------------------------------------------------------------------------------
   WHEN A REQUESTS TABLE EXISTS [G7]: how vw_co_gke_workloads changes (not active; edit and run when ready)
   ---------------------------------------------------------------------------------------
   Assumed table: the Cloud Monitoring metrics kubernetes.io/container/cpu/request_cores and
   kubernetes.io/container/memory/request_bytes, exported like the autoscaler table: one row per day x container x
   metric with usage_date, project_id, cluster_name, namespace, controller_kind, controller_name, container_name,
   metric, metric_avg (the request of one Pod = one replica) and pod_count (average Pods that day = replicas).
   If it has one row per Pod instead, use AVG(request) per container and COUNT(DISTINCT pod_name) per day.

   1. Add this CTE after `reco` (replace <requests table> with the table's full name):

   requests AS (
     SELECT
       project_id, cluster_name, namespace, LOWER(controller_kind) AS kind_key, controller_name, container_name,
       -- the latest request per replica in the window
       ARRAY_AGG(IF(REGEXP_CONTAINS(LOWER(metric), r'cpu'), metric_avg, NULL) IGNORE NULLS ORDER BY usage_date DESC LIMIT 1)[SAFE_OFFSET(0)] AS cur_cpu_cores,
       ARRAY_AGG(IF(REGEXP_CONTAINS(LOWER(metric), r'mem'), metric_avg / POW(1024, 3), NULL) IGNORE NULLS ORDER BY usage_date DESC LIMIT 1)[SAFE_OFFSET(0)] AS cur_memory_gib,
       AVG(pod_count) AS avg_replicas
     FROM `<requests table>`
     CROSS JOIN s
     WHERE usage_date >= s.w_start
     GROUP BY 1, 2, 3, 4, 5, 6
   ),

   2. In `j`, join it on the container and carry its columns:
        LEFT JOIN requests AS q
          ON q.project_id = r.project_id AND q.cluster_name = r.cluster_name AND q.namespace = r.namespace
         AND q.kind_key = LOWER(r.controller_kind) AND q.controller_name = r.controller_name
         AND q.container_name = r.container_name
      and add to its SELECT:  q.cur_cpu_cores, q.cur_memory_gib, q.avg_replicas,

   3. Add to the final SELECT (over-request per replica x replicas x the workload's net price per requested hour):
        cur_cpu_cores,
        cur_memory_gib,
        avg_replicas,
        GREATEST(0, cur_cpu_cores - rec_cpu_cores) AS over_request_cores,     -- per replica
        GREATEST(0, cur_memory_gib - rec_memory_gib) AS over_request_gib,
        ROUND((GREATEST(0, cur_cpu_cores - rec_cpu_cores) * SAFE_DIVIDE(cpu_net_cost, cpu_request_core_hours)
             + GREATEST(0, cur_memory_gib - rec_memory_gib) * SAFE_DIVIDE(ram_net_cost, ram_request_gib_hours))
             * avg_replicas * 24 * 30.4, 2) AS est_monthly_savings,

   4. In vw_co_gke_recommendations, WORKLOAD_RIGHTSIZING then becomes a COST rule: in `wl` add
        SUM(cur_cpu_cores) AS cur_cpu_cores, SUM(est_monthly_savings) AS est_monthly_savings;
      in its SELECT use 'COST' AS category, cur_cpu_cores AS current_value, est_monthly_savings, and
      'workload net price per requested vCPU-hour and GiB-hour (cost allocation)' AS price_basis; and keep only
      workloads with est_monthly_savings >= rightsizing_min_monthly_cost.
   --------------------------------------------------------------------------------------- */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_recommendations`
OPTIONS (description = 'GKE rules: node pool idle capacity, system overhead, workload rightsizing review; 32-column contract (cost optimization pack)')
AS
WITH settings AS (
  SELECT
    30 AS window_days,                  -- days of billing the rules read
    3 AS active_within_days,            -- the pool or workload must have cost in the last 3 days (skip deleted ones)
    0.20 AS idle_min_share,             -- NODE_POOL_IDLE_CAPACITY: kube:unallocated at least this share of the pool's split cost
    100 AS idle_min_monthly_cost,       -- ... and at least this much net per month
    0.50 AS idle_recoverable_share,     -- ... savings = this share of the idle cost [G4]
    0.15 AS overhead_min_share,         -- SYSTEM_OVERHEAD: kube:system-overhead at least this share of the pool's split cost
    50 AS overhead_min_monthly_cost,    -- ... and at least this much net per month
    10 AS rightsizing_top_n,            -- WORKLOAD_RIGHTSIZING: the most expensive workloads per cluster
    50 AS rightsizing_min_monthly_cost  -- ... requesting at least this much net per month
),
s AS (
  SELECT
    *,
    DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL window_days DAY) AS w_start,
    DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL active_within_days DAY) AS active_since
  FROM settings
),
pool AS (
  -- Node pools in the window. Split cost = the vCPU / memory / GPU cost cost allocation divides between namespaces,
  -- kube:unallocated, kube:system-overhead and goog-k8s-unknown.
  SELECT
    d.project_id,
    d.cluster_name,
    d.node_pool,
    ANY_VALUE(d.region) AS region,
    ANY_VALUE(d.env_label) AS env_label,
    COUNT(DISTINCT d.usage_date) AS cost_days,
    MAX(d.usage_date) AS last_date,
    SUM(d.net_cost) AS net_cost,
    SUM(IF(d.allocation IN ('NAMESPACE', 'UNALLOCATED', 'SYSTEM_OVERHEAD', 'UNKNOWN'), d.net_cost, 0)) AS split_net_cost,
    SUM(IF(d.allocation = 'UNALLOCATED', d.net_cost, 0)) AS unallocated_net_cost,
    SUM(IF(d.allocation = 'SYSTEM_OVERHEAD', d.net_cost, 0)) AS overhead_net_cost,
    SUM(IF(d.allocation = 'UNALLOCATED', d.cpu_core_hours, 0)) AS unallocated_core_hours,
    SUM(IF(d.allocation = 'UNALLOCATED', d.ram_gib_hours, 0)) AS unallocated_gib_hours,
    SUM(IF(d.allocation = 'SYSTEM_OVERHEAD', d.cpu_core_hours, 0)) AS overhead_core_hours,
    SUM(IF(d.allocation = 'SYSTEM_OVERHEAD', d.ram_gib_hours, 0)) AS overhead_gib_hours,
    SUM(IF(d.allocation IN ('NAMESPACE', 'UNALLOCATED', 'SYSTEM_OVERHEAD', 'UNKNOWN'), d.cpu_core_hours, 0)) AS split_core_hours,
    SUM(IF(d.allocation IN ('NAMESPACE', 'UNALLOCATED', 'SYSTEM_OVERHEAD', 'UNKNOWN'), d.ram_gib_hours, 0)) AS split_gib_hours,
    LOGICAL_OR(d.allocation != 'NOT_ALLOCATED' AND d.cud_covered) AS cud_covered
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_daily` AS d
  CROSS JOIN s
  WHERE d.usage_date >= s.w_start
    AND d.cluster_name IS NOT NULL
    AND d.node_pool IS NOT NULL
  GROUP BY d.project_id, d.cluster_name, d.node_pool
),
pool_rules AS (
  SELECT
    p.*,
    'NODE_POOL_IDLE_CAPACITY' AS rule,
    'COST' AS category,
    SAFE_DIVIDE(p.unallocated_net_cost, p.split_net_cost) AS current_value,
    SAFE_DIVIDE(p.unallocated_net_cost, p.split_net_cost) * (1 - s.idle_recoverable_share) AS recommended_value,
    'kube:unallocated share of vCPU / memory cost' AS unit,
    s.idle_recoverable_share * p.unallocated_net_cost * 30.4 / p.cost_days AS est_monthly_savings,
    FORMAT('%d%% of the vCPU / memory cost of this node pool (%.0f net per month) is node capacity no Pod requested (kube:unallocated): %.1f vCPUs and %.1f GiB idle on average. Pack Pods better (cluster autoscaler optimize-utilization profile, requests that fit the node shape), lower the minimum node count of the pool, or use smaller or custom machine types (or node auto-provisioning). Savings assume %d%% of the idle cost can be removed.',
           CAST(ROUND(100 * SAFE_DIVIDE(p.unallocated_net_cost, p.split_net_cost)) AS INT64), p.unallocated_net_cost * 30.4 / p.cost_days,
           p.unallocated_core_hours / (p.cost_days * 24), p.unallocated_gib_hours / (p.cost_days * 24),
           CAST(ROUND(100 * s.idle_recoverable_share) AS INT64)) AS details
  FROM pool AS p
  CROSS JOIN s
  WHERE p.last_date >= s.active_since
    AND SAFE_DIVIDE(p.unallocated_net_cost, p.split_net_cost) >= s.idle_min_share
    AND p.unallocated_net_cost * 30.4 / p.cost_days >= s.idle_min_monthly_cost
  UNION ALL
  SELECT
    p.*,
    'SYSTEM_OVERHEAD',
    'REVIEW',
    SAFE_DIVIDE(p.overhead_net_cost, p.split_net_cost),
    CAST(NULL AS FLOAT64),
    'kube:system-overhead share of vCPU / memory cost',
    CAST(NULL AS FLOAT64),
    FORMAT('%d%% of the vCPU / memory cost of this node pool (%.0f net per month) is capacity GKE reserves on each node for the operating system, kubelet and eviction threshold (kube:system-overhead): %.1f vCPUs and %.1f GiB on average. The reserve is a much larger share on small and shared-core machine types (e2-micro, e2-small, e2-medium); fewer, larger nodes lower it. Review the machine type.',
           CAST(ROUND(100 * SAFE_DIVIDE(p.overhead_net_cost, p.split_net_cost)) AS INT64), p.overhead_net_cost * 30.4 / p.cost_days,
           p.overhead_core_hours / (p.cost_days * 24), p.overhead_gib_hours / (p.cost_days * 24))
  FROM pool AS p
  CROSS JOIN s
  WHERE p.last_date >= s.active_since
    AND SAFE_DIVIDE(p.overhead_net_cost, p.split_net_cost) >= s.overhead_min_share
    AND p.overhead_net_cost * 30.4 / p.cost_days >= s.overhead_min_monthly_cost
),
env AS (
  SELECT project_id, ANY_VALUE(env_label) AS env_label FROM pool GROUP BY project_id
),
wl AS (
  -- One row per workload with autoscaler recommendations and requested cost
  SELECT
    project_id,
    cluster_name,
    namespace,
    controller_kind,
    controller_name,
    ANY_VALUE(location) AS location,
    ANY_VALUE(node_pools) AS node_pools,
    ANY_VALUE(workload_monthly_net_cost) AS monthly_cost,
    ANY_VALUE(avg_requested_cores) AS avg_requested_cores,
    ANY_VALUE(avg_requested_gib) AS avg_requested_gib,
    ANY_VALUE(last_cost_date) AS last_cost_date,
    ANY_VALUE(cud_covered) AS cud_covered,
    MAX(reco_days) AS reco_days,
    MAX(last_reco_date) AS last_reco_date,
    COUNT(*) AS containers,
    SUM(rec_cpu_cores) AS rec_cpu_cores,
    SUM(rec_memory_gib) AS rec_memory_gib,
    STRING_AGG(FORMAT('%s %.3f vCPU / %.0f MiB (p99 %.3f vCPU / %.0f MiB)', container_name,
                      IFNULL(rec_cpu_cores, 0), 1024 * IFNULL(rec_memory_gib, 0),
                      IFNULL(rec_cpu_cores_p99, 0), 1024 * IFNULL(rec_memory_gib_p99, 0)), '; ' ORDER BY container_name) AS container_detail
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_workloads`
  WHERE match_status = 'MATCHED'
  GROUP BY project_id, cluster_name, namespace, controller_kind, controller_name
),
wl_ranked AS (
  SELECT
    w.*,
    ROW_NUMBER() OVER (PARTITION BY w.project_id, w.cluster_name ORDER BY w.monthly_cost DESC) AS cost_rank
  FROM wl AS w
  CROSS JOIN s
  WHERE w.monthly_cost >= s.rightsizing_min_monthly_cost
    AND w.last_cost_date >= s.active_since
)
SELECT
  TIMESTAMP(DATE_ADD(r.last_date, INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of,
  'gke' AS service,
  'BILLING' AS source,
  r.project_id,
  COALESCE(r.env_label, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  r.region AS location,
  'gke_node_pool' AS resource_type,
  r.cluster_name AS parent_id,
  r.node_pool AS resource_id,
  CONCAT(r.cluster_name, '/', r.node_pool) AS resource_label,
  r.rule,
  r.category,
  ROUND(r.current_value, 4) AS current_value,
  ROUND(r.recommended_value, 4) AS recommended_value,
  r.unit,
  FORMAT('%d days; %.0f net per month (%.0f split by cost allocation): kube:unallocated %d%%, kube:system-overhead %d%%; %.1f vCPUs / %.1f GiB on average',
         r.cost_days, r.net_cost * 30.4 / r.cost_days, r.split_net_cost * 30.4 / r.cost_days,
         CAST(ROUND(100 * SAFE_DIVIDE(r.unallocated_net_cost, r.split_net_cost)) AS INT64), CAST(ROUND(100 * SAFE_DIVIDE(r.overhead_net_cost, r.split_net_cost)) AS INT64),
         r.split_core_hours / (r.cost_days * 24), r.split_gib_hours / (r.cost_days * 24)) AS utilization_summary,
  ROUND(r.est_monthly_savings, 2) AS est_monthly_savings,
  ROUND(r.net_cost * 30.4 / r.cost_days, 2) AS current_monthly_cost,
  CAST(NULL AS FLOAT64) AS unit_price,
  IF(r.rule = 'NODE_POOL_IDLE_CAPACITY',
     FORMAT('%d%% of the kube:unallocated net cost of the node pool, last 30 days', CAST(ROUND(100 * s.idle_recoverable_share) AS INT64)),
     'kube:system-overhead net cost, last 30 days (no saving estimated)') AS price_basis,
  r.cud_covered,
  s.window_days,
  r.cost_days * 24 AS hours_observed,
  r.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM pool_rules AS r
CROSS JOIN s
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
UNION ALL
SELECT
  TIMESTAMP(DATE_ADD(GREATEST(w.last_cost_date, IFNULL(w.last_reco_date, w.last_cost_date)), INTERVAL 1 DAY), '{{TIME_ZONE}}'),
  'gke',
  'MONITORING',
  w.project_id,
  COALESCE(e.env_label, o.service_class),
  o.owner_email,
  o.sbo_name,
  w.location,
  'gke_workload',
  w.cluster_name,
  CONCAT(w.namespace, '/', IFNULL(w.controller_kind, '?'), '/', w.controller_name),
  CONCAT(w.cluster_name, '/', w.namespace, '/', w.controller_name),
  'WORKLOAD_RIGHTSIZING',
  'REVIEW',
  CAST(NULL AS FLOAT64),  -- current request per replica: not available yet [G7]
  ROUND(w.rec_cpu_cores, 4),
  'vCPU per replica (autoscaler recommendation, all containers)',
  FORMAT('requests %.2f vCPUs and %.2f GiB on average (all replicas); autoscaler recommends %.3f vCPU and %.0f MiB per replica (%d containers, %d days)',
         IFNULL(w.avg_requested_cores, 0), IFNULL(w.avg_requested_gib, 0), IFNULL(w.rec_cpu_cores, 0), 1024 * IFNULL(w.rec_memory_gib, 0),
         w.containers, w.reco_days),
  CAST(NULL AS FLOAT64),
  ROUND(w.monthly_cost, 2),
  CAST(NULL AS FLOAT64),
  'no saving until current requests per replica are available',
  w.cud_covered,
  s.window_days,
  w.reco_days * 24,
  FORMAT('Requested cost %.0f net per month, number %d in its cluster. The autoscaler recommends per replica (highest daily p95, last 30 days): %s. Compare with the current requests and lower those above it (Vertical Pod Autoscaler in recommendation mode, or by hand); the saving appears once fewer nodes are needed.',
         w.monthly_cost, w.cost_rank, w.container_detail),
  CAST(NULL AS STRING),
  CAST(NULL AS STRING),
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM wl_ranked AS w
CROSS JOIN s
LEFT JOIN env AS e USING (project_id)
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE w.cost_rank <= s.rightsizing_top_n;

-- ---------------------------------------------------------------------------------------
-- Example queries (read-only)
-- ---------------------------------------------------------------------------------------

-- 9a. [G3] GKE SKUs in the last 30 days with their usage class and allocation: check that vCPU and memory SKUs are
--     classed CPU and RAM.
SELECT
  service_description,
  sku_description,
  pricing_unit,
  CASE
    WHEN REGEXP_CONTAINS(LOWER(sku_description), r'licens') THEN 'OTHER'
    WHEN REGEXP_CONTAINS(LOWER(sku_description), r'\bgpu\b|nvidia|\btpu') THEN 'GPU'
    WHEN REGEXP_CONTAINS(LOWER(sku_description), r'\bcores?\b|vcpu|\bm?cpu\b') THEN 'CPU'
    WHEN REGEXP_CONTAINS(LOWER(sku_description), r'\bram\b|memory') THEN 'RAM'
    ELSE 'OTHER' END AS usage_class,
  COUNTIF(k8s_namespace IS NOT NULL) > 0 AS split_by_cost_allocation,
  ROUND(SUM(net_cost), 2) AS net_cost_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
WHERE svc = 'gke'
  AND usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY service_description, sku_description, pricing_unit
ORDER BY net_cost_30d DESC;

-- 9b. Where each cluster's money goes in the last 30 days: namespaces, idle capacity, system overhead, fees, and
--     cost not split by cost allocation.
SELECT
  project_id,
  cluster_name,
  allocation,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(100 * SAFE_DIVIDE(SUM(net_cost), SUM(SUM(net_cost)) OVER (PARTITION BY project_id, cluster_name)), 1) AS pct_of_cluster
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, cluster_name, allocation
ORDER BY project_id, cluster_name, net_cost_30d DESC;

-- 9c. [G5] The autoscaler table's metrics and units, with typical values, to confirm the CPU / memory mapping.
SELECT
  metric,
  unit,
  COUNT(*) AS row_count,
  COUNT(DISTINCT CONCAT(cluster_name, '/', namespace, '/', controller_name, '/', container_name)) AS containers,
  APPROX_QUANTILES(p95, 4) AS p95_quartiles
FROM `{{GKE_RECO_DAILY_TABLE}}`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY metric, unit;

-- 9d. Workload match coverage: requested cost with and without autoscaler recommendations (one cost row per workload).
SELECT
  match_status,
  COUNT(DISTINCT CONCAT(cluster_name, '/', namespace, '/', IFNULL(controller_kind, '?'), '/', controller_name)) AS workloads,
  COUNT(container_name) AS containers,
  ROUND(SUM(IF(is_workload_cost_row, workload_net_cost_30d, 0)), 2) AS net_cost_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_workloads`
GROUP BY match_status
ORDER BY net_cost_30d DESC;

-- 9e. Recommendations, largest savings first.
SELECT rule, category, project_id, resource_label, current_value, recommended_value, unit, est_monthly_savings,
       current_monthly_cost, utilization_summary, details
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_gke_recommendations`
ORDER BY est_monthly_savings DESC NULLS LAST, current_monthly_cost DESC;
