/* =====================================================================================
   06 - Compute Engine: cost by machine series, usage type and pricing model, and billing-based checks
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_compute_daily            Compute Engine outside GKE (co_resource_cost_daily, svc = 'compute'), one row
                                    per day x project x region / zone x resource x SKU, with:
                                      resource_kind   VM, DISK, SNAPSHOT, IMAGE, MACHINE_IMAGE, RESERVATION, OTHER,
                                                      NONE (no resource, e.g. commitment fees)
                                      usage_type      CORE, RAM, GPU, LOCAL_SSD, DISK, SNAPSHOT, IMAGE, LICENSE,
                                                      COMMITMENT_FEE, OTHER
                                      machine_family  series from the SKU for CORE / RAM / COMMITMENT_FEE rows: E2,
                                                      N1 (also N1 custom and f1 / g1 shared core), N2, N2D, C2 ("Compute
                                                      optimized"), C2D, C3, C3D, C4, C4A, N4, T2D, T2A, M3, A2, A3, G2,
                                                      ...; MEMORY_OPTIMIZED = M1 / M2; GPU_<model> for GPU rows [C1]
                                      pricing_model   ON_DEMAND, SPOT (spot / preemptible), SPEND_CUD (billed under a
                                                      spend-based CUD), SOLE_TENANCY, FREE_TIER, COMMITMENT_FEE
                                      storage_class   disks: STANDARD_PD, BALANCED_PD, SSD_PD, EXTREME_PD, HYPERDISK
                                                      (REGIONAL_ prefix for regional disks); snapshots: SNAPSHOT_STANDARD,
                                                      _ARCHIVE, _INSTANT, _RECYCLE_BIN, _TRANSFER
                                    plus vCPU-hours, RAM GiB-hours, gross / net cost, CUD and SUD credits, the share of
                                    the cost covered by CUDs and by SUDs.
     vw_co_compute_recommendations  Billing-only checks in the common 32-column shape (source = BILLING). Idle VMs,
                                    idle disks / IPs / images and machine-type changes are not repeated here: they
                                    come from Recommender (file 13, vw_co_recommender_recommendations).

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}

   Rules (last 30 days; monthly = window total x 30.4 / days with cost; thresholds in each view's settings CTE).
   All are REVIEW (no savings figure): billing shows cost, not utilization.
     OLD_GENERATION_VMS     Per project x region x series in old_families (N1, MEMORY_OPTIMIZED): core + RAM net cost
                            >= old_min_monthly (100) per month. Lists the top 3 VMs and the CUD / SUD shares [C2].
     LOW_CUD_COVERAGE       Per project x region x series: core + RAM usage left on demand (not Spot, not covered by
                            a CUD) >= cud_min_monthly (500) net per month, CUD coverage < cud_max_coverage (50%), and
                            usage on every day of the window but at most cud_max_missing_days (2). Shows the steady
                            baseline (10th-percentile day of vCPUs / GiB) and whether the account already has a
                            resource commitment for that series and region [C3].
     SPOT_CANDIDATES        Per project x region: at least spot_min_vms (10) on-demand VMs created and deleted inside
                            the window, each billed on at most spot_max_lifetime_days (3) days, costing
                            >= spot_min_monthly (200) per month. Short-lived VMs are typically batch, CI, autoscaled
                            workers or ephemeral clusters, the usual Spot candidates [C4].
     PREMIUM_LICENSES       Per project x license (SKU "Licensing Fee for ..."): net cost >= license_min_monthly
                            (100) per month (Windows Server, SQL Server, RHEL, SLES, ...). Lists the top 3 VMs.
     DISK_AND_SNAPSHOT_GROWTH  Per project, persistent disks and snapshots separately, net cost >= storage_min_monthly
                            (100) per month and either: the average daily cost of the last 7 complete days is
                            >= storage_min_growth (20%) above the first 7 days of the window; or (disks) SSD /
                            extreme PD is >= ssd_min_share (50%) of disk cost; or (snapshots) snapshots cost
                            >= snapshot_min_disk_ratio (1x) the project's disk cost. Lists the top 3 disks or snapshots.

   CAVEATS
     [C1] Series come from SKU descriptions (regular expressions). A new SKU name may land in OTHER. M1 and M2 share
          their SKU names ("Memory-optimized ..."), hence MEMORY_OPTIMIZED. GKE node VMs are in file 09 (svc = 'gke').
     [C2] No savings figure for OLD_GENERATION_VMS: at the same size, E2 lists about 31% below N1, but N1 already
          gets a sustained-use discount of up to 30% when it runs all month, and newer series price differently by
          region. The gain usually comes from needing fewer vCPUs on newer CPUs. Resource CUDs are per series: plan
          moves of CUD-covered VMs around the commitment term. [REVIEW REQUIRED - C2] add 'N2' or 'C2' to old_families
          to widen the check.
     [C3] CUD coverage = CUD credits (resource and legacy spend-based) / gross cost, plus usage billed under a
          spend-based CUD (new model, counted at its discounted cost, so coverage reads slightly low). Per project:
          with CUD sharing, a commitment bought in one project covers others, so check 07 - Commitments for the
          account view. Families x regions that have a commitment are also checked there (COVERAGE_GAP).
     [C4] SPOT_CANDIDATES only sees lifetimes, not whether a workload tolerates preemption; VM names reused by a
          batch system look long-lived and are missed. Spot prices change (60-91% below on-demand).
     [C5] The disk mix uses list-price ratios in the details (balanced PD about 40% below SSD PD, standard PD about
          75% below). Unattached disks come from Recommender (idle disk rows).
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily`
OPTIONS (description = 'Compute Engine outside GKE per day x project x region x resource x SKU: machine family, usage type, pricing model, CUD / SUD shares (cost optimization pack)')
AS
WITH c AS (
  SELECT *, LOWER(IFNULL(sku_description, '')) AS d
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'compute'
),
t AS (
  SELECT
    c.*,
    CASE
      WHEN STARTS_WITH(c.d, 'commitment') OR REGEXP_CONTAINS(c.d, r'committed use discount') THEN 'COMMITMENT_FEE'
      WHEN REGEXP_CONTAINS(c.d, r'licen[cs]') THEN 'LICENSE'
      WHEN REGEXP_CONTAINS(c.d, r'\bgpu\b|nvidia') THEN 'GPU'
      WHEN REGEXP_CONTAINS(c.d, r'local ssd|local storage') THEN 'LOCAL_SSD'
      WHEN REGEXP_CONTAINS(c.d, r'\b(core|cpu|vcpu)\b') THEN 'CORE'
      WHEN REGEXP_CONTAINS(c.d, r'\bram\b|memory') THEN 'RAM'
      WHEN REGEXP_CONTAINS(c.d, r'snapshot') THEN 'SNAPSHOT'
      WHEN REGEXP_CONTAINS(c.d, r'\bimage\b') THEN 'IMAGE'
      WHEN REGEXP_CONTAINS(c.d, r'\bpd\b|hyperdisk|disk|capacity|iops|throughput') THEN 'DISK'
      ELSE 'OTHER' END AS usage_type,
    CASE REGEXP_EXTRACT(c.resource_global_name, r'/([A-Za-z_]+)/[^/]+$')
      WHEN 'instances' THEN 'VM'
      WHEN 'disk' THEN 'DISK' WHEN 'disks' THEN 'DISK'
      WHEN 'snapshot' THEN 'SNAPSHOT' WHEN 'snapshots' THEN 'SNAPSHOT' WHEN 'recoverable_snapshot' THEN 'SNAPSHOT'
      WHEN 'image' THEN 'IMAGE' WHEN 'images' THEN 'IMAGE'
      WHEN 'machineImages' THEN 'MACHINE_IMAGE' WHEN 'machineImage' THEN 'MACHINE_IMAGE'
      WHEN 'reservations' THEN 'RESERVATION'
      ELSE IF(IFNULL(c.resource_global_name, '') = '', 'NONE', 'OTHER') END AS resource_kind
  FROM c
)
SELECT
  t.usage_date,
  t.project_id,
  t.project_name,
  t.env_label,
  t.region,
  t.zone,
  t.resource_kind,
  REGEXP_EXTRACT(COALESCE(NULLIF(t.resource_name, ''), t.resource_global_name), r'([^/]+)$') AS resource_name,
  t.resource_global_name,
  t.sku_id,
  t.sku_description,
  t.usage_type,
  CASE
    WHEN t.usage_type IN ('CORE', 'RAM', 'COMMITMENT_FEE') THEN COALESCE(
      REGEXP_EXTRACT(t.sku_description, r'^(?:Commitment v1: |Spot Preemptible |Preemptible )?([A-Z][0-9][A-Z]?)\b'),
      CASE
        WHEN REGEXP_CONTAINS(t.d, r'^(?:commitment v1: )?(?:cpu|ram) in ') THEN 'N1'                         -- N1 commitments
        WHEN REGEXP_CONTAINS(t.d, r'^(?:spot preemptible |preemptible )?custom (?:extended )?instance') THEN 'N1'  -- N1 custom
        WHEN REGEXP_CONTAINS(t.d, r'^(?:spot preemptible |preemptible )?(?:micro|small) instance') THEN 'N1'     -- f1 / g1
        WHEN REGEXP_CONTAINS(t.d, r'compute optimized') THEN 'C2'
        WHEN REGEXP_CONTAINS(t.d, r'memory-optimized|memory optimized') THEN 'MEMORY_OPTIMIZED'
      END,
      IF(t.usage_type = 'COMMITMENT_FEE', NULL, 'OTHER'))
    WHEN t.usage_type = 'GPU' THEN CONCAT('GPU_', UPPER(IFNULL(REGEXP_EXTRACT(t.d, r'nvidia (?:tesla )?([a-z0-9]+)'), 'OTHER')))
  END AS machine_family,
  CASE
    WHEN t.usage_type = 'COMMITMENT_FEE' THEN 'COMMITMENT_FEE'
    WHEN REGEXP_CONTAINS(t.d, r'spot|preemptible') THEN 'SPOT'
    WHEN REGEXP_CONTAINS(t.d, r'free tier') THEN 'FREE_TIER'
    WHEN REGEXP_CONTAINS(t.d, r'sole tenancy') THEN 'SOLE_TENANCY'
    WHEN t.spend_cud_usage THEN 'SPEND_CUD'
    ELSE 'ON_DEMAND' END AS pricing_model,
  CASE
    WHEN t.usage_type = 'DISK' THEN CONCAT(IF(STARTS_WITH(t.d, 'regional'), 'REGIONAL_', ''),
      CASE WHEN REGEXP_CONTAINS(t.d, r'hyperdisk') THEN 'HYPERDISK'
           WHEN REGEXP_CONTAINS(t.d, r'extreme') THEN 'EXTREME_PD'
           WHEN REGEXP_CONTAINS(t.d, r'ssd') THEN 'SSD_PD'
           WHEN REGEXP_CONTAINS(t.d, r'balanced') THEN 'BALANCED_PD'
           WHEN REGEXP_CONTAINS(t.d, r'storage pd|standard') THEN 'STANDARD_PD'
           ELSE 'OTHER_DISK' END)
    WHEN t.usage_type = 'SNAPSHOT' THEN
      CASE WHEN REGEXP_CONTAINS(t.d, r'recycle bin') THEN 'SNAPSHOT_RECYCLE_BIN'
           WHEN REGEXP_CONTAINS(t.d, r'archive') THEN 'SNAPSHOT_ARCHIVE'
           WHEN REGEXP_CONTAINS(t.d, r'instant') THEN 'SNAPSHOT_INSTANT'
           WHEN REGEXP_CONTAINS(t.d, r'upload|transfer|egress') THEN 'SNAPSHOT_TRANSFER'
           ELSE 'SNAPSHOT_STANDARD' END
  END AS storage_class,
  t.pricing_unit,
  t.usage_amount,
  IF(t.usage_type = 'CORE', t.usage_amount, NULL) AS vcpu_hours,
  IF(t.usage_type = 'RAM', t.usage_amount, NULL) AS ram_gib_hours,
  t.gross_cost,
  t.net_cost,
  t.cud_credits,
  t.sud_credits,
  t.net_cost - t.gross_cost - t.cud_credits - t.sud_credits AS other_credits,
  -- Share of the usage covered by a CUD: resource / legacy spend-based credits, or billed under a spend-based CUD
  IF(t.usage_type = 'COMMITMENT_FEE' OR t.gross_cost <= 0, NULL,
     IF(t.spend_cud_usage, 1, LEAST(1, (0 - t.cud_credits) / t.gross_cost))) AS cud_covered_share,
  IF(t.gross_cost <= 0, NULL, (0 - t.sud_credits) / t.gross_cost) AS sud_share,
  t.spend_cud_usage
FROM t;

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_recommendations`
OPTIONS (description = 'Compute Engine billing-based checks (old series, CUD coverage, Spot candidates, licenses, disks and snapshots) in the common recommendations shape (cost optimization pack)')
AS
WITH settings AS (
  SELECT
    ['N1', 'MEMORY_OPTIMIZED'] AS old_families,  -- OLD_GENERATION_VMS: first-generation series (MEMORY_OPTIMIZED = M1 / M2) [C2]
    100.0 AS old_min_monthly,       -- OLD_GENERATION_VMS: core + RAM net cost per month per project x region x series
    500.0 AS cud_min_monthly,       -- LOW_CUD_COVERAGE: core + RAM net cost per month left on demand, per project x region x series
    0.5 AS cud_max_coverage,        -- LOW_CUD_COVERAGE: reported when CUDs cover less than this share of core + RAM cost
    2 AS cud_max_missing_days,      -- LOW_CUD_COVERAGE: steady = billed on every day of the window but at most this many
    3 AS spot_max_lifetime_days,    -- SPOT_CANDIDATES: a short-lived VM is billed on at most this many days
    10 AS spot_min_vms,             -- SPOT_CANDIDATES: at least this many short-lived on-demand VMs per project x region
    200.0 AS spot_min_monthly,      -- SPOT_CANDIDATES: and their core + RAM net cost per month
    100.0 AS license_min_monthly,   -- PREMIUM_LICENSES: license net cost per month per project x license
    100.0 AS storage_min_monthly,   -- DISK_AND_SNAPSHOT_GROWTH: disk (or snapshot) net cost per month per project
    0.20 AS storage_min_growth,     -- DISK_AND_SNAPSHOT_GROWTH: daily cost growth, last 7 complete days vs the first 7 days
    0.50 AS ssd_min_share,          -- DISK_AND_SNAPSHOT_GROWTH: disks, share of disk cost on SSD or extreme PD
    1.0 AS snapshot_min_disk_ratio  -- DISK_AND_SNAPSHOT_GROWTH: snapshots costing at least this multiple of the project's disks
),
d AS (
  SELECT * FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
),
span AS (
  SELECT MIN(usage_date) AS first_date, MAX(usage_date) AS last_date, COUNT(DISTINCT usage_date) AS n_days FROM d
),
proj AS (
  SELECT project_id, ANY_VALUE(env_label) AS env_label FROM d GROUP BY project_id
),

-- OLD_GENERATION_VMS -------------------------------------------------------------------------------------------
old_rows AS (
  SELECT d.*
  FROM d CROSS JOIN settings AS s
  WHERE d.usage_type IN ('CORE', 'RAM') AND d.machine_family IN UNNEST(s.old_families) AND d.pricing_model != 'FREE_TIER'
),
old_grp AS (
  SELECT
    project_id, region, machine_family,
    SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly_net,
    SAFE_DIVIDE(0 - SUM(cud_credits), SUM(gross_cost)) AS cud_share,
    SAFE_DIVIDE(0 - SUM(sud_credits), SUM(gross_cost)) AS sud_share,
    SUM(vcpu_hours) / (24 * COUNT(DISTINCT usage_date)) AS avg_vcpus,
    SUM(ram_gib_hours) / (24 * COUNT(DISTINCT usage_date)) AS avg_ram_gib,
    COUNT(DISTINCT resource_name) AS vms
  FROM old_rows
  GROUP BY project_id, region, machine_family
),
old_top AS (
  SELECT project_id, region, machine_family,
         STRING_AGG(FORMAT('%s (%.2f/month)', name, monthly), '; ' ORDER BY monthly DESC LIMIT 3) AS top
  FROM (SELECT project_id, region, machine_family, IFNULL(resource_name, '(no name)') AS name,
               SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly
        FROM old_rows GROUP BY 1, 2, 3, 4)
  GROUP BY project_id, region, machine_family
),
r_old AS (
  SELECT
    g.project_id, g.region AS location, 'machine series' AS resource_type,
    CONCAT(IFNULL(g.region, 'global'), '/', g.machine_family) AS resource_id,
    CONCAT(g.machine_family, ' VMs in ', IFNULL(g.region, 'global')) AS resource_label,
    'OLD_GENERATION_VMS' AS rule, 'REVIEW' AS category,
    g.avg_vcpus AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, 'vCPUs (average)' AS unit,
    FORMAT('%d VMs, %.1f vCPUs and %.0f GiB on average; CUD %.0f%%, SUD %.0f%% of gross cost', g.vms,
           IFNULL(g.avg_vcpus, 0), IFNULL(g.avg_ram_gib, 0), 100 * IFNULL(g.cud_share, 0), 100 * IFNULL(g.sud_share, 0)) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    g.monthly_net AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'net core + RAM cost, detailed export' AS price_basis,
    IFNULL(g.cud_share, 0) > 0 AS cud_covered,
    CONCAT(
      CASE g.machine_family
        WHEN 'N1' THEN 'N1 is the first Compute Engine generation. Newer series (N2D, N4, C3, C4, T2D) do more work per vCPU, so the same load often fits fewer vCPUs; E2 lists about 31% below N1 at the same size, before the sustained-use discount of up to 30% that N1 gets. '
        WHEN 'MEMORY_OPTIMIZED' THEN 'M1 / M2 are older memory-optimized series; M3 (or X4 for very large memory) gives more performance per vCPU. '
        ELSE FORMAT('%s is an older series; newer series do more work per vCPU. ', g.machine_family) END,
      'Check images, licenses and CPU-platform needs first; resource CUDs are per series, so plan moves of CUD-covered VMs around the commitment term. Top VMs: ',
      IFNULL(t.top, 'n/a'), '.') AS details
  FROM old_grp AS g
  CROSS JOIN settings AS s
  LEFT JOIN old_top AS t
    ON t.project_id = g.project_id AND IFNULL(t.region, '') = IFNULL(g.region, '') AND t.machine_family = g.machine_family
  WHERE g.monthly_net >= s.old_min_monthly
),

-- LOW_CUD_COVERAGE ---------------------------------------------------------------------------------------------
cud_daily AS (
  -- Commitment-eligible core + RAM usage per project x region x series x day
  SELECT project_id, region, machine_family, usage_date,
         SUM(gross_cost) AS gross,
         SUM(IF(spend_cud_usage, 0, net_cost)) AS on_demand_net,
         SUM(IF(spend_cud_usage, gross_cost, LEAST(gross_cost, -cud_credits))) AS covered,
         SUM(sud_credits) AS sud,
         SUM(vcpu_hours) AS vcpu_h, SUM(ram_gib_hours) AS ram_h
  FROM d
  WHERE usage_type IN ('CORE', 'RAM') AND pricing_model IN ('ON_DEMAND', 'SPEND_CUD') AND gross_cost > 0
  GROUP BY project_id, region, machine_family, usage_date
),
cud_grp AS (
  SELECT project_id, region, machine_family,
         COUNT(*) AS days,
         SUM(on_demand_net) * 30.4 / COUNT(*) AS monthly_on_demand,
         SAFE_DIVIDE(SUM(covered), SUM(gross)) AS coverage,
         SAFE_DIVIDE(0 - SUM(sud), SUM(gross)) AS sud_share,
         APPROX_QUANTILES(vcpu_h / 24, 10)[OFFSET(1)] AS base_vcpus,
         APPROX_QUANTILES(ram_h / 24, 10)[OFFSET(1)] AS base_ram_gib
  FROM cud_daily
  GROUP BY project_id, region, machine_family
),
cud_acct AS (
  -- Account-wide (outside GKE) coverage and resource commitment fees per region x series
  SELECT region, machine_family, SAFE_DIVIDE(SUM(covered), SUM(gross)) AS coverage, COUNT(DISTINCT project_id) AS projects,
         CAST(NULL AS FLOAT64) AS fee
  FROM cud_daily GROUP BY region, machine_family
  UNION ALL
  SELECT region, machine_family, NULL, NULL, SUM(gross_cost)
  FROM d WHERE usage_type = 'COMMITMENT_FEE' AND machine_family IS NOT NULL
  GROUP BY region, machine_family
),
cud_acct1 AS (
  SELECT region, machine_family, MAX(coverage) AS coverage, MAX(projects) AS projects, SUM(fee) AS fee
  FROM cud_acct GROUP BY region, machine_family
),
r_cud AS (
  SELECT
    g.project_id, g.region AS location, 'machine series' AS resource_type,
    CONCAT(IFNULL(g.region, 'global'), '/', g.machine_family) AS resource_id,
    CONCAT(g.machine_family, ' core + RAM in ', IFNULL(g.region, 'global')) AS resource_label,
    'LOW_CUD_COVERAGE' AS rule, 'REVIEW' AS category,
    100 * g.coverage AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, '% of core + RAM cost covered by CUDs' AS unit,
    FORMAT('%.0f%% covered by CUDs; steady baseline %.1f vCPUs and %.0f GiB (10th-percentile day); SUD %.0f%%',
           100 * g.coverage, IFNULL(g.base_vcpus, 0), IFNULL(g.base_ram_gib, 0), 100 * IFNULL(g.sud_share, 0)) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    g.monthly_on_demand AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'net on-demand core + RAM cost, detailed export' AS price_basis,
    g.coverage > 0 AS cud_covered,
    FORMAT('%.2f per month of %s core and RAM usage in %s runs on demand (%.0f%% covered by CUDs), billed on %d of %d days with at least %.1f vCPUs and %.0f GiB on most days. %s Steady usage like this suits a resource CUD for the baseline (same series and region) or a Compute flexible CUD; check the Recommender commitment recommendations (vw_co_recommender) first. Sustained-use discounts (%.0f%% here) shrink the CUD gain for N1, N2, N2D and C2.',
           g.monthly_on_demand, g.machine_family, IFNULL(g.region, 'global'), 100 * g.coverage, g.days, sp.n_days,
           IFNULL(g.base_vcpus, 0), IFNULL(g.base_ram_gib, 0),
           IF(IFNULL(a.fee, 0) > 0,
              FORMAT('The account has a resource commitment for this series and region (see 07 - Commitments, COVERAGE_GAP); %.0f%% of this usage outside GKE is covered account-wide.', 100 * IFNULL(a.coverage, 0)),
              FORMAT('The account has no resource commitment for this series and region; %.0f%% of this usage outside GKE is covered account-wide (%d projects).', 100 * IFNULL(a.coverage, 0), IFNULL(a.projects, 0))),
           100 * IFNULL(g.sud_share, 0)) AS details
  FROM cud_grp AS g
  CROSS JOIN settings AS s
  CROSS JOIN span AS sp
  LEFT JOIN cud_acct1 AS a ON IFNULL(a.region, '') = IFNULL(g.region, '') AND a.machine_family = g.machine_family
  WHERE g.monthly_on_demand >= s.cud_min_monthly
    AND g.coverage < s.cud_max_coverage
    AND g.days >= sp.n_days - s.cud_max_missing_days
),

-- SPOT_CANDIDATES ----------------------------------------------------------------------------------------------
vm_life AS (
  SELECT project_id, region, resource_name,
         ANY_VALUE(machine_family) AS machine_family,
         MIN(usage_date) AS first_date, MAX(usage_date) AS last_date, COUNT(DISTINCT usage_date) AS days,
         SUM(net_cost) AS net
  FROM d
  WHERE resource_kind = 'VM' AND usage_type IN ('CORE', 'RAM') AND pricing_model = 'ON_DEMAND' AND resource_name IS NOT NULL
  GROUP BY project_id, region, resource_name
),
spot_grp AS (
  -- Short-lived: created after the window's first day, gone before its last two days, billed on few days
  SELECT v.project_id, v.region,
         COUNT(*) AS vms,
         SUM(v.net) * 30.4 / ANY_VALUE(sp.n_days) AS monthly_net,
         STRING_AGG(DISTINCT v.machine_family, ', ') AS families,
         STRING_AGG(v.resource_name, ', ' ORDER BY v.net DESC LIMIT 3) AS examples
  FROM vm_life AS v
  CROSS JOIN span AS sp
  CROSS JOIN settings AS s
  WHERE v.first_date > sp.first_date
    AND v.last_date < DATE_SUB(sp.last_date, INTERVAL 1 DAY)
    AND v.days <= s.spot_max_lifetime_days
  GROUP BY v.project_id, v.region
),
r_spot AS (
  SELECT
    g.project_id, g.region AS location, 'short-lived VMs' AS resource_type,
    CONCAT(IFNULL(g.region, 'global'), '/short-lived-vms') AS resource_id,
    CONCAT('Short-lived on-demand VMs in ', IFNULL(g.region, 'global')) AS resource_label,
    'SPOT_CANDIDATES' AS rule, 'REVIEW' AS category,
    CAST(g.vms AS FLOAT64) AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, 'short-lived on-demand VMs in the window' AS unit,
    FORMAT('%d on-demand VMs lived %d days or less (%s)', g.vms, s.spot_max_lifetime_days, IFNULL(g.families, '?')) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    g.monthly_net AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'net core + RAM cost, detailed export' AS price_basis,
    FALSE AS cud_covered,
    FORMAT('%d on-demand VMs were created and deleted within the window, each billed on %d days or fewer, for %.2f per month. Short-lived VMs are usually batch jobs, CI runners, autoscaled workers or ephemeral clusters: if they tolerate interruption, Spot VMs cost 60-91%% less (managed instance groups and GKE can fall back to on-demand). Examples: %s.',
           g.vms, s.spot_max_lifetime_days, g.monthly_net, IFNULL(g.examples, 'n/a')) AS details
  FROM spot_grp AS g
  CROSS JOIN settings AS s
  WHERE g.vms >= s.spot_min_vms AND g.monthly_net >= s.spot_min_monthly
),

-- PREMIUM_LICENSES ---------------------------------------------------------------------------------------------
lic AS (
  SELECT project_id, usage_date, resource_name, net_cost,
         TRIM(REGEXP_REPLACE(REGEXP_REPLACE(sku_description, r'(?i)^licensing fee for ', ''), r'(?i)\s*\((cpu|ram|gpu) cost\)\s*$', '')) AS license
  FROM d
  WHERE usage_type = 'LICENSE'
),
lic_grp AS (
  SELECT project_id, license,
         SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly_net,
         COUNT(DISTINCT resource_name) AS vms
  FROM lic GROUP BY project_id, license
),
lic_top AS (
  SELECT project_id, license,
         STRING_AGG(FORMAT('%s (%.2f/month)', name, monthly), '; ' ORDER BY monthly DESC LIMIT 3) AS top
  FROM (SELECT project_id, license, IFNULL(resource_name, '(no name)') AS name,
               SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly
        FROM lic GROUP BY 1, 2, 3)
  GROUP BY project_id, license
),
r_lic AS (
  SELECT
    g.project_id, CAST(NULL AS STRING) AS location, 'license' AS resource_type,
    g.license AS resource_id, g.license AS resource_label,
    'PREMIUM_LICENSES' AS rule, 'REVIEW' AS category,
    CAST(g.vms AS FLOAT64) AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, 'VMs with the license' AS unit,
    FORMAT('VMs: %d, %.2f per month', g.vms, g.monthly_net) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    g.monthly_net AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'net license cost, detailed export' AS price_basis,
    FALSE AS cud_covered,
    CONCAT(FORMAT('%s licenses cost %.2f per month. ', g.license, g.monthly_net),
      CASE
        WHEN REGEXP_CONTAINS(LOWER(g.license), r'sql server') THEN 'SQL Server is charged per vCPU: check the edition (Enterprise vs Standard or Web), right-size vCPUs, or bring your own licenses on sole-tenant nodes. '
        WHEN REGEXP_CONTAINS(LOWER(g.license), r'windows') THEN 'Windows Server is charged per vCPU: right-size, move suitable workloads to Linux, or bring your own licenses on sole-tenant nodes. '
        WHEN REGEXP_CONTAINS(LOWER(g.license), r'rhel|red hat|suse|sles') THEN 'Premium Linux subscription: check whether support needs it, or use bring-your-own-subscription images. '
        ELSE 'Premium image license: check that it is still needed. ' END,
      'Top VMs: ', IFNULL(t.top, 'n/a'), '.') AS details
  FROM lic_grp AS g
  CROSS JOIN settings AS s
  LEFT JOIN lic_top AS t ON t.project_id = g.project_id AND t.license = g.license
  WHERE g.monthly_net >= s.license_min_monthly
),

-- DISK_AND_SNAPSHOT_GROWTH -------------------------------------------------------------------------------------
st_rows AS (
  SELECT d.*, IF(d.usage_type = 'DISK', 'DISK', 'SNAPSHOT') AS kind
  FROM d WHERE d.usage_type IN ('DISK', 'SNAPSHOT')
),
st_daily AS (
  SELECT project_id, kind, usage_date,
         SUM(net_cost) AS net,
         SUM(IF(REGEXP_CONTAINS(IFNULL(storage_class, ''), r'SSD_PD|EXTREME_PD'), net_cost, 0)) AS premium_net
  FROM st_rows GROUP BY project_id, kind, usage_date
),
st_grp AS (
  SELECT s.project_id, s.kind,
         SUM(s.net) * 30.4 / COUNT(*) AS monthly_net,
         SAFE_DIVIDE(SUM(s.premium_net), SUM(s.net)) AS premium_share,
         AVG(IF(s.usage_date <= DATE_ADD(sp.first_date, INTERVAL 6 DAY), s.net, NULL)) AS first_week,
         AVG(IF(s.usage_date BETWEEN DATE_SUB(sp.last_date, INTERVAL 7 DAY) AND DATE_SUB(sp.last_date, INTERVAL 1 DAY), s.net, NULL)) AS last_week
  FROM st_daily AS s CROSS JOIN span AS sp
  GROUP BY s.project_id, s.kind
),
st_top AS (
  SELECT project_id, kind,
         STRING_AGG(FORMAT('%s (%s, %.2f/month)', name, cls, monthly), '; ' ORDER BY monthly DESC LIMIT 3) AS top
  FROM (SELECT project_id, kind, IFNULL(resource_name, '(no name)') AS name, IFNULL(ANY_VALUE(storage_class), '?') AS cls,
               SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly
        FROM st_rows GROUP BY project_id, kind, name)
  GROUP BY project_id, kind
),
st AS (
  SELECT g.*,
         SAFE_DIVIDE(g.last_week, g.first_week) - 1 AS growth,
         SAFE_DIVIDE(g.monthly_net, k.monthly_net) AS disk_ratio  -- snapshots: cost vs the project's disks
  FROM st_grp AS g
  LEFT JOIN st_grp AS k ON k.project_id = g.project_id AND k.kind = 'DISK' AND g.kind = 'SNAPSHOT'
),
r_storage AS (
  SELECT
    g.project_id, CAST(NULL AS STRING) AS location,
    IF(g.kind = 'DISK', 'persistent disks', 'snapshots') AS resource_type,
    LOWER(g.kind) AS resource_id,
    IF(g.kind = 'DISK', 'Persistent disks', 'Snapshots') AS resource_label,
    'DISK_AND_SNAPSHOT_GROWTH' AS rule, 'REVIEW' AS category,
    100 * g.growth AS current_value, CAST(NULL AS FLOAT64) AS recommended_value, '% change in daily cost, first vs last week' AS unit,
    CONCAT(FORMAT('daily cost %.2f -> %.2f', IFNULL(g.first_week, 0), IFNULL(g.last_week, 0)),
           IFNULL(FORMAT(' (%+.0f%%)', 100 * g.growth), ''),
           IF(g.kind = 'DISK', FORMAT('; SSD / extreme PD %.0f%% of disk cost', 100 * IFNULL(g.premium_share, 0)),
              IFNULL(FORMAT('; %.1fx the disk cost', g.disk_ratio), ''))) AS utilization_summary,
    CAST(NULL AS FLOAT64) AS est_monthly_savings,
    g.monthly_net AS current_monthly_cost,
    CAST(NULL AS FLOAT64) AS unit_price,
    'net disk / snapshot cost, detailed export' AS price_basis,
    FALSE AS cud_covered,
    CONCAT(
      IF(g.kind = 'DISK',
         FORMAT('Persistent disks cost %.2f per month%s; %.0f%% is SSD or extreme PD. Balanced PD lists about 40%% below SSD PD and standard PD about 75%% below: move disks that do not need SSD latency, and delete unattached disks (Recommender idle-disk rows). ',
                g.monthly_net, IFNULL(FORMAT(', daily cost %+.0f%% over the window', 100 * g.growth), ''), 100 * IFNULL(g.premium_share, 0)),
         FORMAT('Snapshots cost %.2f per month%s%s. Check the retention of snapshot schedules, delete snapshots of deleted disks, and use archive snapshots for long-term copies. ',
                g.monthly_net, IFNULL(FORMAT(', daily cost %+.0f%% over the window', 100 * g.growth), ''),
                IFNULL(FORMAT(', %.1fx the disk cost of the project', g.disk_ratio), ''))),
      'Top: ', IFNULL(t.top, 'n/a'), '.') AS details
  FROM st AS g
  CROSS JOIN settings AS s
  LEFT JOIN st_top AS t ON t.project_id = g.project_id AND t.kind = g.kind
  WHERE g.monthly_net >= s.storage_min_monthly
    AND (IFNULL(g.growth, 0) >= s.storage_min_growth
         OR (g.kind = 'DISK' AND IFNULL(g.premium_share, 0) >= s.ssd_min_share)
         OR (g.kind = 'SNAPSHOT' AND IFNULL(g.disk_ratio, 0) >= s.snapshot_min_disk_ratio))
),

rules AS (
  SELECT * FROM r_old
  UNION ALL SELECT * FROM r_cud
  UNION ALL SELECT * FROM r_spot
  UNION ALL SELECT * FROM r_lic
  UNION ALL SELECT * FROM r_storage
)
SELECT
  TIMESTAMP(DATE_ADD(sp.last_date, INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of,
  'compute' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(p.env_label, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  r.location,
  r.resource_type,
  CAST(NULL AS STRING) AS parent_id,
  r.resource_id,
  r.resource_label,
  r.rule,
  r.category,
  ROUND(r.current_value, 2) AS current_value,
  r.recommended_value,
  r.unit,
  r.utilization_summary,
  r.est_monthly_savings,
  ROUND(r.current_monthly_cost, 2) AS current_monthly_cost,
  r.unit_price,
  r.price_basis,
  r.cud_covered,
  30 AS window_days,
  CAST(NULL AS INT64) AS hours_observed,
  r.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM rules AS r
CROSS JOIN span AS sp
LEFT JOIN proj AS p USING (project_id)
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- ---------------------------------------------------------------------------------------
-- Checks (read-only; run each on its own)
-- ---------------------------------------------------------------------------------------

-- 6a. Where does Compute Engine money go? Last 30 days by usage type, machine series and pricing model, with the
--     share covered by CUDs and by sustained-use discounts (outside GKE).
SELECT
  usage_type, machine_family, pricing_model,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(gross_cost), 2) AS gross_cost_30d,
  ROUND(100 * SAFE_DIVIDE(0 - SUM(cud_credits), SUM(gross_cost)), 1) AS cud_pct,
  ROUND(100 * SAFE_DIVIDE(0 - SUM(sud_credits), SUM(gross_cost)), 1) AS sud_pct,
  ROUND(SUM(vcpu_hours) / (24 * COUNT(DISTINCT usage_date)), 1) AS avg_vcpus,
  COUNT(DISTINCT project_id) AS projects
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY usage_type, machine_family, pricing_model
ORDER BY net_cost_30d DESC;

-- 6b. The 25 most expensive VMs (core, RAM, GPU, local SSD and licenses) in the last 30 days.
SELECT
  project_id, region, resource_name,
  STRING_AGG(DISTINCT machine_family, ', ') AS machine_family,
  STRING_AGG(DISTINCT pricing_model, ', ') AS pricing_model,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(vcpu_hours) / (24 * COUNT(DISTINCT usage_date)), 1) AS avg_vcpus,
  COUNT(DISTINCT usage_date) AS days_billed
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  AND resource_kind = 'VM'
GROUP BY project_id, region, resource_name
ORDER BY net_cost_30d DESC
LIMIT 25;

-- 6c. Disks, snapshots and images by class: net cost and GiB-months in the last 30 days.
SELECT
  usage_type, storage_class,
  ROUND(SUM(net_cost), 2) AS net_cost_30d,
  ROUND(SUM(IF(pricing_unit = 'gibibyte month', usage_amount, 0)), 1) AS gib_months_30d,
  COUNT(DISTINCT resource_name) AS resources,
  COUNT(DISTINCT project_id) AS projects
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_compute_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  AND usage_type IN ('DISK', 'SNAPSHOT', 'IMAGE', 'LOCAL_SSD')
GROUP BY usage_type, storage_class
ORDER BY net_cost_30d DESC;
