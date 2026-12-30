/* =====================================================================================
   05 - Network spike investigation: which hour, SKU and resource, then who
   -------------------------------------------------------------------------------------
   Creates:
     tvf_co_network_spike(p_project_id STRING, p_start TIMESTAMP, p_end TIMESTAMP, p_egress_class STRING)
       Hourly network cost read straight from the detailed export: one row per usage hour x project x egress
       class x SKU x resource x region / zone, with GiB, gross and net cost, the row's share of the window's net
       cost, the hour's total and share, and ranks. Usage hours in [p_start, p_end); both are required.
       p_project_id NULL = all projects; p_egress_class NULL = all classes (else one of file 04's classes).
       The NETWORK_COST_SPIKE rows of vw_co_networking_recommendations carry a ready-made call in details.
   Then read-only queries (run each on its own):
     A. BigQuery jobs in a window (INFORMATION_SCHEMA.JOBS_BY_PROJECT), by user, job type and destination: the
        BigQuery side of "who" for BigQuery data-transfer charges. A commented variant reads the organization.
     B. Optional and commented: Admin Activity audit logs, VPC Flow Logs and Cloud Storage Data Access logs in a
        Log Analytics linked dataset, to name the principal or workload behind a transfer.
     C. Example calls.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{DETAILED_EXPORT}}, {{TIME_ZONE}}, {{LOCATION}}, {{LOG_DATASET}}

   Rows: the same network SKUs as vw_co_networking_daily, by the same condition as the base view's networking bucket
   (file 02): the Networking service, the network SKUs of Compute Engine and Cloud Storage, and BigQuery's network
   SKUs ('BigQuery: Network Data Transfer ...', 'Replication Networking Traffic ...', 'General Data Transfer
   Networking Traffic ...') [N11]. Net cost = cost + all credits except promotions, the same definition as
   co_resource_cost_daily (file 02); tax rows are left out. egress_class and network_tier use the same CASE
   expressions as file 04 (copied word for word): change both files together.

   Cost: the partition filter (_PARTITIONTIME from the day before p_start to 3 days after p_end) is built from the
   parameters, so BigQuery reads only those days of the export, and only the columns used.

   CAVEATS
     [N11] The row filter repeats the base view's networking condition (file 02), so a window of this function
           matches vw_co_networking_daily for the same days; change the two together. Other services' own network
           SKUs (Cloud SQL, Cloud Run, ...) are in neither.
     [N12] usage_hour is UTC, as in the export; usage_hour_local is in {{TIME_ZONE}}, like the other views' dates.
           Billing rows arrive hours late and are sometimes corrected days later: rows exported more than 3 days
           after p_end are missed, and the newest hours are incomplete.
     [N13] Billing names the resource (VM, bucket, address, forwarding rule), not who caused the traffic. Query A
           covers BigQuery; the logs in B cover the rest, once they are routed to Log Analytics (see
           "Logging for network attribution (optional).md" in this folder).
     [N14] Query A needs bigquery.jobs.listAll on the project it reads (BigQuery Resource Viewer, or BigQuery Admin);
           the organization variant needs it on the organization. INFORMATION_SCHEMA is regional: write the region of
           the datasets involved, in lower case (US -> region-us). Global queries record the regions they read in
           global_query_info; cross-region copies show as COPY jobs.
     [N15] [REVIEW REQUIRED - N15] Flow-log bytes are sampled estimates. Query B2 uses them only as weights to split
           each VM's billed cost across sources and destinations; the split is an estimate, not a bill.
   ===================================================================================== */

CREATE OR REPLACE TABLE FUNCTION `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`(
  p_project_id STRING, p_start TIMESTAMP, p_end TIMESTAMP, p_egress_class STRING)
