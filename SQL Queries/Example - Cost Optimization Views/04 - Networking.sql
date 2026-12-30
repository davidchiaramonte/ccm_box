/* =====================================================================================
   04 - Networking: network cost by traffic class, and network recommendations
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_networking_daily            Network cost per usage day x project x region / zone x egress class x SKU x
                                       resource, from co_resource_cost_daily (svc = 'networking': the Networking
                                       service and the network SKUs of Compute Engine, Cloud Storage and BigQuery).
     vw_co_networking_recommendations  The network rules below, in the pack's 32-column recommendations shape.
   Then read-only example queries (run each on its own).

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}

   vw_co_networking_daily
     egress_class   From the SKU description; the first match wins, in this order [N1]:
                      CLOUD_ARMOR, NAT, PSC (Private Service Connect), LOAD_BALANCING,
                      HYBRID (Interconnect, VPN, carrier / direct peering, cross-cloud), CDN (Cloud CDN, Media CDN),
                      IP_ADDRESS, NETWORK_SERVICES (Network Intelligence Center, Service Directory, firewall, packet
                      mirroring, Cloud IDS, Cloud DNS, Cloud NGFW, flow-log generation), INGRESS (usually free),
                      GOOGLE_SERVICES, INTERNET, INTER_ZONE, INTRA_ZONE, STORAGE_REPLICATION and STORAGE_MULTI_REGION
                      (Cloud Storage), INTER_REGION (also disk-snapshot transfer), OTHER_DATA_TRANSFER, OTHER.
     network_tier   STANDARD where the SKU says Standard; PREMIUM for the other INTERNET / INGRESS SKUs (Premium is
                    the default tier, and the Cloud Billing catalog files those SKUs as Premium); NULL otherwise.
     usage_gib      Usage of SKUs priced per gibibyte or tebibyte; NULL for hourly, monthly and per-request SKUs.
     resource_kind  The collection in resource.global_name: instances, buckets, addresses, forwardingRules, ...
     region, zone   From the base view (empty values are NULL there), else from the resource's global name.
     k8s_cluster, k8s_node_pool  GKE node labels, when the traffic left a GKE node.

   vw_co_networking_recommendations
     Window: the last 30 days. Monthly = window total x 30.4 / days with network cost in the window (an IP address:
     / days it was billed). Thresholds are in the settings CTE at the top of the view; a rule returns rows only at
     or above its threshold, and only with cost above 0. Every rule is REVIEW (no savings figure: the fixes are
     design changes) except IDLE_IP_ADDRESS.
     INTER_ZONE_HOTSPOT (REVIEW)          Per project: inter-zone transfer >= inter_zone_min_monthly (100) per
                                          month. Top 3 resources in details. Ported from the alerting toolkit.
     INTER_REGION_HOTSPOT (REVIEW)        Per project: inter-region transfer outside Cloud Storage (see
                                          STORAGE_NETWORK), BigQuery replication and copies included, >=
                                          inter_region_min_monthly (100). Top 3 resources and top 3 routes, read
                                          from the SKU name and source region (e.g. 'Americas to EMEA [us-west1]').
     INTERNET_EGRESS_TOP_TALKERS (REVIEW) Per resource: internet egress >= internet_min_monthly (100), at most
                                          internet_top_n (10) per project. Premium Tier traffic from VMs gets a
                                          Standard Tier note; buckets and other sources a CDN note; BigQuery a note
                                          on clients reading results from outside Google Cloud.
     NAT_DATA_PROCESSING (REVIEW)         Per project x region (x gateway, when billing names it): Cloud NAT data
                                          processing >= nat_min_monthly (50). Shows the GiB that VMs (Compute
                                          Engine) of the same project and region sent to Google services (Private
                                          Google Access) [N8].
     STORAGE_NETWORK (REVIEW)             Per bucket: Cloud Storage replication, multi-region and cross-region
                                          transfer >= storage_network_min_monthly (50).
     IDLE_IP_ADDRESS (COST or HYGIENE)    Per address: 'Static Ip Charge' (a reserved static external IP that is
                                          not attached to a resource, billed at the higher unused rate) >=
                                          idle_ip_min_monthly (1) per month, still billed on the newest or the day
                                          before. COST, savings = its monthly cost, when it was billed every day
                                          since it first appeared and for >= idle_ip_min_share (90%) of a typical
                                          day's hours; else HYGIENE (unused part of the time, no savings figure) [N5].
     NETWORK_COST_SPIKE (REVIEW)          Per project x egress class: the average day of the last 7 complete days is
                                          >= spike_min_ratio (2) x the median day of the 21 days before, and at
                                          least spike_min_increase_per_day (5) higher. details holds a ready-made
                                          call of file 05's tvf_co_network_spike (and points to file 05's BigQuery
                                          jobs query when BigQuery SKUs are involved) [N7].
     HYBRID_LINKS (REVIEW)                Per project x region: Interconnect port and VLAN attachment, VPN tunnel and
                                          NCC spoke charges >= hybrid_min_monthly (100) per month, against the GiB
                                          sent over Interconnect, VPN and peering in that region (charges without a
                                          region, such as Dedicated Interconnect ports: all regions) [N6]. BigQuery's
                                          cross-cloud transfer is left out: it doesn't use the customer's links.

   CAVEATS
     [N1] Classes come from regular expressions on SKU names. They follow the alerting toolkit's
          vw_util_networking_daily (same classes, same order), plus patterns for SKUs it misses: Cloud DNS, Cloud
          NGFW and flow-log generation (NETWORK_SERVICES), Media CDN edge cache (CDN), BigQuery's Google-API transfer
          (GOOGLE_SERVICES), cross-cloud transfer (HYBRID) and disk-snapshot transfer (INTER_REGION, not INTERNET).
          A new SKU name can land in OTHER_DATA_TRANSFER or OTHER: check example query 1. File 05 uses the same CASE
          expressions; keep the two files identical.
     [N2] Coverage is the base view's networking bucket: the Networking service and the network SKUs of Compute
          Engine, Cloud Storage and BigQuery (cross-region replication and copies, internet egress). Other services'
          own network SKUs (Cloud SQL, Cloud Run, ...) stay under their service in co_resource_cost_daily. File 05
          reads the same SKUs straight from the export.
     [N3] Some network SKUs carry no resource name (load balancer minimums, Cloud NAT processing and uptime, Cloud
          Armor requests, some Private Service Connect); empty names count as missing. That cost shows as
          '(no resource name)' and can only be placed by project, region and SKU. Example query 2 shows how much.
     [N4] Network SKUs aren't covered by commitments (cud_covered = FALSE). Traffic between the zones of regional
          services (regional disks, regional GKE clusters, HA databases) is there by design.
     [N5] [REVIEW REQUIRED - N5] Before releasing an address, check it with
          gcloud compute addresses list --filter="status=RESERVED": some are kept on purpose (partner allow-lists,
          DNS records, disaster-recovery cut-over).
     [N6] [REVIEW REQUIRED - N6] Ports and VLAN attachments are billed to the project that owns them (often a Shared
          VPC host); traffic is billed to the projects of the sending VMs. HYBRID_LINKS therefore compares a
          project's fixed charges with the traffic of the whole region (all projects). Capacity comes from SKU names
          ('10Gbps'), and only egress is billed, so the use shown is one-way and a lower bound.
     [N7] Billing rows for the newest day or two keep arriving. NETWORK_COST_SPIKE ends its recent week on the day
          before the newest usage date and needs 28 days of data (the base view keeps 35).
     [N8] The Google-services GiB in NAT_DATA_PROCESSING is an upper bound of what Private Google Access can take
          off NAT: VMs with external IP addresses reach Google services without NAT.
     [N9] The recommendations view reads vw_co_networking_daily several times (once per rule), and BigQuery runs a
          view again for each reference. Bytes are billed once, but slot time grows; on a large account,
          materialize co_resource_cost_daily as file 02 describes [B1].
     [N10] [REVIEW REQUIRED - N10] The thresholds are generic defaults (100 per month for the transfer rules). On a
          large account, raise them so each list stays short enough to act on.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily`
OPTIONS (description = 'Network cost per day x project x region / zone x egress class x SKU x resource (cost optimization pack); net cost = cost + credits except promotions')
AS
WITH c AS (
  SELECT
    usage_date,
    project_id,
    project_name,
    env_label,
    service_description,
    sku_id,
    sku_description,
    pricing_unit,
    resource_name,
    resource_global_name,
    COALESCE(region, REGEXP_EXTRACT(resource_global_name, r'/(?:regions|zones|locations)/([a-z]+-[a-z]+[0-9]+)')) AS region,
    COALESCE(zone, REGEXP_EXTRACT(resource_global_name, r'/(?:zones|locations)/([a-z]+-[a-z]+[0-9]+-[a-z])(?:/|$)')) AS zone,
    k8s_cluster,
    k8s_node_pool,
    usage_amount,
    gross_cost,
    net_cost,
    LOWER(IFNULL(sku_description, '')) AS d
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'networking'
),
k AS (
  SELECT
    c.*,
    -- egress_class: keep this CASE identical to file 05 (tvf_co_network_spike) [N1]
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
    -- network_tier: keep this CASE identical to file 05
    CASE
      WHEN egress_class NOT IN ('INTERNET', 'INGRESS') THEN NULL
      WHEN REGEXP_CONTAINS(d, r'\bstandard\b') THEN 'STANDARD'
      WHEN egress_class = 'INTERNET' OR REGEXP_CONTAINS(d, r'internet') THEN 'PREMIUM' END AS network_tier
  FROM k
)
SELECT
  usage_date,
  project_id,
  ANY_VALUE(project_name) AS project_name,
  ANY_VALUE(env_label) AS env_label,
  service_description AS billing_service,
  region,
  zone,
  egress_class,
  network_tier,
  sku_id,
  sku_description,
  pricing_unit,
  REGEXP_EXTRACT(resource_global_name, r'/([A-Za-z]+)/[^/]+$') AS resource_kind,
  resource_name,
  resource_global_name,
  k8s_cluster,
  k8s_node_pool,
  SUM(usage_amount) AS usage_amount,
  SUM(CASE pricing_unit WHEN 'gibibyte' THEN usage_amount WHEN 'tebibyte' THEN usage_amount * 1024 END) AS usage_gib,
  SUM(gross_cost) AS gross_cost,
  SUM(net_cost) AS net_cost
FROM t
GROUP BY usage_date, project_id, billing_service, region, zone, egress_class, network_tier, sku_id, sku_description,
         pricing_unit, resource_kind, resource_name, resource_global_name, k8s_cluster, k8s_node_pool;

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_recommendations`
OPTIONS (description = 'Network recommendations from billing data, last 30 days (cost optimization pack, 32-column recommendations shape)')
AS
WITH settings AS (   -- [REVIEW REQUIRED - N10] generic defaults; amounts are net, in the billing currency
  SELECT
    100.0 AS inter_zone_min_monthly,       -- INTER_ZONE_HOTSPOT: a project's inter-zone transfer, net per month
    100.0 AS inter_region_min_monthly,     -- INTER_REGION_HOTSPOT: a project's inter-region transfer (not Cloud Storage), net per month
    100.0 AS internet_min_monthly,         -- INTERNET_EGRESS_TOP_TALKERS: a resource's internet egress, net per month
    10 AS internet_top_n,                  -- INTERNET_EGRESS_TOP_TALKERS: most resources listed per project
    50.0 AS nat_min_monthly,               -- NAT_DATA_PROCESSING: Cloud NAT data processing per project x region (x gateway), net per month
    50.0 AS storage_network_min_monthly,   -- STORAGE_NETWORK: a bucket's replication + multi-region + cross-region transfer, net per month
    1.0 AS idle_ip_min_monthly,            -- IDLE_IP_ADDRESS: an address's unused-IP charges, net per month
    0.9 AS idle_ip_min_share,              -- IDLE_IP_ADDRESS: unused share of a typical day's 24 hours needed for COST (else HYGIENE)
    2.0 AS spike_min_ratio,                -- NETWORK_COST_SPIKE: last 7 days' average day / median day of the 21 days before
    5.0 AS spike_min_increase_per_day,     -- NETWORK_COST_SPIKE: and at least this much more per day, net
    100.0 AS hybrid_min_monthly            -- HYBRID_LINKS: Interconnect / VPN fixed charges per project x region, net per month
),
nd AS (    -- every day the base view keeps (35), with a display name and a type per resource
  SELECT
    *,
    COALESCE(resource_name, REGEXP_EXTRACT(resource_global_name, r'[^/]+$'), '(no resource name)') AS res_name,
    CASE resource_kind
      WHEN 'instances' THEN 'gce_instance'
      WHEN 'buckets' THEN 'gcs_bucket'
      WHEN 'addresses' THEN 'address'
      WHEN 'forwardingRules' THEN 'forwarding_rule'
      WHEN 'clusters' THEN 'gke_cluster'
      ELSE IFNULL(resource_kind, 'unnamed') END AS res_type
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily`
  WHERE project_id IS NOT NULL
),
n AS (     -- the 30-day window
  SELECT * FROM nd WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
),
days AS (
  SELECT COUNT(DISTINCT usage_date) AS n_days, MAX(usage_date) AS last_ds FROM n
),

-- INTER_ZONE_HOTSPOT -------------------------------------------------------------------
iz_proj AS (
  SELECT
    project_id,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month,
    SAFE_DIVIDE(SUM(net_cost), SUM(usage_gib)) AS net_per_gib,
    COUNT(DISTINCT res_name) AS resources,
    ARRAY_TO_STRING(ARRAY_AGG(DISTINCT IFNULL(zone, region) IGNORE NULLS ORDER BY IFNULL(zone, region) LIMIT 6), ', ') AS zones
  FROM n CROSS JOIN days AS d
  WHERE egress_class = 'INTER_ZONE'
  GROUP BY project_id
),
iz_res AS (
  SELECT
    project_id, res_name, ANY_VALUE(k8s_cluster) AS k8s_cluster,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month
  FROM n CROSS JOIN days AS d
  WHERE egress_class = 'INTER_ZONE'
  GROUP BY project_id, res_name
),
iz_top AS (
  SELECT
    project_id,
    STRING_AGG(FORMAT('%s%s (%.0f GiB, %.2f/month)', res_name, IF(k8s_cluster IS NULL, '', CONCAT(' [GKE ', k8s_cluster, ']')),
                      IFNULL(gib_month, 0), monthly_net), '; ' ORDER BY monthly_net DESC LIMIT 3) AS top_resources
  FROM iz_res
  GROUP BY project_id
),
r_inter_zone AS (
  SELECT
    p.project_id,
    CAST(NULL AS STRING) AS location,
    'project' AS resource_type,
    CAST(NULL AS STRING) AS parent_id,
    p.project_id AS resource_id,
    p.project_id AS resource_label,
    'INTER_ZONE_HOTSPOT' AS rule,
    'REVIEW' AS category,
    CAST(p.gib_month AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB inter-zone per month' AS unit,
    FORMAT('%.0f GiB/month across zones (%s) from %d resource%s, %.2f per month', IFNULL(p.gib_month, 0), IFNULL(p.zones, '?'),
           p.resources, IF(p.resources = 1, '', 's'), p.monthly_net) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    p.monthly_net AS current_monthly_cost,
    p.net_per_gib AS unit_price,
    'net inter-zone price per GiB, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    FORMAT('Inter-zone data transfer costs %.2f per month. Top: %s. Keep chatty services in the same zone (GKE topology-aware routing, zonal node pools, same-zone read replicas or caches); traffic between zones of regional resources is expected.',
           p.monthly_net, IFNULL(t.top_resources, 'n/a')) AS details
  FROM iz_proj AS p
  CROSS JOIN settings AS s
  LEFT JOIN iz_top AS t ON t.project_id = p.project_id
  WHERE p.monthly_net >= s.inter_zone_min_monthly AND p.monthly_net > 0
),

-- INTER_REGION_HOTSPOT (Cloud Storage's inter-region transfer is in STORAGE_NETWORK) ----------------
ir AS (
  SELECT
    n.*,
    CONCAT(COALESCE(REGEXP_EXTRACT(sku_description, r'(?i)\bfrom (.+ to .+)$'),
                    REGEXP_EXTRACT(sku_description, r'(?i)\bbetween (.+ and .+)$'),
                    REGEXP_EXTRACT(sku_description, r'(?i)\b(within .+)$'),
                    REGEXP_EXTRACT(sku_description, r' - (.+)$'),
                    sku_description),
           IF(region IS NULL, '', CONCAT(' [', region, ']'))) AS route
  FROM n
  WHERE egress_class = 'INTER_REGION' AND billing_service != 'Cloud Storage'
),
ir_proj AS (
  SELECT
    project_id,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month,
    SAFE_DIVIDE(SUM(net_cost), SUM(usage_gib)) AS net_per_gib,
    COUNT(DISTINCT res_name) AS resources,
    ARRAY_TO_STRING(ARRAY_AGG(DISTINCT region IGNORE NULLS ORDER BY region LIMIT 6), ', ') AS regions,
    LOGICAL_OR(billing_service = 'BigQuery') AS has_bigquery
  FROM ir CROSS JOIN days AS d
  GROUP BY project_id
),
ir_res AS (
  SELECT
    project_id, res_name, ANY_VALUE(k8s_cluster) AS k8s_cluster,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month
  FROM ir CROSS JOIN days AS d
  GROUP BY project_id, res_name
),
ir_route AS (
  SELECT
    project_id, route,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month
  FROM ir CROSS JOIN days AS d
  GROUP BY project_id, route
),
ir_top AS (
  SELECT
    r.project_id,
    r.top_resources,
    o.top_routes
  FROM (
    SELECT project_id,
           STRING_AGG(FORMAT('%s%s (%.0f GiB, %.2f/month)', res_name, IF(k8s_cluster IS NULL, '', CONCAT(' [GKE ', k8s_cluster, ']')),
                             IFNULL(gib_month, 0), monthly_net), '; ' ORDER BY monthly_net DESC LIMIT 3) AS top_resources
    FROM ir_res GROUP BY project_id
  ) AS r
  LEFT JOIN (
    SELECT project_id,
           STRING_AGG(FORMAT('%s (%.0f GiB, %.2f/month)', route, IFNULL(gib_month, 0), monthly_net), '; ' ORDER BY monthly_net DESC LIMIT 3) AS top_routes
    FROM ir_route GROUP BY project_id
  ) AS o ON o.project_id = r.project_id
),
r_inter_region AS (
  SELECT
    p.project_id,
    CAST(NULL AS STRING) AS location,
    'project' AS resource_type,
    CAST(NULL AS STRING) AS parent_id,
    p.project_id AS resource_id,
    p.project_id AS resource_label,
    'INTER_REGION_HOTSPOT' AS rule,
    'REVIEW' AS category,
    CAST(p.gib_month AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB inter-region per month' AS unit,
    FORMAT('%.0f GiB/month between regions (from %s) by %d resource%s, %.2f per month', IFNULL(p.gib_month, 0), IFNULL(p.regions, '?'),
           p.resources, IF(p.resources = 1, '', 's'), p.monthly_net) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    p.monthly_net AS current_monthly_cost,
    p.net_per_gib AS unit_price,
    'net inter-region price per GiB, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    CONCAT(
      FORMAT('Inter-region data transfer costs %.2f per month. Top resources: %s. Top routes: %s. Keep services that exchange a lot of data in one region, or replicate once and read locally; check cross-region replicas, backups and snapshot copies, and clients that read from another region.',
             p.monthly_net, IFNULL(t.top_resources, 'n/a'), IFNULL(t.top_routes, 'n/a')),
      IF(p.has_bigquery, ' BigQuery SKUs are part of it (cross-region dataset replication, copies or global queries): file 05 query A lists the jobs and users behind them.', '')) AS details
  FROM ir_proj AS p
  CROSS JOIN settings AS s
  LEFT JOIN ir_top AS t ON t.project_id = p.project_id
  WHERE p.monthly_net >= s.inter_region_min_monthly AND p.monthly_net > 0
),

-- INTERNET_EGRESS_TOP_TALKERS ------------------------------------------------------------
ie AS (
  SELECT
    project_id,
    res_name,
    ANY_VALUE(res_type) AS res_type,
    ANY_VALUE(resource_global_name) AS resource_global_name,
    ANY_VALUE(IFNULL(zone, region)) AS location,
    ANY_VALUE(k8s_cluster) AS k8s_cluster,
    STRING_AGG(DISTINCT billing_service, ', ') AS billing_services,
    LOGICAL_OR(billing_service = 'Compute Engine') AS from_compute,
    LOGICAL_OR(billing_service = 'Cloud Storage') AS from_storage,
    LOGICAL_OR(billing_service = 'BigQuery') AS from_bigquery,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month,
    SUM(IF(network_tier = 'PREMIUM', usage_gib, 0)) * 30.4 / ANY_VALUE(d.n_days) AS premium_gib_month,
    -- the Premium part a VM could move to Standard Tier (Cloud Storage and BigQuery egress can't)
    SUM(IF(network_tier = 'PREMIUM' AND billing_service = 'Compute Engine', usage_gib, 0)) * 30.4 / ANY_VALUE(d.n_days) AS vm_premium_gib_month,
    SAFE_DIVIDE(SUM(net_cost), SUM(usage_gib)) AS net_per_gib
  FROM n CROSS JOIN days AS d
  WHERE egress_class = 'INTERNET'
  GROUP BY project_id, res_name
),
ie_ranked AS (
  SELECT *, ROW_NUMBER() OVER (PARTITION BY project_id ORDER BY monthly_net DESC) AS rank_in_project
  FROM ie
),
r_internet AS (
  SELECT
    e.project_id,
    e.location,
    e.res_type AS resource_type,
    e.project_id AS parent_id,
    IFNULL(e.resource_global_name, CONCAT(e.project_id, '/', e.res_name)) AS resource_id,
    e.res_name AS resource_label,
    'INTERNET_EGRESS_TOP_TALKERS' AS rule,
    'REVIEW' AS category,
    CAST(e.gib_month AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB to the internet per month' AS unit,
    FORMAT('#%d in the project: %.0f GiB/month to the internet (%.0f GiB on Premium Tier), %.2f per month', e.rank_in_project,
           IFNULL(e.gib_month, 0), IFNULL(e.premium_gib_month, 0), e.monthly_net) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    e.monthly_net AS current_monthly_cost,
    e.net_per_gib AS unit_price,
    'net internet egress price per GiB, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    CONCAT(
      FORMAT('%s%s sends %.0f GiB/month to the internet (%.2f per month; %s).', e.res_name,
             IF(e.k8s_cluster IS NULL, '', CONCAT(' (GKE ', e.k8s_cluster, ')')), IFNULL(e.gib_month, 0), e.monthly_net, e.billing_services),
      IF(e.res_name = '(no resource name)', ' Billing names no resource for this traffic; see vw_co_networking_daily by SKU and region.', ''),
      IF(e.from_compute AND e.vm_premium_gib_month > 0,
         FORMAT(' %.0f GiB/month leave VMs on Premium Tier: for traffic that is not latency-sensitive (bulk downloads, backups, partner feeds), Standard Tier costs less per GiB. It is set per external IP address or forwarding rule, and does not support Cloud CDN or global load balancing.', e.vm_premium_gib_month),
         ''),
      CASE
        WHEN e.from_storage THEN ' Bucket downloads: serve cacheable objects through Cloud CDN or Media CDN, and check who downloads them (file 05; Cloud Storage usage or Data Access logs).'
        WHEN e.from_bigquery THEN ' BigQuery egress: data read out of BigQuery by clients outside Google Cloud (BI tools, exports, API reads of results). Run those clients in Google Cloud in the same region, or export once to Cloud Storage; file 05 query A lists the users and jobs.'
        ELSE ' If the content is cacheable (images, packages, static files), Cloud CDN serves repeat requests from cache at CDN rates.' END) AS details
  FROM ie_ranked AS e
  CROSS JOIN settings AS s
  WHERE e.rank_in_project <= s.internet_top_n
    AND e.monthly_net >= s.internet_min_monthly AND e.monthly_net > 0
),

-- NAT_DATA_PROCESSING --------------------------------------------------------------------
nat_proc AS (
  SELECT
    project_id,
    region,
    IFNULL(region, '') AS region_key,
    res_name AS gateway,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month,
    SAFE_DIVIDE(SUM(net_cost), SUM(usage_gib)) AS net_per_gib
  FROM n CROSS JOIN days AS d
  WHERE egress_class = 'NAT' AND REGEXP_CONTAINS(LOWER(sku_description), r'data processing')
  GROUP BY project_id, region, res_name
),
nat_all AS (   -- every Cloud NAT charge (processing, gateway uptime, NAT IP addresses) per project x region
  SELECT project_id, IFNULL(region, '') AS region_key, SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net
  FROM n CROSS JOIN days AS d
  WHERE egress_class = 'NAT'
  GROUP BY project_id, region_key
),
google_gib AS ( -- GiB the project's VMs sent to Google services, per region
  SELECT project_id, IFNULL(region, '') AS region_key, SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month
  FROM n CROSS JOIN days AS d
  WHERE egress_class = 'GOOGLE_SERVICES' AND billing_service = 'Compute Engine'
  GROUP BY project_id, region_key
),
r_nat AS (
  SELECT
    p.project_id,
    p.region AS location,
    'nat_gateway' AS resource_type,
    p.project_id AS parent_id,
    CONCAT(p.project_id, '/', IFNULL(p.region, '-'), '/nat/', IF(p.gateway = '(no resource name)', 'unnamed', p.gateway)) AS resource_id,
    IF(p.gateway = '(no resource name)', CONCAT('Cloud NAT in ', IFNULL(p.region, '(no region)')), p.gateway) AS resource_label,
    'NAT_DATA_PROCESSING' AS rule,
    'REVIEW' AS category,
    CAST(p.gib_month AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB processed by Cloud NAT per month' AS unit,
    FORMAT('%.0f GiB/month through Cloud NAT, %.2f per month for processing (%.2f with gateway and NAT IP charges); %.0f GiB/month to Google services from this project and region',
           IFNULL(p.gib_month, 0), p.monthly_net, IFNULL(a.monthly_net, p.monthly_net), IFNULL(g.gib_month, 0)) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    p.monthly_net AS current_monthly_cost,
    p.net_per_gib AS unit_price,
    'net Cloud NAT data processing price per GiB, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    FORMAT('Cloud NAT processes %.0f GiB/month here (%.2f per month). VMs of this project in this region sent %.0f GiB/month to Google services: with Private Google Access on their subnets, traffic to Google APIs (Cloud Storage, BigQuery, Artifact Registry, ...) skips NAT. Reach other Google Cloud services through internal paths (Private Service Connect, VPC peering, internal load balancers) rather than their public IP addresses, and pull container images from Artifact Registry rather than public registries.',
           IFNULL(p.gib_month, 0), p.monthly_net, IFNULL(g.gib_month, 0)) AS details
  FROM nat_proc AS p
  CROSS JOIN settings AS s
  LEFT JOIN nat_all AS a ON a.project_id = p.project_id AND a.region_key = p.region_key
  LEFT JOIN google_gib AS g ON g.project_id = p.project_id AND g.region_key = p.region_key
  WHERE p.monthly_net >= s.nat_min_monthly AND p.monthly_net > 0
),

-- STORAGE_NETWORK ------------------------------------------------------------------------
sn AS (
  SELECT
    project_id,
    res_name AS bucket,
    ANY_VALUE(resource_global_name) AS resource_global_name,
    ANY_VALUE(region) AS region,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS monthly_net,
    SUM(usage_gib) * 30.4 / ANY_VALUE(d.n_days) AS gib_month,
    SAFE_DIVIDE(SUM(net_cost), SUM(usage_gib)) AS net_per_gib,
    SUM(IF(egress_class = 'STORAGE_REPLICATION', net_cost, 0)) * 30.4 / ANY_VALUE(d.n_days) AS repl_monthly,
    SUM(IF(egress_class = 'STORAGE_REPLICATION', usage_gib, 0)) * 30.4 / ANY_VALUE(d.n_days) AS repl_gib,
    SUM(IF(egress_class = 'STORAGE_MULTI_REGION', net_cost, 0)) * 30.4 / ANY_VALUE(d.n_days) AS mr_monthly,
    SUM(IF(egress_class = 'STORAGE_MULTI_REGION', usage_gib, 0)) * 30.4 / ANY_VALUE(d.n_days) AS mr_gib,
    SUM(IF(egress_class = 'INTER_REGION', net_cost, 0)) * 30.4 / ANY_VALUE(d.n_days) AS xr_monthly,
    SUM(IF(egress_class = 'INTER_REGION', usage_gib, 0)) * 30.4 / ANY_VALUE(d.n_days) AS xr_gib,
    STRING_AGG(DISTINCT IF(egress_class = 'INTER_REGION',
                           COALESCE(REGEXP_EXTRACT(sku_description, r'(?i)\bbetween (.+ and .+)$'),
                                    REGEXP_EXTRACT(sku_description, r'(?i)\b(within .+)$'), sku_description), NULL), '; ') AS xr_routes
  FROM n CROSS JOIN days AS d
  WHERE billing_service = 'Cloud Storage'
    AND egress_class IN ('STORAGE_REPLICATION', 'STORAGE_MULTI_REGION', 'INTER_REGION')
  GROUP BY project_id, res_name
),
r_storage AS (
  SELECT
    b.project_id,
    b.region AS location,
    'gcs_bucket' AS resource_type,
    b.project_id AS parent_id,
    IFNULL(b.resource_global_name, CONCAT(b.project_id, '/', b.bucket)) AS resource_id,
    b.bucket AS resource_label,
    'STORAGE_NETWORK' AS rule,
    'REVIEW' AS category,
    CAST(b.gib_month AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB replicated or moved between locations per month' AS unit,
    FORMAT('%.2f per month: replication %.2f (%.0f GiB), multi-region %.2f (%.0f GiB), cross-region %.2f (%.0f GiB)', b.monthly_net,
           b.repl_monthly, IFNULL(b.repl_gib, 0), b.mr_monthly, IFNULL(b.mr_gib, 0), b.xr_monthly, IFNULL(b.xr_gib, 0)) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    b.monthly_net AS current_monthly_cost,
    b.net_per_gib AS unit_price,
    'net Cloud Storage transfer price per GiB, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    CONCAT(
      FORMAT('Bucket %s: %.2f per month of replication and transfer charges.', b.bucket, b.monthly_net),
      IF(b.repl_monthly > 0,
         FORMAT(' Replication %.2f/month: writes to a dual- or multi-region bucket are copied to its other region; keep dual-region or turbo replication only where the recovery objective needs it.', b.repl_monthly), ''),
      IF(b.mr_monthly > 0,
         FORMAT(' Multi-region transfer %.2f/month: data moved between this multi-region bucket and services in one region (VMs, GKE, Dataflow, BigQuery loads); a regional bucket in the region of the readers, or Anywhere Cache, avoids it.', b.mr_monthly), ''),
      IF(b.xr_monthly > 0,
         FORMAT(' Cross-region transfer %.2f/month (%s): reads or copies from another region; move the bucket or the workload, or cache what is read repeatedly.', b.xr_monthly, IFNULL(b.xr_routes, '?')), '')) AS details
  FROM sn AS b
  CROSS JOIN settings AS s
  WHERE b.monthly_net >= s.storage_network_min_monthly AND b.monthly_net > 0
),

-- IDLE_IP_ADDRESS ------------------------------------------------------------------------
-- [REVIEW REQUIRED - N5] 'Static Ip Charge' = reserved, not attached; confirm with gcloud before releasing.
ip_day AS (    -- hours billed as an unused static IP, per address and day
  SELECT
    project_id, res_name, usage_date,
    ANY_VALUE(resource_global_name) AS resource_global_name,
    ANY_VALUE(region) AS region,
    SUM(usage_amount) AS hours,
    SUM(net_cost) AS net
  FROM n
  WHERE egress_class = 'IP_ADDRESS' AND STARTS_WITH(LOWER(sku_description), 'static ip charge')
  GROUP BY project_id, res_name, usage_date
),
ip_span AS (
  SELECT project_id, res_name, MIN(usage_date) AS first_day, MAX(usage_date) AS last_day, COUNT(*) AS days_billed
  FROM ip_day
  GROUP BY project_id, res_name
),
ip AS (
  SELECT
    x.project_id,
    x.res_name,
    ANY_VALUE(x.resource_global_name) AS resource_global_name,
    ANY_VALUE(x.region) AS region,
    ANY_VALUE(p.first_day) AS first_day,
    ANY_VALUE(p.last_day) AS last_day,
    ANY_VALUE(p.days_billed) AS days_billed,
    IFNULL(SUM(x.hours), 0) AS unused_hours,
    SUM(x.net) * 30.4 / ANY_VALUE(p.days_billed) AS monthly_net,
    SAFE_DIVIDE(SUM(x.net), SUM(x.hours)) AS net_per_hour,
    -- median hours of the full days: not the first day (reserved mid-day) and not the newest, still-loading day
    APPROX_QUANTILES(IF(x.usage_date > p.first_day AND x.usage_date < d.last_ds, x.hours, NULL), 2 IGNORE NULLS)[SAFE_OFFSET(1)] AS typical_day_hours,
    ANY_VALUE(d.last_ds) AS last_ds
  FROM ip_day AS x
  JOIN ip_span AS p ON p.project_id = x.project_id AND p.res_name = x.res_name
  CROSS JOIN days AS d
  GROUP BY x.project_id, x.res_name
),
r_idle_ip AS (
  SELECT
    i.project_id,
    i.region AS location,
    'address' AS resource_type,
    i.project_id AS parent_id,
    IFNULL(i.resource_global_name, CONCAT(i.project_id, '/', i.res_name)) AS resource_id,
    i.res_name AS resource_label,
    'IDLE_IP_ADDRESS' AS rule,
    IF(c.idle, 'COST', 'HYGIENE') AS category,
    CAST(IFNULL(i.typical_day_hours, i.unused_hours / i.days_billed) AS FLOAT64) AS current_value,
    IF(c.idle, 0.0, CAST(NULL AS FLOAT64)) AS recommended_value,
    'hours per day billed as an unused static IP' AS unit,
    FORMAT('Billed as unused for %.0f hours on %d days (%t to %t), typically %.0f h a day; %.2f per month', i.unused_hours, i.days_billed,
           i.first_day, i.last_day, IFNULL(i.typical_day_hours, i.unused_hours / i.days_billed), i.monthly_net) AS utilization_summary,
    IF(c.idle, i.monthly_net, CAST(NULL AS FLOAT64)) AS est_monthly_savings,
    i.monthly_net AS current_monthly_cost,
    i.net_per_hour AS unit_price,
    'net unused static IP price per hour, billing export' AS price_basis,
    CAST(ROUND(i.unused_hours) AS INT64) AS hours_observed,
    IF(c.idle,
       FORMAT('Static external IP %s has been reserved but not attached to a resource since %t, billed at the unused rate (%.2f per month). Release it if nothing needs it (check partner allow-lists and DNS records first): gcloud compute addresses delete %s %s',
              i.res_name, i.first_day, i.monthly_net, i.res_name, IF(i.region IS NULL, '--global', CONCAT('--region=', i.region))),
       FORMAT('Static external IP %s was billed as unused on %d of the %d days from %t to %t (%.0f hours): it is attached only part of the time. If the resource using it is often deleted and recreated, attach the address in the same step, or use an ephemeral IP if a fixed address is not needed.',
              i.res_name, i.days_billed, DATE_DIFF(i.last_day, i.first_day, DAY) + 1, i.first_day, i.last_day, i.unused_hours)) AS details
  FROM ip AS i
  CROSS JOIN settings AS s
  CROSS JOIN UNNEST([STRUCT(
    i.days_billed = DATE_DIFF(i.last_day, i.first_day, DAY) + 1
      AND (i.typical_day_hours IS NULL OR i.typical_day_hours >= s.idle_ip_min_share * 24) AS idle)]) AS c
  WHERE i.monthly_net >= s.idle_ip_min_monthly AND i.monthly_net > 0
    AND i.last_day >= DATE_SUB(i.last_ds, INTERVAL 1 DAY)
),

-- NETWORK_COST_SPIKE ---------------------------------------------------------------------
sp_anchor AS (   -- the last complete day: the day before the newest usage date
  SELECT DATE_SUB(MAX(usage_date), INTERVAL 1 DAY) AS anchor FROM nd
),
sp_day AS (
  SELECT x.project_id, x.egress_class, x.usage_date, SUM(x.net_cost) AS net
  FROM nd AS x
  CROSS JOIN sp_anchor AS a
  WHERE x.usage_date BETWEEN DATE_SUB(a.anchor, INTERVAL 27 DAY) AND a.anchor
  GROUP BY x.project_id, x.egress_class, x.usage_date
),
sp_grid AS (     -- 28 days per project x class; a day without cost counts as 0
  SELECT
    k.project_id, k.egress_class, day,
    IFNULL(x.net, 0) AS net,
    day > DATE_SUB(a.anchor, INTERVAL 7 DAY) AS recent
  FROM (SELECT DISTINCT project_id, egress_class FROM sp_day) AS k
  CROSS JOIN sp_anchor AS a
  CROSS JOIN UNNEST(GENERATE_DATE_ARRAY(DATE_SUB(a.anchor, INTERVAL 27 DAY), a.anchor)) AS day
  LEFT JOIN sp_day AS x ON x.project_id = k.project_id AND x.egress_class = k.egress_class AND x.usage_date = day
),
sp AS (
  SELECT
    project_id,
    egress_class,
    AVG(IF(recent, net, NULL)) AS recent_avg,
    ANY_VALUE(base_median) AS base_median,
    ARRAY_AGG(IF(recent, STRUCT(day, net), NULL) IGNORE NULLS ORDER BY net DESC LIMIT 1)[OFFSET(0)] AS peak
  FROM (
    SELECT *, PERCENTILE_CONT(IF(recent, NULL, net), 0.5) OVER (PARTITION BY project_id, egress_class) AS base_median
    FROM sp_grid
  )
  GROUP BY project_id, egress_class
),
sp_res AS (      -- which resources grew: last 7 days' average day minus the 21 days' average day
  SELECT
    x.project_id, x.egress_class, x.res_name,
    SUM(IF(x.usage_date > DATE_SUB(a.anchor, INTERVAL 7 DAY), x.net_cost, 0)) / 7
      - SUM(IF(x.usage_date <= DATE_SUB(a.anchor, INTERVAL 7 DAY), x.net_cost, 0)) / 21 AS increase_per_day
  FROM nd AS x
  CROSS JOIN sp_anchor AS a
  WHERE x.usage_date BETWEEN DATE_SUB(a.anchor, INTERVAL 27 DAY) AND a.anchor
  GROUP BY x.project_id, x.egress_class, x.res_name
),
sp_top AS (
  SELECT project_id, egress_class,
         STRING_AGG(FORMAT('%s (+%.2f/day)', res_name, increase_per_day), '; ' ORDER BY increase_per_day DESC LIMIT 3) AS top_increases
  FROM sp_res
  WHERE increase_per_day > 0
  GROUP BY project_id, egress_class
),
sp_bq AS (       -- BigQuery SKUs in the class in the last 7 days: point to file 05's jobs query
  SELECT DISTINCT x.project_id, x.egress_class
  FROM nd AS x
  CROSS JOIN sp_anchor AS a
  WHERE x.billing_service = 'BigQuery' AND x.net_cost > 0
    AND x.usage_date BETWEEN DATE_SUB(a.anchor, INTERVAL 6 DAY) AND a.anchor
),
r_spike AS (
  SELECT
    p.project_id,
    CAST(NULL AS STRING) AS location,
    'project_egress_class' AS resource_type,
    p.project_id AS parent_id,
    CONCAT(p.project_id, '/', p.egress_class) AS resource_id,
    p.egress_class AS resource_label,
    'NETWORK_COST_SPIKE' AS rule,
    'REVIEW' AS category,
    CAST(p.recent_avg AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'net cost per day, last 7 complete days' AS unit,
    FORMAT('%.2f/day in the 7 days to %t vs a median of %.2f/day in the 21 days before (%s); peak %.2f on %t', p.recent_avg, a.anchor,
           p.base_median, IF(p.base_median > 0, FORMAT('x%.1f', p.recent_avg / p.base_median), 'new'), p.peak.net, p.peak.day) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    p.recent_avg * 30.4 AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'net cost per day, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    CONCAT(
      FORMAT('%s cost rose to %.2f/day (median before: %.2f/day). Largest increases: %s. ',
             p.egress_class, p.recent_avg, p.base_median, IFNULL(t.top_increases, 'n/a')),
      IF(q.project_id IS NULL, '', 'BigQuery SKUs are part of it: file 05 query A lists the jobs and users behind them. '),
      FORMAT("Hours, SKUs and resources (file 05): SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.tvf_co_network_spike`('%s', TIMESTAMP('%t', '{{TIME_ZONE}}'), TIMESTAMP('%t', '{{TIME_ZONE}}'), '%s') ORDER BY rank_in_window LIMIT 50",
             p.project_id, DATE_SUB(a.anchor, INTERVAL 6 DAY), DATE_ADD(a.anchor, INTERVAL 1 DAY), p.egress_class)) AS details
  FROM sp AS p
  CROSS JOIN sp_anchor AS a
  CROSS JOIN settings AS s
  LEFT JOIN sp_top AS t ON t.project_id = p.project_id AND t.egress_class = p.egress_class
  LEFT JOIN sp_bq AS q ON q.project_id = p.project_id AND q.egress_class = p.egress_class
  WHERE p.recent_avg - p.base_median >= s.spike_min_increase_per_day AND p.recent_avg > p.base_median
    AND (p.base_median <= 0 OR p.recent_avg / p.base_median >= s.spike_min_ratio)
),

-- HYBRID_LINKS ---------------------------------------------------------------------------
-- [REVIEW REQUIRED - N6] Shared VPC: fixed charges sit in the host project, traffic in the projects that send it.
hy AS (
  SELECT
    n.*,
    IFNULL(region, '') AS region_key,
    COALESCE(SAFE_CAST(REGEXP_EXTRACT(LOWER(sku_description), r'(\d+)\s*gbps') AS FLOAT64),
             SAFE_CAST(REGEXP_EXTRACT(LOWER(sku_description), r'(\d+)\s*mbps') AS FLOAT64) / 1000) AS sku_gbps,
    REGEXP_CONTAINS(LOWER(sku_description), r'attachment') AS is_attachment
  FROM n
  WHERE egress_class = 'HYBRID'
    AND billing_service != 'BigQuery'   -- BigQuery cross-cloud transfer doesn't use the customer's links
),
hy_fixed AS (    -- ports, VLAN attachments, VPN tunnels, NCC spokes: charged by the hour, not by the GiB
  SELECT
    project_id,
    region,
    region_key,
    SUM(net_cost) * 30.4 / ANY_VALUE(d.n_days) AS fixed_monthly,
    COUNT(DISTINCT res_name) AS links
  FROM hy CROSS JOIN days AS d
  WHERE usage_gib IS NULL
  GROUP BY project_id, region, region_key
),
hy_region AS (   -- per region, plus '*' for all regions: capacity from SKU names, GiB sent over hybrid links (all projects)
  SELECT
    rk,
    SUM(IF(usage_gib IS NULL AND is_attachment, sku_gbps * usage_amount, NULL)) AS attachment_gbps_hours,
    SUM(IF(usage_gib IS NULL AND NOT is_attachment, sku_gbps * usage_amount, NULL)) AS port_gbps_hours,
    SUM(usage_gib) AS gib
  FROM hy
  CROSS JOIN UNNEST([region_key, '*']) AS rk
  GROUP BY rk
),
hy_calc AS (
  SELECT
    f.*,
    IFNULL(g.gib, 0) * 30.4 / d.n_days AS region_gib_month,
    COALESCE(g.attachment_gbps_hours, g.port_gbps_hours) AS gbps_hours,
    COALESCE(g.attachment_gbps_hours, g.port_gbps_hours) / (24 * d.n_days) AS avg_gbps,
    -- 1 Gbps for one hour carries 3600 x 10^9 / 8 bytes = 419.1 GiB
    SAFE_DIVIDE(IFNULL(g.gib, 0), COALESCE(g.attachment_gbps_hours, g.port_gbps_hours) * 419.0951585769653) AS capacity_used
  FROM hy_fixed AS f
  CROSS JOIN days AS d
  -- charges without a region (e.g. Dedicated Interconnect ports) are compared with all regions
  LEFT JOIN hy_region AS g ON g.rk = IF(f.region IS NULL, '*', f.region_key)
),
r_hybrid AS (
  SELECT
    h.project_id,
    h.region AS location,
    'hybrid_links' AS resource_type,
    h.project_id AS parent_id,
    CONCAT(h.project_id, '/', IFNULL(h.region, '-'), '/hybrid') AS resource_id,
    CONCAT('Interconnect / VPN in ', IFNULL(h.region, 'no region (compared with all regions)')) AS resource_label,
    'HYBRID_LINKS' AS rule,
    'REVIEW' AS category,
    CAST(h.region_gib_month AS FLOAT64) AS current_value,
    CAST(NULL AS FLOAT64) AS recommended_value,
    'GiB per month sent over Interconnect, VPN and peering (region or all regions, all projects)' AS unit,
    FORMAT('Fixed charges %.2f per month for %d link%s in this project; %s sent %.0f GiB/month over hybrid links%s',
           h.fixed_monthly, h.links, IF(h.links = 1, '', 's'), IF(h.region IS NULL, 'all regions', 'the region'), h.region_gib_month,
           IF(h.capacity_used IS NULL, '', FORMAT(', %.2f%% of %.1f Gbps of attachment or port capacity (one-way)', 100 * h.capacity_used, h.avg_gbps))) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    h.fixed_monthly AS current_monthly_cost,
    SAFE_DIVIDE(h.fixed_monthly, h.region_gib_month) AS unit_price,
    'fixed hybrid-link charges per GiB sent in the region, billing export' AS price_basis,
    CAST(NULL AS INT64) AS hours_observed,
    FORMAT('Interconnect ports, VLAN attachments and VPN tunnels cost %.2f per month here, and %s sent %.0f GiB/month over hybrid links (%s per GiB). With low use, consolidate VLAN attachments, choose smaller attachment capacities, or use Partner Interconnect or HA VPN for small volumes; keep the redundant pair (two edge availability domains) the SLA needs. Traffic is billed to the sending projects (often Shared VPC service projects), so the GiB cover all projects.',
           h.fixed_monthly, IF(h.region IS NULL, 'all regions', 'the region'), h.region_gib_month, IFNULL(FORMAT('%.4f', SAFE_DIVIDE(h.fixed_monthly, h.region_gib_month)), 'n/a')) AS details
  FROM hy_calc AS h
  CROSS JOIN settings AS s
  WHERE h.fixed_monthly >= s.hybrid_min_monthly AND h.fixed_monthly > 0
),

-- all rules ------------------------------------------------------------------------------
recs AS (
  SELECT * FROM r_inter_zone
  UNION ALL SELECT * FROM r_inter_region
  UNION ALL SELECT * FROM r_internet
  UNION ALL SELECT * FROM r_nat
  UNION ALL SELECT * FROM r_storage
  UNION ALL SELECT * FROM r_idle_ip
  UNION ALL SELECT * FROM r_spike
  UNION ALL SELECT * FROM r_hybrid
),
proj_env AS (
  SELECT project_id, ANY_VALUE(env_label) AS env_label FROM nd GROUP BY project_id
),
x AS (
  SELECT r.*, e.env_label
  FROM recs AS r
  LEFT JOIN proj_env AS e ON e.project_id = r.project_id
)
SELECT
  TIMESTAMP(DATE_ADD(d.last_ds, INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of,
  'networking' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(x.env_label, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  x.location,
  x.resource_type,
  x.parent_id,
  x.resource_id,
  x.resource_label,
  x.rule,
  x.category,
  x.current_value,
  x.recommended_value,
  x.unit,
  x.utilization_summary,
  ROUND(x.est_monthly_savings, 2) AS est_monthly_savings,
  ROUND(x.current_monthly_cost, 2) AS current_monthly_cost,
  ROUND(x.unit_price, 6) AS unit_price,
  x.price_basis,
  FALSE AS cud_covered,
  30 AS window_days,
  x.hours_observed,
  x.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM x
CROSS JOIN days AS d
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- ---------------------------------------------------------------------------------------
-- Read-only example queries (run each on its own)
-- ---------------------------------------------------------------------------------------

-- 1. Network spend by class, last 30 days: net cost, GiB, share of all network cost, projects, and the most
--    expensive SKU of each class. Large OTHER or OTHER_DATA_TRANSFER rows mean SKU names the CASE doesn't know [N1].
SELECT
  egress_class,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(usage_gib), 1) AS gib_30d,
  ROUND(100 * SAFE_DIVIDE(SUM(net_cost), SUM(SUM(net_cost)) OVER ()), 1) AS pct_of_network_cost,
  COUNT(DISTINCT project_id) AS projects,
  APPROX_TOP_SUM(sku_description, GREATEST(IFNULL(gross_cost, 0), 0), 1)[SAFE_OFFSET(0)].value AS top_sku
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY egress_class
ORDER BY net_cost_30d DESC;

-- 2. Network cost with no resource name, by SKU, last 30 days [N3]: the cost that can only be placed by project,
--    region and SKU.
SELECT
  billing_service,
  sku_description,
  egress_class,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(IF(resource_name IS NULL AND resource_global_name IS NULL, net_cost, 0)), 2) AS net_cost_without_resource,
  ROUND(100 * SAFE_DIVIDE(SUM(IF(resource_name IS NULL AND resource_global_name IS NULL, net_cost, 0)), SUM(net_cost)), 1) AS pct_without_resource,
  ROUND(100 * SAFE_DIVIDE(SUM(IF(resource_name IS NULL AND resource_global_name IS NULL, net_cost, 0)), SUM(SUM(net_cost)) OVER ()), 2) AS pct_of_all_network_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY billing_service, sku_description, egress_class
HAVING net_cost_30d > 0
ORDER BY net_cost_without_resource DESC
LIMIT 50;

-- 3. The network recommendations, largest first.
SELECT rule, category, project_id, resource_label, location, current_monthly_cost, est_monthly_savings, utilization_summary
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_networking_recommendations`
ORDER BY current_monthly_cost DESC
LIMIT 100;
