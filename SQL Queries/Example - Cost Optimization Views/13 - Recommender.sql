/* =====================================================================================
   13 - Recommender: Google Cloud Recommender recommendations, mapped to projects, services and owners
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_recommender                  ACTIVE recommendations from the latest snapshot of the Recommender export,
                                        one row per recommendation: freshness (snapshot_date, days_old, is_stale),
                                        project, service bucket, recommender, subtype, priority, target resource,
                                        description and Google's projected monthly savings.
     vw_co_recommender_recommendations  The same rows in the common 32-column recommendations shape
                                        (source = RECOMMENDER). The service files don't repeat Recommender rows;
                                        the combined view (file 14) adds this view once.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{RECOMMENDER_DATASET}}, {{STANDARD_EXPORT}}, {{TIME_ZONE}}

   Logic:
     Snapshot     The export writes every recommendation into one partition per day. Only the latest partition is
                  read, however old it is. days_old = today - snapshot_date; is_stale = days_old > stale_days (3) [R1].
     State        ACTIVE only (CLAIMED, SUCCEEDED, FAILED and DISMISSED are left out). A recommendation listed twice
                  in the snapshot is kept once (latest last_refresh_time).
     project_id   The project in the first target resource ('//<api>.googleapis.com/projects/<project>/...') when
                  it is a project ID. When it is a number, '_' (buckets) or missing: the project number (from the
                  target, else cloud_entity_id of project-level rows) mapped to its ID through the standard export's
                  project.number (last 37 days) [R2].
     service      compute (google.compute.*), gke (google.container.*), storage (google.storage.*),
                  cloudsql (google.cloudsql.*), bigquery (google.bigquery.*), run (google.run.*),
                  dataflow (google.dataflow.*), other (IAM, Resource Manager, ...).
     est_monthly_savings  COST impact only: -(units + nanos / 1e9) x 2,592,000 / duration seconds, i.e. Google's
                  projection scaled to a 30-day month (positive = saving), in the export's currency [R3].
     category     COST when the projected saving is above min_monthly_savings (0); else PERFORMANCE (performance
                  or reliability impact), HYGIENE (manageability or sustainability), REVIEW (security, a cost
                  impact without a saving, or anything else). Only COST rows carry est_monthly_savings.
     current_monthly_cost  Net cost of the target resource in the last 30 days (x 30.4 / days it had cost), when
                  the detailed export names it: VMs, disks, snapshots, images, IP addresses, buckets, Cloud SQL
                  instances, Cloud Run services, GKE clusters (node VMs + cluster fee) [R4].

   CAVEATS
     [R1] Freshness. Rows are only as fresh as the export's last run. If the transfer stops, the last snapshot
          stays, so every row carries is_stale, and details start with "STALE" and the snapshot date. Check 13a
          shows the latest partitions. [REVIEW REQUIRED - R1] Re-enable a stopped transfer before acting on rows.
     [R2] A project number with no cost in the last 37 days can't be mapped to an ID: project_id stays the number
          and the row gets no owner. Check 13c counts these rows.
     [R3] Google's projection, not ours: each recommender prices its own way (list or account prices). Two rows on
          the same resource (e.g. stop an idle VM and change its machine type) don't add up. Projections in a
          non-USD billing currency are in that currency (column currency).
     [R4] The target is matched by project, resource type and name. A target with no cost in the window may
          already be deleted (common with a stale snapshot); details say so. This join reads the detailed
          export (see file 02, [B1]); the other columns only need the Recommender export and the standard export.
     [R5] Cost of querying. The latest-partition filter is a subquery, so a dry run (and the pack's byte
          estimates) counts every partition of the export; at run time BigQuery reads only the latest one. The
          views skip the large recommendation_details column.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender`
OPTIONS (description = 'ACTIVE Recommender recommendations from the latest export snapshot, mapped to project and service, with freshness (cost optimization pack)')
AS
WITH settings AS (
  SELECT 3 AS stale_days  -- [R1] a snapshot older than this many days is STALE (the export runs once a day)
),
snap AS (
  -- The latest snapshot (partition) of the export, whatever its age
  SELECT MAX(_PARTITIONTIME) AS pt FROM `{{RECOMMENDER_DATASET}}.recommendations_export`
),
rec AS (
  SELECT
    e.name, e.cloud_entity_type, e.cloud_entity_id, e.location, e.recommender, e.recommender_subtype,
    e.target_resources, e.description, e.last_refresh_time, e.priority,
    e.primary_impact.category AS impact_category,
    e.primary_impact.cost_projection.cost.currency_code AS currency,
    -- Google's projection scaled to a 30-day month; a negative cost is a saving
    IF(e.primary_impact.category = 'COST',
       SAFE_DIVIDE(-(IFNULL(e.primary_impact.cost_projection.cost.units, 0)
                     + IFNULL(e.primary_impact.cost_projection.cost.nanos, 0) / 1e9) * 2592000,
                   e.primary_impact.cost_projection.duration.seconds),
       NULL) AS est_monthly_savings,
    DATE(e._PARTITIONTIME) AS snapshot_date,
    e.target_resources[SAFE_OFFSET(0)] AS target
  FROM `{{RECOMMENDER_DATASET}}.recommendations_export` AS e
  WHERE e._PARTITIONTIME = (SELECT pt FROM snap)
    AND e.state = 'ACTIVE'
  QUALIFY ROW_NUMBER() OVER (PARTITION BY e.name ORDER BY e.last_refresh_time DESC) = 1
),
pnum AS (
  -- [R2] Project number -> project ID, from the standard export (projects with cost in the last 37 days)
  SELECT project.number AS project_number, ANY_VALUE(project.id) AS project_id
  FROM `{{STANDARD_EXPORT}}`
  WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 37 DAY)
    AND project.number IS NOT NULL
  GROUP BY project_number
),
t AS (
  SELECT
    r.*,
    -- '_' and '-' stand for "any project" in some resource names (e.g. buckets): treat them as missing
    IF(seg IN ('_', '-'), NULL, seg) AS target_project,
    IF(r.cloud_entity_type = 'PROJECT_NUMBER', r.cloud_entity_id, NULL) AS entity_project_number
  FROM rec AS r
  LEFT JOIN UNNEST([REGEXP_EXTRACT(r.target, r'googleapis\.com/projects/([^/]+)')]) AS seg
)
SELECT
  t.snapshot_date,
  DATE_DIFF(CURRENT_DATE('{{TIME_ZONE}}'), t.snapshot_date, DAY) AS days_old,
  DATE_DIFF(CURRENT_DATE('{{TIME_ZONE}}'), t.snapshot_date, DAY) > s.stale_days AS is_stale,
  COALESCE(IF(REGEXP_CONTAINS(t.target_project, r'^[0-9]+$'), NULL, t.target_project),
           m1.project_id, m2.project_id, t.target_project, t.entity_project_number) AS project_id,
  COALESCE(t.entity_project_number, IF(REGEXP_CONTAINS(t.target_project, r'^[0-9]+$'), t.target_project, NULL)) AS project_number,
  CASE
    WHEN STARTS_WITH(t.recommender, 'google.compute.') THEN 'compute'
    WHEN STARTS_WITH(t.recommender, 'google.container.') THEN 'gke'
    WHEN STARTS_WITH(t.recommender, 'google.storage.') THEN 'storage'
    WHEN STARTS_WITH(t.recommender, 'google.cloudsql.') THEN 'cloudsql'
    WHEN STARTS_WITH(t.recommender, 'google.bigquery.') THEN 'bigquery'
    WHEN STARTS_WITH(t.recommender, 'google.run.') THEN 'run'
    WHEN STARTS_WITH(t.recommender, 'google.dataflow.') THEN 'dataflow'
    ELSE 'other' END AS service,
  t.recommender,
  t.recommender_subtype,
  CASE t.recommender
    WHEN 'google.compute.instance.IdleResourceRecommender' THEN 'Idle VM'
    WHEN 'google.compute.instance.MachineTypeRecommender' THEN 'VM machine type'
    WHEN 'google.compute.instanceGroupManager.MachineTypeRecommender' THEN 'MIG machine type'
    WHEN 'google.compute.disk.IdleResourceRecommender' THEN 'Idle disk'
    WHEN 'google.compute.address.IdleResourceRecommender' THEN 'Idle IP address'
    WHEN 'google.compute.image.IdleResourceRecommender' THEN 'Idle image'
    WHEN 'google.compute.commitment.UsageCommitmentRecommender' THEN 'Commitment purchase'
    WHEN 'google.compute.IdleResourceRecommender' THEN 'Idle reservation'
    WHEN 'google.compute.RightSizeResourceRecommender' THEN 'Reservation size'
    WHEN 'google.container.DiagnosisRecommender' THEN 'GKE diagnosis'
    WHEN 'google.storage.bucket.SoftDeleteRecommender' THEN 'Bucket soft delete'
    WHEN 'google.storage.bucket.AnywhereCacheRecommender' THEN 'Anywhere Cache'
    WHEN 'google.cloudsql.instance.IdleRecommender' THEN 'Idle Cloud SQL instance'
    WHEN 'google.cloudsql.instance.OverprovisionedRecommender' THEN 'Cloud SQL instance size'
    WHEN 'google.bigquery.capacityCommitments.Recommender' THEN 'BigQuery slots'
    WHEN 'google.bigquery.table.PartitionClusterRecommender' THEN 'BigQuery partitioning / clustering'
    WHEN 'google.run.service.CostRecommender' THEN 'Cloud Run CPU allocation'
    WHEN 'google.resourcemanager.projectUtilization.Recommender' THEN 'Unused project'
    ELSE 'Other' END AS recommendation_type,
  t.priority,
  t.impact_category,
  t.location,
  REGEXP_EXTRACT(t.target, r'/([^/]+)/[^/]+$') AS target_type,
  REGEXP_EXTRACT(t.target, r'([^/]+)$') AS target_name,
  t.target AS target_resource,
  ARRAY_LENGTH(t.target_resources) AS target_count,
  -- Drop the trailing "[Learn more](...)" link
  TRIM(SPLIT(IFNULL(t.description, ''), '[Learn more]')[SAFE_OFFSET(0)]) AS description,
  t.last_refresh_time,
  ROUND(t.est_monthly_savings, 2) AS est_monthly_savings,
  t.currency,
  t.name AS recommendation_name,
  t.cloud_entity_type,
  t.cloud_entity_id
FROM t
CROSS JOIN settings AS s
LEFT JOIN pnum AS m1 ON m1.project_number = t.target_project
LEFT JOIN pnum AS m2 ON m2.project_number = t.entity_project_number;

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender_recommendations`
OPTIONS (description = 'Recommender recommendations in the common recommendations shape, source = RECOMMENDER (cost optimization pack)')
AS
WITH settings AS (
  SELECT 0.0 AS min_monthly_savings  -- COST only when Google's projected saving per month is above this
),
r AS (
  SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender`
),
proj AS (
  -- Environment label of each project with cost in the last 30 days
  SELECT project_id, ANY_VALUE(env_label) AS env_label
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  GROUP BY project_id
),
cost_rows AS (
  -- [R4] Detailed-export rows that name a resource, keyed like Recommender targets (service, type, name)
  SELECT
    project_id, usage_date, net_cost, cud_credits, spend_cud_usage, k8s_cluster, service_description,
    CASE service_description
      WHEN 'Compute Engine' THEN 'compute' WHEN 'Networking' THEN 'compute' WHEN 'Cloud Storage' THEN 'storage'
      WHEN 'Cloud SQL' THEN 'cloudsql' WHEN 'Cloud Run' THEN 'run' END AS cost_service,
    CASE REGEXP_EXTRACT(resource_global_name, r'/([A-Za-z_]+)/[^/]+$')
      WHEN 'disk' THEN 'disks' WHEN 'snapshot' THEN 'snapshots' WHEN 'image' THEN 'images'
      ELSE REGEXP_EXTRACT(resource_global_name, r'/([A-Za-z_]+)/[^/]+$') END AS kind,
    REGEXP_EXTRACT(NULLIF(resource_name, ''), r'([^/]+)$') AS name
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
    AND service_description IN ('Compute Engine', 'Networking', 'Cloud Storage', 'Cloud SQL', 'Cloud Run', 'Kubernetes Engine')
),
cost AS (
  SELECT cost_service, project_id, kind, name,
         SUM(net_cost) AS net, COUNT(DISTINCT usage_date) AS days, MAX(usage_date) AS last_date,
         LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud
  FROM cost_rows
  WHERE name IS NOT NULL AND cost_service IS NOT NULL
  GROUP BY cost_service, project_id, kind, name
  UNION ALL
  -- GKE clusters: node VMs (label goog-k8s-cluster-name) plus the cluster fee
  SELECT 'gke', project_id, 'clusters', IFNULL(k8s_cluster, name),
         SUM(net_cost), COUNT(DISTINCT usage_date), MAX(usage_date), LOGICAL_OR(cud_credits != 0 OR spend_cud_usage)
  FROM cost_rows
  WHERE k8s_cluster IS NOT NULL OR (service_description = 'Kubernetes Engine' AND kind = 'clusters')
  GROUP BY 1, 2, 3, 4
),
last_cost AS (
  SELECT MAX(usage_date) AS last_date FROM cost_rows
),
x AS (
  SELECT
    r.*,
    c.net * 30.4 / c.days AS monthly_net,
    c.last_date AS target_last_billed,
    c.name IS NOT NULL AS target_billed,
    IFNULL(c.cud, FALSE) AS target_cud,
    lc.last_date AS cost_last_date,
    CASE
      WHEN r.impact_category = 'COST' AND r.est_monthly_savings > s.min_monthly_savings THEN 'COST'
      WHEN r.impact_category IN ('PERFORMANCE', 'RELIABILITY') THEN 'PERFORMANCE'
      WHEN r.impact_category IN ('MANAGEABILITY', 'SUSTAINABILITY') THEN 'HYGIENE'
      ELSE 'REVIEW' END AS category
  FROM r
  CROSS JOIN settings AS s
  CROSS JOIN last_cost AS lc
  LEFT JOIN cost AS c
    ON c.cost_service = r.service AND c.project_id = r.project_id AND c.kind = r.target_type AND c.name = r.target_name
)
SELECT
  x.last_refresh_time AS as_of,
  x.service,
  'RECOMMENDER' AS source,
  project_id,
  COALESCE(p.env_label, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  x.location,
  x.target_type AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  COALESCE(x.target_resource, x.recommendation_name) AS resource_id,
  COALESCE(x.target_name, x.recommendation_type) AS resource_label,
  UPPER(REPLACE(TRIM(IFNULL(x.recommender_subtype, 'RECOMMENDATION')), ' ', '_')) AS rule,
  x.category,
  CAST(NULL AS FLOAT64) AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value,
  CAST(NULL AS STRING) AS unit,
  CONCAT(IF(x.recommendation_type = 'Other', x.recommender, x.recommendation_type), IFNULL(CONCAT(' (', x.priority, ')'), '')) AS utilization_summary,
  IF(x.category = 'COST', x.est_monthly_savings, NULL) AS est_monthly_savings,
  ROUND(x.monthly_net, 2) AS current_monthly_cost,
  CAST(NULL AS FLOAT64) AS unit_price,
  CONCAT('Recommender projection per 30-day month', IFNULL(CONCAT(' (', x.currency, ')'), '')) AS price_basis,
  x.target_cud AS cud_covered,
  30 AS window_days,
  CAST(NULL AS INT64) AS hours_observed,
  CONCAT(
    IF(x.is_stale, FORMAT('STALE: Recommender snapshot of %t (%d days old). ', x.snapshot_date, x.days_old),
       FORMAT('Recommender snapshot of %t. ', x.snapshot_date)),
    IF(x.description = '', x.recommender, x.description),
    IF(x.target_count > 1, FORMAT(' (%d target resources)', x.target_count), ''),
    CASE
      WHEN NOT x.target_billed
           AND x.service IN ('compute', 'gke', 'storage', 'cloudsql', 'run')
           AND x.target_type IN ('instances', 'disks', 'snapshots', 'images', 'addresses', 'buckets', 'clusters', 'services')
        THEN ' No cost for this resource in the last 30 days: it may already be deleted.'
      WHEN x.target_last_billed < DATE_SUB(x.cost_last_date, INTERVAL 2 DAY)
        THEN FORMAT(' Last billed on %t: it may already be deleted.', x.target_last_billed)
      ELSE '' END,
    ' Recommender: ', x.recommender, '.') AS details,
  x.recommendation_name AS recommender_name,
  x.recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM x
LEFT JOIN proj AS p USING (project_id)
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- ---------------------------------------------------------------------------------------
-- Checks (read-only; run each on its own)
-- ---------------------------------------------------------------------------------------

-- 13a. Is the Recommender export fresh? The latest partitions of each export table, their age and row counts
--      (metadata only, no data scanned). Older than 3 days = STALE: check the transfer (BigQuery > Data transfers).
SELECT
  table_name,
  PARSE_DATE('%Y%m%d', partition_id) AS snapshot_date,
  DATE_DIFF(CURRENT_DATE('{{TIME_ZONE}}'), PARSE_DATE('%Y%m%d', partition_id), DAY) AS days_old,
  total_rows,
  last_modified_time
FROM `{{RECOMMENDER_DATASET}}.INFORMATION_SCHEMA.PARTITIONS`
WHERE table_name IN ('recommendations_export', 'insights_export')
  AND REGEXP_CONTAINS(partition_id, r'^[0-9]{8}$')
QUALIFY ROW_NUMBER() OVER (PARTITION BY table_name ORDER BY partition_id DESC) <= 5
ORDER BY table_name, snapshot_date DESC;

-- 13b. What does the latest snapshot recommend? ACTIVE recommendations by service, recommender and subtype,
--      with Google's projected savings per month.
SELECT
  service, recommender, recommender_subtype,
  COUNT(*) AS recommendations,
  COUNT(DISTINCT project_id) AS projects,
  ROUND(SUM(est_monthly_savings), 2) AS est_monthly_savings,
  ANY_VALUE(currency) AS currency,
  MIN(snapshot_date) AS snapshot_date,
  LOGICAL_OR(is_stale) AS is_stale
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender`
GROUP BY service, recommender, recommender_subtype
ORDER BY est_monthly_savings DESC NULLS LAST, recommendations DESC;

-- 13c. Do the rows reach an owner? Rows by project mapping: project ID found, number not mapped [R2], or no project
--      (organization, folder or billing-account level), and by owner mapping status.
SELECT
  CASE WHEN r.project_id IS NULL THEN 'NO_PROJECT (organization / folder / billing account)'
       WHEN REGEXP_CONTAINS(r.project_id, r'^[0-9]+$') THEN 'PROJECT_NUMBER_NOT_MAPPED'
       ELSE 'PROJECT_ID' END AS project_resolution,
  IFNULL(o.mapping_status, 'PROJECT_NOT_IN_TABLE') AS mapping_status,
  COUNT(*) AS recommendations,
  ROUND(SUM(r.est_monthly_savings), 2) AS est_monthly_savings
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_recommender` AS r
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
GROUP BY project_resolution, mapping_status
ORDER BY recommendations DESC;