OPTIONS (description = 'Hourly network cost from the detailed billing export for a project (NULL = all) and a window [p_start, p_end), by egress class, SKU and resource (cost optimization pack)')
AS
WITH c AS (
  SELECT
    TIMESTAMP_TRUNC(usage_start_time, HOUR) AS usage_hour,
    project.id AS project_id,
    service.description AS service_description,
    sku.id AS sku_id,
    sku.description AS sku_description,
    usage.pricing_unit AS pricing_unit,
    NULLIF(resource.name, '') AS resource_name,
    NULLIF(resource.global_name, '') AS resource_global_name,
    COALESCE(NULLIF(location.region, ''), REGEXP_EXTRACT(resource.global_name, r'/(?:regions|zones|locations)/([a-z]+-[a-z]+[0-9]+)')) AS region,
    COALESCE(NULLIF(location.zone, ''), REGEXP_EXTRACT(resource.global_name, r'/(?:zones|locations)/([a-z]+-[a-z]+[0-9]+-[a-z])(?:/|$)')) AS zone,
    usage.amount_in_pricing_units AS usage_amount,
    cost AS gross_cost,
    cost + (SELECT IFNULL(SUM(cr.amount), 0) FROM UNNEST(credits) AS cr WHERE IFNULL(cr.type, '') != 'PROMOTION') AS net_cost,
    LOWER(IFNULL(sku.description, '')) AS d
  FROM `{{DETAILED_EXPORT}}`
  WHERE _PARTITIONTIME BETWEEN TIMESTAMP_SUB(TIMESTAMP_TRUNC(p_start, DAY), INTERVAL 1 DAY)
                           AND TIMESTAMP_ADD(TIMESTAMP_TRUNC(p_end, DAY), INTERVAL 3 DAY)
    AND usage_start_time >= p_start
    AND usage_start_time < p_end
    AND (p_project_id IS NULL OR project.id = p_project_id)
    AND IFNULL(cost_type, 'regular') != 'tax'
    -- the base view's networking condition (file 02, svc = 'networking'): keep the two identical [N11]
    AND (service.description = 'Networking'
         OR (service.description IN ('Compute Engine', 'Cloud Storage')
             AND REGEXP_CONTAINS(LOWER(sku.description), r'network|data transfer|egress|download|load balanc|cloud nat|interconnect|vpn|cdn|external ip|static ip|ip charge|ip address'))
         OR (service.description = 'BigQuery' AND REGEXP_CONTAINS(LOWER(sku.description), r'network|data transfer')))
),
k AS (
  SELECT
    c.*,
    -- egress_class: keep this CASE identical to file 04 (vw_co_networking_daily) [N1]
    CASE
      WHEN REGEXP_CONTAINS(d, r'cloud armor|security polic') THEN 'CLOUD_ARMOR'
      WHEN REGEXP_CONTAINS(d, r'\bnat\b') THEN 'NAT'
      WHEN REGEXP_CONTAINS(d, r'private service connect|\bpsc\b') THEN 'PSC'
      WHEN REGEXP_CONTAINS(d, r'load balanc|forwarding rule') THEN 'LOAD_BALANCING'
      WHEN REGEXP_CONTAINS(d, r'interconnect|\bvpn\b|carrier peering|direct peering|cross-cloud') THEN 'HYBRID'
      WHEN REGEXP_CONTAINS(d, r'\bcdn\b|cache fill|edge cache') THEN 'CDN'
      WHEN REGEXP_CONTAINS(d, r'external ip|static ip|ip charge|ip address') THEN 'IP_ADDRESS'
      WHEN REGEXP_CONTAINS(d, r'network intelligence|service directory|firewall|packet mirroring|cloud ids|cloud dns|ngfw|telemetry') THEN 'NETWORK_SERVICES'
      WHEN REGEXP_CONTAINS(d, r'data transfer in\b|\bingress\b') THEN 'INGRESS'
      WHEN REGEXP_CONTAINS(d, r'google services|google egress|google-api') THEN 'GOOGLE_SERVICES'
      WHEN REGEXP_CONTAINS(d, r'snapshot') THEN 'INTER_REGION'
      WHEN REGEXP_CONTAINS(d, r'internet|download') THEN 'INTERNET'
      WHEN REGEXP_CONTAINS(d, r'inter[- ]?zone') THEN 'INTER_ZONE'
      WHEN REGEXP_CONTAINS(d, r'intra[- ]?zone') THEN 'INTRA_ZONE'
      WHEN service_description = 'Cloud Storage' AND REGEXP_CONTAINS(d, r'replication') THEN 'STORAGE_REPLICATION'
      WHEN service_description = 'Cloud Storage' AND REGEXP_CONTAINS(d, r'multi-region') THEN 'STORAGE_MULTI_REGION'
      WHEN REGEXP_CONTAINS(d, r'inter[- ]?region|between .+ and |from .+ to |within ') THEN 'INTER_REGION'
      WHEN REGEXP_CONTAINS(d, r'egress|data transfer') THEN 'OTHER_DATA_TRANSFER'
      ELSE 'OTHER' END AS egress_class
  FROM c
),
t AS (
  SELECT
    k.*,
    -- network_tier: keep this CASE identical to file 04
    CASE
      WHEN egress_class NOT IN ('INTERNET', 'INGRESS') THEN NULL
      WHEN REGEXP_CONTAINS(d, r'\bstandard\b') THEN 'STANDARD'
      WHEN egress_class = 'INTERNET' OR REGEXP_CONTAINS(d, r'internet') THEN 'PREMIUM' END AS network_tier
  FROM k
),
h AS (
  SELECT
    usage_hour,
    project_id,
    service_description AS billing_service,
    egress_class,
    network_tier,
    sku_id,
    sku_description,
    pricing_unit,
    region,
    zone,
    REGEXP_EXTRACT(resource_global_name, r'/([A-Za-z]+)/[^/]+$') AS resource_kind,
    resource_name,
    resource_global_name,
    SUM(usage_amount) AS usage_amount,
    SUM(CASE pricing_unit WHEN 'gibibyte' THEN usage_amount WHEN 'tebibyte' THEN usage_amount * 1024 END) AS usage_gib,
    SUM(gross_cost) AS gross_cost,
    SUM(net_cost) AS net_cost
  FROM t
  WHERE p_egress_class IS NULL OR egress_class = UPPER(TRIM(p_egress_class))
  GROUP BY usage_hour, project_id, billing_service, egress_class, network_tier, sku_id, sku_description, pricing_unit, region, zone,
           resource_kind, resource_name, resource_global_name
)
SELECT
  usage_hour,
  DATETIME(usage_hour, '{{TIME_ZONE}}') AS usage_hour_local,
  project_id,
  billing_service,
  egress_class,
  network_tier,
  sku_id,
  sku_description,
  pricing_unit,
  region,
  zone,
  resource_kind,
  resource_name,
  resource_global_name,
  usage_amount,
  usage_gib,
  gross_cost,
  net_cost,
  SUM(net_cost) OVER (PARTITION BY usage_hour) AS hour_net_cost,
  ROUND(100 * SAFE_DIVIDE(net_cost, SUM(net_cost) OVER ()), 3) AS pct_of_window_cost,
  ROUND(100 * SAFE_DIVIDE(SUM(net_cost) OVER (PARTITION BY usage_hour), SUM(net_cost) OVER ()), 3) AS hour_pct_of_window_cost,
  RANK() OVER (ORDER BY net_cost DESC) AS rank_in_window,
  RANK() OVER (PARTITION BY usage_hour ORDER BY net_cost DESC) AS rank_in_hour
FROM h;

-- ---------------------------------------------------------------------------------------
-- A. BigQuery side of "who" (read-only)
-- ---------------------------------------------------------------------------------------

-- A1. Jobs in the window by user, job type, statement type and destination dataset, for spikes on BigQuery network
--     SKUs (cross-region copy or replication, internet egress). JOBS_BY_PROJECT lists the jobs of the project the
--     query runs in: run it in the project the charges are billed to, or prefix the view with `project-id`. [N14]
--     Set the window in the WHERE clause (creation_time is the partition column; start a few hours early to catch
--     long jobs). hint says how a job can move data across regions.
WITH j AS (
  SELECT
    user_email,
    job_type,
    IFNULL(statement_type, '') AS statement_type,
    job_id,
    creation_time,
    end_time,
    IFNULL(CONCAT(destination_table.project_id, '.', destination_table.dataset_id), '') AS destination_dataset,
    total_bytes_processed,
    total_bytes_billed,
    transferred_bytes,
    copy_job_statistics.copied_logical_bytes AS copied_bytes,
    ARRAY_TO_STRING(global_query_info.remote_regions, ', ') AS remote_regions
  FROM `region-{{LOCATION}}`.INFORMATION_SCHEMA.JOBS_BY_PROJECT
  WHERE creation_time BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 3 DAY) AND CURRENT_TIMESTAMP()
)
SELECT
  user_email,
  job_type,
  statement_type,
  destination_dataset,
  COUNT(*) AS jobs,
  ROUND(SUM(total_bytes_processed) / POW(1024, 3), 1) AS gib_processed,
  ROUND(SUM(total_bytes_billed) / POW(1024, 3), 1) AS gib_billed,
  ROUND(SUM(copied_bytes) / POW(1024, 3), 1) AS gib_copied,
  ROUND(SUM(transferred_bytes) / POW(1024, 3), 1) AS gib_transferred_cross_cloud,
  STRING_AGG(DISTINCT NULLIF(remote_regions, ''), '; ') AS remote_regions,
  CASE
    WHEN job_type = 'COPY' THEN 'copy: crosses regions if the destination dataset is in another location'
    WHEN job_type IN ('EXTRACT', 'LOAD') OR statement_type IN ('EXPORT_DATA', 'LOAD_DATA') THEN 'Cloud Storage transfer: crosses regions if the bucket is in another location'
    WHEN COUNTIF(IFNULL(remote_regions, '') != '') > 0 THEN 'global query: reads tables in other regions'
    WHEN SUM(transferred_bytes) > 0 THEN 'cross-cloud transfer'
    WHEN statement_type IN ('INSERT', 'UPDATE', 'DELETE', 'MERGE', 'CREATE_TABLE_AS_SELECT', 'TRUNCATE_TABLE')
      THEN 'writes: copied to the secondary region if the dataset has cross-region replication'
    ELSE '' END AS hint,
  MIN(creation_time) AS first_job_created,
  MAX(end_time) AS last_job_ended,
  ARRAY_TO_STRING(ARRAY_AGG(job_id ORDER BY IFNULL(copied_bytes, 0) + IFNULL(total_bytes_processed, 0) DESC LIMIT 3), ', ') AS largest_jobs
FROM j
GROUP BY user_email, job_type, statement_type, destination_dataset
ORDER BY gib_copied DESC, gib_processed DESC
LIMIT 100;

/* A2. The same for every project of the organization (needs bigquery.jobs.listAll on the organization, e.g. BigQuery
       Resource Viewer granted at the organization) [N14]. Replace the project ID, or drop that line for all projects.

WITH j AS (
  SELECT
    project_id,
    user_email,
    job_type,
    IFNULL(statement_type, '') AS statement_type,
    job_id,
    IFNULL(CONCAT(destination_table.project_id, '.', destination_table.dataset_id), '') AS destination_dataset,
    total_bytes_processed,
    copy_job_statistics.copied_logical_bytes AS copied_bytes,
    transferred_bytes,
    ARRAY_TO_STRING(global_query_info.remote_regions, ', ') AS remote_regions
  FROM `region-{{LOCATION}}`.INFORMATION_SCHEMA.JOBS_BY_ORGANIZATION
  WHERE creation_time BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 3 DAY) AND CURRENT_TIMESTAMP()
    AND project_id = 'my-project-id'
)
SELECT
  project_id, user_email, job_type, statement_type, destination_dataset,
  COUNT(*) AS jobs,
  ROUND(SUM(total_bytes_processed) / POW(1024, 3), 1) AS gib_processed,
  ROUND(SUM(copied_bytes) / POW(1024, 3), 1) AS gib_copied,
  ROUND(SUM(transferred_bytes) / POW(1024, 3), 1) AS gib_transferred_cross_cloud,
  STRING_AGG(DISTINCT NULLIF(remote_regions, ''), '; ') AS remote_regions,
  ARRAY_TO_STRING(ARRAY_AGG(job_id ORDER BY IFNULL(copied_bytes, 0) + IFNULL(total_bytes_processed, 0) DESC LIMIT 3), ', ') AS largest_jobs
FROM j
GROUP BY project_id, user_email, job_type, statement_type, destination_dataset
ORDER BY gib_copied DESC, gib_processed DESC
LIMIT 100;
*/

/* ---------------------------------------------------------------------------------------
   B. OPTIONAL: who or what caused the transfer, from logs (all queries commented)
   ---------------------------------------------------------------------------------------
   Needs: the logs routed to a Log Analytics bucket by a non-intercepting aggregated sink, and a linked BigQuery
   dataset on that bucket ({{LOG_DATASET}}, view _AllLogs). Setup, cost and who does what are in
   "Logging for network attribution (optional).md" in this folder:
     B1 Admin Activity audit logs (free, always on; Tier 1 of the guide);
     B2 VPC Flow Logs on the subnets that carry the traffic (billed; Tier 2);
     B3 Cloud Storage Data Access logs, DATA_READ (billed; Tier 2).
   Log Analytics only holds entries routed after the bucket was set up. The queries use the documented _AllLogs
   columns: log_name, timestamp, resource.type / resource.labels (JSON), proto_payload.audit_log, and json_payload
   (JSON) for flow logs. Set the same project and window in the function call and in the timestamp filter.
   If flow logs go to a BigQuery dataset through their own sink instead, the table is
   compute_googleapis_com_vpc_flows_* and the fields are columns (jsonPayload.connection.src_ip, jsonPayload.bytes_sent,
   ...), so B2 needs those paths instead of JSON_VALUE(json_payload. ...).

-- B1. Who created or changed the resources with the most network cost in the window (from a week before it).
WITH spike AS (
  SELECT project_id, resource_name, ANY_VALUE(resource_kind) AS resource_kind, SUM(net_cost) AS net_cost
  FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`('my-project-id', TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY), CURRENT_TIMESTAMP(), NULL)
  WHERE resource_name IS NOT NULL
  GROUP BY project_id, resource_name
  ORDER BY net_cost DESC
  LIMIT 20
)
SELECT
  s.project_id,
  s.resource_kind,
  s.resource_name,
  ROUND(s.net_cost, 2) AS net_cost_in_window,
  a.timestamp,
  a.proto_payload.audit_log.authentication_info.principal_email AS principal,
  a.proto_payload.audit_log.method_name AS method,
  a.proto_payload.audit_log.resource_name AS audited_resource,
  a.resource.type AS audited_resource_type
FROM spike AS s
JOIN `{{LOG_DATASET}}._AllLogs` AS a
  ON JSON_VALUE(a.resource.labels.project_id) = s.project_id
 AND ENDS_WITH(a.proto_payload.audit_log.resource_name, CONCAT('/', s.resource_name))
WHERE ENDS_WITH(a.log_name, '/logs/cloudaudit.googleapis.com%2Factivity')
  AND a.timestamp BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 9 DAY) AND CURRENT_TIMESTAMP()
ORDER BY s.net_cost DESC, a.timestamp;

-- B2. Which workloads and destinations sent the traffic behind each VM's inter-zone, inter-region and internet
--     cost: the VM's billed cost in the window, split by the flow-log bytes from that VM [REVIEW REQUIRED - N15].
--     Pods sending to the internet through the node's address show the node, not the Pod.
WITH billed AS (
  SELECT project_id, resource_name AS vm_name, egress_class, SUM(net_cost) AS net_cost
  FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`('my-project-id', TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY), CURRENT_TIMESTAMP(), NULL)
  WHERE resource_kind = 'instances' AND egress_class IN ('INTER_ZONE', 'INTER_REGION', 'INTERNET')
  GROUP BY project_id, vm_name, egress_class
),
flows AS (
  SELECT
    JSON_VALUE(json_payload.src_instance.project_id) AS project_id,
    JSON_VALUE(json_payload.src_instance.vm_name) AS vm_name,
    CASE
      WHEN JSON_VALUE(json_payload.dest_instance.zone) = JSON_VALUE(json_payload.src_instance.zone) THEN 'INTRA_ZONE'
      WHEN JSON_VALUE(json_payload.dest_instance.region) = JSON_VALUE(json_payload.src_instance.region) THEN 'INTER_ZONE'
      WHEN JSON_VALUE(json_payload.dest_instance.region) IS NOT NULL THEN 'INTER_REGION'
      WHEN JSON_VALUE(json_payload.dest_location.country) IS NOT NULL THEN 'INTERNET'
      ELSE 'OTHER' END AS egress_class,
    COALESCE(CONCAT('pod ', JSON_VALUE(json_payload.src_gke_details.pod.pod_namespace), '/',
                    JSON_VALUE(json_payload.src_gke_details.pod.pod_workload.workload_name)),
             CONCAT('vm ', JSON_VALUE(json_payload.src_instance.vm_name))) AS source,
    COALESCE(CONCAT('pod ', JSON_VALUE(json_payload.dest_gke_details.pod.pod_namespace), '/',
                    JSON_VALUE(json_payload.dest_gke_details.pod.pod_workload.workload_name)),
             CONCAT('vm ', JSON_VALUE(json_payload.dest_instance.vm_name), ' (', JSON_VALUE(json_payload.dest_instance.zone), ')'),
             CONCAT('internet ', JSON_VALUE(json_payload.dest_location.country), ' ', IFNULL(JSON_VALUE(json_payload.dest_location.city), ''),
                    ' AS', IFNULL(JSON_VALUE(json_payload.dest_location.asn), '?')),
             CONCAT('ip ', JSON_VALUE(json_payload.connection.dest_ip))) AS destination,
    SUM(SAFE_CAST(JSON_VALUE(json_payload.bytes_sent) AS INT64)) AS bytes_sent
  FROM `{{LOG_DATASET}}._AllLogs`
  WHERE ENDS_WITH(log_name, '/logs/compute.googleapis.com%2Fvpc_flows')
    AND timestamp BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY) AND CURRENT_TIMESTAMP()
    AND JSON_VALUE(json_payload.reporter) = 'SRC'
  GROUP BY project_id, vm_name, egress_class, source, destination
)
SELECT
  b.project_id,
  b.vm_name,
  b.egress_class,
  f.source,
  f.destination,
  ROUND(f.bytes_sent / POW(1024, 3), 2) AS flow_gib_sampled,
  ROUND(100 * SAFE_DIVIDE(f.bytes_sent, SUM(f.bytes_sent) OVER (PARTITION BY b.project_id, b.vm_name, b.egress_class)), 1) AS pct_of_vm_bytes,
  ROUND(b.net_cost * SAFE_DIVIDE(f.bytes_sent, SUM(f.bytes_sent) OVER (PARTITION BY b.project_id, b.vm_name, b.egress_class)), 2) AS est_net_cost
FROM billed AS b
JOIN flows AS f ON f.project_id = b.project_id AND f.vm_name = b.vm_name AND f.egress_class = b.egress_class
ORDER BY est_net_cost DESC
LIMIT 100;

-- B3. Who read objects from the buckets with internet egress in the window. Audit logs carry no byte counts, so
--     this counts reads per principal and caller IP.
SELECT
  JSON_VALUE(resource.labels.bucket_name) AS bucket,
  proto_payload.audit_log.authentication_info.principal_email AS principal,
  proto_payload.audit_log.request_metadata.caller_ip AS caller_ip,
  COUNT(*) AS object_reads,
  MIN(timestamp) AS first_read,
  MAX(timestamp) AS last_read
FROM `{{LOG_DATASET}}._AllLogs`
WHERE ENDS_WITH(log_name, '/logs/cloudaudit.googleapis.com%2Fdata_access')
  AND proto_payload.audit_log.service_name = 'storage.googleapis.com'
  AND proto_payload.audit_log.method_name = 'storage.objects.get'
  AND timestamp BETWEEN TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY) AND CURRENT_TIMESTAMP()
  AND JSON_VALUE(resource.labels.bucket_name) IN (
    SELECT resource_name
    FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`('my-project-id', TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 2 DAY), CURRENT_TIMESTAMP(), 'INTERNET')
    WHERE resource_kind = 'buckets')
GROUP BY bucket, principal, caller_ip
ORDER BY object_reads DESC
LIMIT 50;
*/

-- ---------------------------------------------------------------------------------------
-- C. Example calls (read-only)
-- ---------------------------------------------------------------------------------------

-- C1. The 50 most expensive hour x SKU x resource rows of the last 3 days, all projects and classes.
SELECT usage_hour_local, project_id, egress_class, network_tier, sku_description, resource_kind, resource_name, region, zone,
       ROUND(usage_gib, 3) AS gib, ROUND(net_cost, 4) AS net_cost, pct_of_window_cost, rank_in_window
FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`(NULL, TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 3 DAY), CURRENT_TIMESTAMP(), NULL)
ORDER BY rank_in_window
LIMIT 50;

-- C2. Hour by hour for one project and class over the last 7 days: when did it start, and which resources led?
--     Replace the project ID and the class (one of file 04's egress classes, or NULL for all).
SELECT
  usage_hour_local,
  ROUND(SUM(net_cost), 4) AS hour_cost,
  ROUND(SUM(usage_gib), 3) AS hour_gib,
  ARRAY_TO_STRING(ARRAY_AGG(FORMAT('%s %.4f', IFNULL(resource_name, '(no resource name)'), net_cost) ORDER BY net_cost DESC LIMIT 3), '; ') AS top_resources
FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`('my-project-id', TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY), CURRENT_TIMESTAMP(), 'INTER_ZONE')
GROUP BY usage_hour_local
ORDER BY usage_hour_local;

-- C3. Daily cost by class from the hourly rows, last 14 days, all projects: compare with the 21-day baseline that
--     NETWORK_COST_SPIKE uses.
SELECT DATE(usage_hour_local) AS usage_date, egress_class, ROUND(SUM(net_cost), 2) AS day_net_cost, ROUND(SUM(usage_gib), 1) AS day_gib
FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`(NULL, TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 14 DAY), CURRENT_TIMESTAMP(), NULL)
GROUP BY usage_date, egress_class
HAVING day_net_cost != 0
ORDER BY usage_date, day_net_cost DESC;

-- C4. The spikes found by file 04, with the call to run for each.
SELECT project_id, resource_label AS egress_class, utilization_summary, details
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_recommendations`
WHERE rule = 'NETWORK_COST_SPIKE'
ORDER BY current_monthly_cost DESC;
