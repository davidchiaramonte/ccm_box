/* =====================================================================================
   12 - Pub/Sub, Spanner and Dataflow: cost per resource, and billing-based rules
   -------------------------------------------------------------------------------------
   Creates (one section per service):
     vw_co_pubsub_daily              Pub/Sub cost per usage day x project x topic / subscription / snapshot x cost type
     vw_co_pubsub_recommendations    RETAINED_ACKED_BYTES, TOPIC_RETENTION, SNAPSHOT_STORAGE, SUBSCRIPTION_BACKLOG
     vw_co_spanner_daily             Spanner cost per usage day x project x instance: compute vs. storage vs. backup
     vw_co_spanner_recommendations   SPANNER_COMPUTE_HEAVY
     vw_co_dataflow_daily            Dataflow cost per usage day x project x job x cost type
     vw_co_dataflow_recommendations  DATAFLOW_EXPENSIVE_JOBS, STREAMING_ENGINE_SHARE
   All read co_resource_cost_daily (file 02); the recommendation views use the pack's 32-column contract
   (source = BILLING).

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{TIME_ZONE}}

   Window: the last 30 days. Monthly figures = window total x 30.4 / days the resource had cost. Rows need spend above
   the rule's threshold (each recommendation view has a settings CTE). hours_observed = days with cost x 24.

   PUB/SUB (cost_type from the SKU description [P1]): THROUGHPUT (message delivery: publish and subscribe, per TiB),
   EGRESS (inter- / intra-region and internet data delivery), RETAINED_ACKED (subscriptions retaining acknowledged
   messages), TOPIC_RETENTION (topic message backlog), SNAPSHOT (snapshot message backlog), SUBSCRIPTION_BACKLOG
   (unacknowledged messages kept more than a day), OTHER. gib = GiB delivered; gib_month = GiB-months stored.
     RETAINED_ACKED_BYTES  COST (REVIEW when the cost names no subscription). Retained acknowledged message storage of
                           at least 10 per month. Savings = that storage cost (retain_acked_messages turned off).
     TOPIC_RETENTION       COST / REVIEW as above. Topic message retention storage of at least 10 per month.
                           Savings = that storage cost (retention turned off).
     SNAPSHOT_STORAGE      COST / REVIEW as above. Snapshot message storage of at least 10 per month. Savings = that
                           storage cost (snapshots deleted).
     SUBSCRIPTION_BACKLOG  REVIEW, no estimate. Subscription message backlog storage (unacknowledged messages older
                           than 24 hours) of at least 10 per month: a billing-only hint of an abandoned or slow
                           consumer, to confirm with the subscription's metrics before deleting anything [P2].
   SPANNER (cost_type [P1]): COMPUTE (nodes / processing units: "Replica", "Node" SKUs), STORAGE, BACKUP, NETWORK,
   DATA_BOOST, OTHER.
     SPANNER_COMPUTE_HEAVY REVIEW. Compute of at least 500 per month and at least 10 times the instance's storage
                           cost (or no storage billed): a large instance holding little data. Sizing needs CPU [P4].
   DATAFLOW (job = label goog-dataflow-job-id, else the job in resource.global_name; cost_type [P1]): VCPU, MEMORY, PD
   (worker disks, incl. local SSD), SHUFFLE_STREAMING_ENGINE (Dataflow Shuffle, Streaming Engine data processed or
   compute units), GPU, DCU (Dataflow Prime), OTHER. job_type = STREAMING / BATCH from the SKUs.
     DATAFLOW_EXPENSIVE_JOBS  REVIEW. A streaming job, or a job billed on at least 7 days of the window, costing at
                              least 500 per month; shows its cost split. Worker utilization needs metrics [P5].
     STREAMING_ENGINE_SHARE   REVIEW. A streaming job billed for Streaming Engine by data processed (the GiB-priced
                              SKU: the older billing model) where that cost is at least 40% of the job and at least 100
                              per month. Resource-based billing (Streaming Engine Compute Units) may cost less [P6].

   CAVEATS
     [P1] SKU text. Cost types come from regular expressions on the SKU description (and the pricing unit).
          [REVIEW REQUIRED - P1] Run example queries 12a, 12c and 12e and check the OTHER rows.
     [P2] Idle Pub/Sub subscriptions and topics (no message delivered, acknowledged or published) need Cloud
          Monitoring metrics (sent / acknowledged message counts); the billing export can't see them, so there is no
          idle rule. SUBSCRIPTION_BACKLOG is only a billing hint: Pub/Sub bills backlog storage for unacknowledged
          messages older than 24 hours when the subscription keeps messages longer than a day (default 7 days) and
          topic retention does not already store them. An idle subscription without that storage cost is not
          flagged. Confirm with the subscription's num_undelivered_messages and oldest_unacked_message_age metrics
          before deleting it. [REVIEW REQUIRED - P2]
     [P3] Pub/Sub storage costs are only savings if the feature isn't needed: retained acknowledged messages and topic
          retention are used to replay messages (seek). Storage that names no topic, subscription or snapshot is
          REVIEW.
     [P4] Spanner sizing needs CPU metrics: high-priority CPU (Google's guidance: at most 65% for regional and 45% for
          multi-region configurations) and 24-hour smoothed CPU (90%). A compute-heavy instance can be legitimately
          CPU-bound; check the metrics before reducing nodes / processing units, or turn on managed autoscaling.
          compute_hours are the export's usage: with edition SKUs ("Read-Write Replica for ... Edition") they count
          node-hours per replica (a regional instance has 3).
     [P5] Dataflow worker utilization (CPU, autoscaling, system lag) is not in the billing export: check the job in the
          Dataflow UI or Cloud Monitoring (job/aggregated_worker_utilization) before acting. Each batch run has a new
          job ID, so short recurring batch jobs are not flagged; example query 12f groups them by job name.
     [P6] Whether resource-based billing for Streaming Engine costs less depends on the pipeline (data volume vs.
          backend resources used): compare the two billing models on a test run of the job before switching.
     [P7] Spanner and Dataflow can be covered by committed use discounts: cud_covered = TRUE when the resource had CUD
          credits or spend-based CUD usage in the window; savings on covered usage show up only once commitments are
          reduced or reused.
   ===================================================================================== */

-- =====================================================================================
-- Pub/Sub
-- =====================================================================================

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_daily`
OPTIONS (description = 'Pub/Sub cost per day x project x topic / subscription / snapshot x cost type (detailed export)')
AS
WITH r AS (
  SELECT
    usage_date,
    project_id,
    env_label,
    CASE
      WHEN REGEXP_CONTAINS(IFNULL(resource_global_name, ''), r'/subscriptions/') THEN 'subscription'
      WHEN REGEXP_CONTAINS(IFNULL(resource_global_name, ''), r'/topics/') THEN 'topic'
      WHEN REGEXP_CONTAINS(IFNULL(resource_global_name, ''), r'/snapshots/') THEN 'snapshot' END AS resource_kind,
    COALESCE(REGEXP_EXTRACT(resource_global_name, r'/(?:subscriptions|topics|snapshots)/([^/]+)$'), NULLIF(resource_name, '')) AS resource_id,
    LOWER(IFNULL(sku_description, '')) AS sku,
    LOWER(IFNULL(pricing_unit, '')) AS unit,
    usage_amount,
    gross_cost,
    net_cost
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'pubsub'
),
c AS (
  SELECT
    r.*,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'\blite\b') THEN 'OTHER'
      WHEN REGEXP_CONTAINS(sku, r'retained acknowledged|retain.*ack') THEN 'RETAINED_ACKED'
      WHEN REGEXP_CONTAINS(sku, r'snapshot') THEN 'SNAPSHOT'
      WHEN REGEXP_CONTAINS(sku, r'topic') AND REGEXP_CONTAINS(sku, r'backlog|retention|retained|storage') THEN 'TOPIC_RETENTION'
      WHEN REGEXP_CONTAINS(sku, r'backlog|unacknowledged|storage') OR REGEXP_CONTAINS(unit, r'month') THEN 'SUBSCRIPTION_BACKLOG'
      WHEN REGEXP_CONTAINS(sku, r'data delivery|egress|data transfer|network|internet') THEN 'EGRESS'
      WHEN REGEXP_CONTAINS(sku, r'delivery|throughput|publish|subscription|import|export') THEN 'THROUGHPUT'
      ELSE 'OTHER' END AS cost_type,
    -- Usage in GiB (delivery is billed per TiB or GiB) and in GiB-months (storage)
    CASE
      WHEN REGEXP_CONTAINS(unit, r'month') THEN 0
      WHEN STARTS_WITH(unit, 'tebibyte') THEN usage_amount * 1024
      WHEN STARTS_WITH(unit, 'gibibyte') THEN usage_amount
      WHEN STARTS_WITH(unit, 'mebibyte') THEN usage_amount / 1024
      ELSE 0 END AS gib,
    CASE
      WHEN NOT REGEXP_CONTAINS(unit, r'month') THEN 0
      WHEN STARTS_WITH(unit, 'tebibyte') THEN usage_amount * 1024
      WHEN STARTS_WITH(unit, 'gibibyte') THEN usage_amount
      ELSE 0 END AS gib_month
  FROM r
),
agg AS (
  SELECT
    usage_date,
    project_id,
    ANY_VALUE(env_label) AS env_label,
    resource_kind,
    resource_id,
    cost_type,
    SUM(gib) AS gib,
    SUM(gib_month) AS gib_month,
    SUM(gross_cost) AS gross_cost,
    SUM(net_cost) AS net_cost
  FROM c
  GROUP BY usage_date, project_id, resource_kind, resource_id, cost_type
)
SELECT
  a.usage_date,
  project_id,
  COALESCE(a.env_label, o.service_class) AS environment,
  a.resource_kind,
  a.resource_id,
  a.cost_type,
  a.gib,
  a.gib_month,
  a.gross_cost,
  a.net_cost,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM agg AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_recommendations`
OPTIONS (description = 'Pub/Sub storage rules per topic / subscription / snapshot from the billing export (cost optimization pack, 32-column contract)')
AS
WITH settings AS (
  SELECT
    10.0 AS retained_acked_min_monthly_cost,   -- RETAINED_ACKED_BYTES: retained acknowledged message storage per month at least this
    10.0 AS topic_retention_min_monthly_cost,  -- TOPIC_RETENTION: topic message retention storage per month at least this
    10.0 AS snapshot_min_monthly_cost,         -- SNAPSHOT_STORAGE: snapshot message storage per month at least this
    10.0 AS subscription_backlog_min_monthly_cost  -- SUBSCRIPTION_BACKLOG: backlog storage (unacknowledged messages older than 24 hours) per month at least this
),
d AS (
  SELECT *
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
    AND project_id IS NOT NULL
),
as_of AS (
  SELECT TIMESTAMP(DATE_ADD(MAX(usage_date), INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of FROM d
),
res AS (
  -- One row per topic / subscription / snapshot over the window (monthly = total x 30.4 / days with cost)
  SELECT
    project_id,
    resource_kind,
    resource_id,
    ANY_VALUE(environment) AS environment,
    COUNT(DISTINCT usage_date) AS days,
    SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly_net,
    SUM(IF(cost_type = 'THROUGHPUT', gib, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS throughput_gib_month_rate,
    SUM(IF(cost_type = 'RETAINED_ACKED', gib_month, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS acked_gib,
    SUM(IF(cost_type = 'RETAINED_ACKED', net_cost, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS acked_monthly,
    SAFE_DIVIDE(SUM(IF(cost_type = 'RETAINED_ACKED', net_cost, 0)), SUM(IF(cost_type = 'RETAINED_ACKED', gib_month, 0))) AS acked_price,
    SUM(IF(cost_type = 'TOPIC_RETENTION', gib_month, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS topic_gib,
    SUM(IF(cost_type = 'TOPIC_RETENTION', net_cost, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS topic_monthly,
    SAFE_DIVIDE(SUM(IF(cost_type = 'TOPIC_RETENTION', net_cost, 0)), SUM(IF(cost_type = 'TOPIC_RETENTION', gib_month, 0))) AS topic_price,
    SUM(IF(cost_type = 'SNAPSHOT', gib_month, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS snap_gib,
    SUM(IF(cost_type = 'SNAPSHOT', net_cost, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS snap_monthly,
    SAFE_DIVIDE(SUM(IF(cost_type = 'SNAPSHOT', net_cost, 0)), SUM(IF(cost_type = 'SNAPSHOT', gib_month, 0))) AS snap_price,
    SUM(IF(cost_type = 'SUBSCRIPTION_BACKLOG', gib_month, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS backlog_gib,
    SUM(IF(cost_type = 'SUBSCRIPTION_BACKLOG', net_cost, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS backlog_monthly,
    SAFE_DIVIDE(SUM(IF(cost_type = 'SUBSCRIPTION_BACKLOG', net_cost, 0)), SUM(IF(cost_type = 'SUBSCRIPTION_BACKLOG', gib_month, 0))) AS backlog_price
  FROM d
  GROUP BY project_id, resource_kind, resource_id
),
recs AS (
  SELECT
    x.project_id, x.environment, x.resource_kind, x.resource_id, x.days, x.monthly_net,
    'RETAINED_ACKED_BYTES' AS rule,
    IF(x.resource_id IS NOT NULL, 'COST', 'REVIEW') AS category,
    x.acked_gib AS current_value,
    'GiB of acknowledged messages retained (monthly average)' AS unit,
    FORMAT('retained acknowledged messages %.1f GiB, %.2f per month; delivered %.1f GiB per month; resource net cost %.2f per month',
           x.acked_gib, x.acked_monthly, x.throughput_gib_month_rate, x.monthly_net) AS utilization_summary,
    IF(x.resource_id IS NOT NULL, x.acked_monthly, NULL) AS est_monthly_savings,
    x.acked_price AS unit_price,
    IF(x.resource_id IS NOT NULL, 'monthly net cost of the retained acknowledged messages, billing export',
       'storage cost that names no subscription in the export, so no estimate') AS price_basis,
    'The subscription keeps acknowledged messages (retain_acked_messages), billed as message storage. Turn it off, or shorten the message retention of the subscription, unless you replay messages with seek to a time.' AS details
  FROM res AS x
  CROSS JOIN settings AS s
  WHERE x.acked_monthly >= s.retained_acked_min_monthly_cost

  UNION ALL
  SELECT
    x.project_id, x.environment, x.resource_kind, x.resource_id, x.days, x.monthly_net,
    'TOPIC_RETENTION',
    IF(x.resource_id IS NOT NULL, 'COST', 'REVIEW'),
    x.topic_gib,
    'GiB retained by topic message retention (monthly average)',
    FORMAT('topic message retention %.1f GiB, %.2f per month; delivered %.1f GiB per month; resource net cost %.2f per month',
           x.topic_gib, x.topic_monthly, x.throughput_gib_month_rate, x.monthly_net),
    IF(x.resource_id IS NOT NULL, x.topic_monthly, NULL),
    x.topic_price,
    IF(x.resource_id IS NOT NULL, 'monthly net cost of the topic message retention, billing export',
       'storage cost that names no topic in the export, so no estimate'),
    'Topic message retention stores every published message for the retention period, billed as topic message backlog. Shorten it or turn it off if nobody replays messages from the topic (subscriptions keep their own unacknowledged messages).'
  FROM res AS x
  CROSS JOIN settings AS s
  WHERE x.topic_monthly >= s.topic_retention_min_monthly_cost

  UNION ALL
  SELECT
    x.project_id, x.environment, x.resource_kind, x.resource_id, x.days, x.monthly_net,
    'SNAPSHOT_STORAGE',
    IF(x.resource_id IS NOT NULL, 'COST', 'REVIEW'),
    x.snap_gib,
    'GiB kept by snapshots (monthly average)',
    FORMAT('snapshot message storage %.1f GiB, %.2f per month; resource net cost %.2f per month', x.snap_gib, x.snap_monthly, x.monthly_net),
    IF(x.resource_id IS NOT NULL, x.snap_monthly, NULL),
    x.snap_price,
    IF(x.resource_id IS NOT NULL, 'monthly net cost of the snapshot storage, billing export',
       'storage cost that names no snapshot in the export, so no estimate'),
    'Snapshots keep the messages of a subscription, billed as snapshot message backlog, until they expire (at most 7 days). Delete snapshots that are no longer needed, and check automation that creates them over and over.'
  FROM res AS x
  CROSS JOIN settings AS s
  WHERE x.snap_monthly >= s.snapshot_min_monthly_cost

  UNION ALL
  -- [REVIEW REQUIRED - P2] billing-only hint: confirm with the subscription's metrics before acting
  SELECT
    x.project_id, x.environment, x.resource_kind, x.resource_id, x.days, x.monthly_net,
    'SUBSCRIPTION_BACKLOG',
    'REVIEW',
    x.backlog_gib,
    'GiB of unacknowledged messages older than 24 hours (monthly average)',
    FORMAT('unacknowledged message backlog %.1f GiB, %.2f per month; delivered %.1f GiB per month; resource net cost %.2f per month',
           x.backlog_gib, x.backlog_monthly, x.throughput_gib_month_rate, x.monthly_net),
    CAST(NULL AS FLOAT64),
    x.backlog_price,
    'net backlog storage price per GiB-month, billing export',
    FORMAT('Billing-only hint of an abandoned or slow consumer: unacknowledged messages older than 24 hours are billed as subscription message backlog (about %.2f per month). Confirm with the num_undelivered_messages and oldest_unacked_message_age metrics of the subscription before deleting anything. If nobody reads it, delete or detach the subscription; if the consumer is slow, scale it out or fix failing acknowledgements, and check the message retention duration of the subscription.',
           x.backlog_monthly)
  FROM res AS x
  CROSS JOIN settings AS s
  WHERE x.backlog_monthly >= s.subscription_backlog_min_monthly_cost
)
SELECT
  a.as_of,
  'pubsub' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(x.environment, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  CAST(NULL AS STRING) AS location,
  IFNULL(CONCAT('pubsub_', x.resource_kind), 'pubsub') AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  x.resource_id,
  IFNULL(CONCAT(IFNULL(x.resource_kind, 'resource'), '/', x.resource_id), '(not attributed)') AS resource_label,
  x.rule,
  x.category,
  CAST(ROUND(x.current_value, 4) AS FLOAT64) AS current_value,
  CAST(0 AS FLOAT64) AS recommended_value,
  x.unit,
  x.utilization_summary,
  CAST(ROUND(x.est_monthly_savings, 2) AS FLOAT64) AS est_monthly_savings,
  CAST(ROUND(x.monthly_net, 2) AS FLOAT64) AS current_monthly_cost,
  CAST(ROUND(x.unit_price, 6) AS FLOAT64) AS unit_price,
  x.price_basis,
  FALSE AS cud_covered,
  30 AS window_days,
  x.days * 24 AS hours_observed,
  x.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM recs AS x
CROSS JOIN as_of AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- =====================================================================================
-- Spanner
-- =====================================================================================

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_daily`
OPTIONS (description = 'Spanner cost per day x project x instance: compute (nodes / processing units), storage, backup, other (detailed export)')
AS
WITH r AS (
  SELECT
    usage_date,
    project_id,
    env_label,
    NULLIF(region, '') AS region,
    COALESCE(REGEXP_EXTRACT(resource_global_name, r'/instances/([^/]+)'), NULLIF(resource_name, '')) AS instance_id,
    LOWER(IFNULL(sku_description, '')) AS sku,
    usage_amount,
    gross_cost,
    net_cost,
    cud_credits,
    spend_cud_usage
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'spanner'
),
c AS (
  SELECT
    r.*,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'backup') THEN 'BACKUP'
      WHEN REGEXP_CONTAINS(sku, r'network|data transfer|egress|internet') THEN 'NETWORK'
      WHEN REGEXP_CONTAINS(sku, r'storage') THEN 'STORAGE'
      WHEN REGEXP_CONTAINS(sku, r'data boost') THEN 'DATA_BOOST'
      WHEN REGEXP_CONTAINS(sku, r'replica|node|processing unit|compute|instance') THEN 'COMPUTE'
      ELSE 'OTHER' END AS cost_type
  FROM r
),
agg AS (
  SELECT
    usage_date,
    project_id,
    ANY_VALUE(env_label) AS env_label,
    instance_id,
    COALESCE(MAX(IF(cost_type = 'COMPUTE', region, NULL)), MAX(region)) AS location,
    MAX(IF(cost_type = 'COMPUTE', INITCAP(REGEXP_EXTRACT(sku, r'(standard|enterprise plus|enterprise) edition')), NULL)) AS edition,
    SUM(IF(cost_type = 'COMPUTE', usage_amount, 0)) AS compute_hours,
    SUM(IF(cost_type = 'COMPUTE', net_cost, 0)) AS compute_net_cost,
    SUM(IF(cost_type = 'STORAGE', usage_amount, 0)) AS storage_gib_month,
    SUM(IF(cost_type = 'STORAGE', net_cost, 0)) AS storage_net_cost,
    SUM(IF(cost_type = 'BACKUP', usage_amount, 0)) AS backup_gib_month,
    SUM(IF(cost_type = 'BACKUP', net_cost, 0)) AS backup_net_cost,
    SUM(IF(cost_type IN ('NETWORK', 'DATA_BOOST', 'OTHER'), net_cost, 0)) AS other_net_cost,
    SUM(net_cost) AS net_cost,
    SUM(gross_cost) AS gross_cost,
    SUM(IF(cost_type = 'COMPUTE', cud_credits, 0)) AS compute_cud_credits,
    LOGICAL_OR(cost_type = 'COMPUTE' AND (cud_credits != 0 OR spend_cud_usage)) AS cud_covered
  FROM c
  GROUP BY usage_date, project_id, instance_id
)
SELECT
  a.usage_date,
  project_id,
  COALESCE(a.env_label, o.service_class) AS environment,
  a.instance_id,
  a.location,
  a.edition,
  a.compute_hours,
  a.compute_net_cost,
  a.storage_gib_month,
  a.storage_gib_month * 30.4 AS storage_gib_est,
  a.storage_net_cost,
  a.backup_gib_month,
  a.backup_net_cost,
  a.other_net_cost,
  a.net_cost,
  a.gross_cost,
  a.compute_cud_credits,
  a.cud_covered,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM agg AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_recommendations`
OPTIONS (description = 'Spanner compute-vs-storage rule per instance from the billing export (cost optimization pack, 32-column contract)')
AS
WITH settings AS (
  SELECT
    500.0 AS compute_min_monthly_cost,    -- SPANNER_COMPUTE_HEAVY: the instance's compute net cost per month at least this
    10.0 AS min_compute_to_storage_ratio  -- SPANNER_COMPUTE_HEAVY: compute cost at least this many times the storage cost (or no storage billed)
),
d AS (
  SELECT *
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
    AND project_id IS NOT NULL
),
as_of AS (
  SELECT TIMESTAMP(DATE_ADD(MAX(usage_date), INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of FROM d
),
i AS (
  -- One row per instance over the window (monthly = total x 30.4 / days with cost)
  SELECT
    project_id,
    instance_id,
    ANY_VALUE(environment) AS environment,
    ANY_VALUE(location) AS location,
    ANY_VALUE(edition) AS edition,
    COUNT(DISTINCT usage_date) AS days,
    SUM(compute_hours) AS compute_hours,
    SUM(compute_net_cost) AS compute_net,
    SUM(storage_net_cost) AS storage_net,
    SUM(compute_hours) * 30.4 / COUNT(DISTINCT usage_date) AS compute_hours_month,
    SUM(compute_net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS compute_monthly,
    SUM(storage_gib_month) * 30.4 / COUNT(DISTINCT usage_date) AS storage_gib,
    SUM(storage_net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS storage_monthly,
    SUM(backup_net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS backup_monthly,
    SUM(other_net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS other_monthly,
    SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly_net,
    LOGICAL_OR(cud_covered) AS cud_covered
  FROM d
  WHERE instance_id IS NOT NULL
  GROUP BY project_id, instance_id
)
SELECT
  a.as_of,
  'spanner' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(x.environment, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  x.location,
  'spanner_instance' AS resource_type,
  CAST(NULL AS STRING) AS parent_id,
  x.instance_id AS resource_id,
  x.instance_id AS resource_label,
  'SPANNER_COMPUTE_HEAVY' AS rule,
  'REVIEW' AS category,
  CAST(ROUND(SAFE_DIVIDE(x.compute_net, x.storage_net), 1) AS FLOAT64) AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value,
  'compute cost / storage cost (NULL = no storage billed)' AS unit,
  FORMAT('compute %.2f per month (%.0f node-hours billed), storage %.2f per month (%.1f GiB billed), backup %.2f, other %.2f per month; compute = %s x storage%s',
         x.compute_monthly, x.compute_hours_month, x.storage_monthly, x.storage_gib, x.backup_monthly, x.other_monthly,
         IFNULL(FORMAT('%.0f', SAFE_DIVIDE(x.compute_net, x.storage_net)), 'n/a'),
         IFNULL(CONCAT('; ', x.edition, ' edition'), '')) AS utilization_summary,
  CAST(NULL AS FLOAT64) AS est_monthly_savings,
  CAST(ROUND(x.monthly_net, 2) AS FLOAT64) AS current_monthly_cost,
  CAST(ROUND(SAFE_DIVIDE(x.compute_net, x.compute_hours), 6) AS FLOAT64) AS unit_price,
  'instance net compute price per billed node-hour, billing export' AS price_basis,
  x.cud_covered,
  30 AS window_days,
  x.days * 24 AS hours_observed,
  'Compute is large compared with the data the instance holds (for example a big instance with little data). Sizing needs CPU metrics: check high-priority CPU in Cloud Monitoring (Google guidance: at most 65% for regional, 45% for multi-region configurations) and 24-hour smoothed CPU (90%). If CPU stays well below, reduce nodes / processing units, or turn on managed autoscaling with a lower minimum. Also check for idle test or staging instances that could be deleted or shrunk to 100 processing units.' AS details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM i AS x
CROSS JOIN settings AS s
CROSS JOIN as_of AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE x.compute_monthly >= s.compute_min_monthly_cost
  AND (x.storage_net <= 0 OR x.compute_net / x.storage_net >= s.min_compute_to_storage_ratio);

-- =====================================================================================
-- Dataflow
-- =====================================================================================

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_daily`
OPTIONS (description = 'Dataflow cost per day x project x job x cost type: vCPU, memory, disk, shuffle / Streaming Engine, other (detailed export, job from goog-dataflow-job-id)')
AS
WITH r AS (
  SELECT
    usage_date,
    project_id,
    env_label,
    NULLIF(region, '') AS region,
    COALESCE(dataflow_job_id, REGEXP_EXTRACT(resource_global_name, r'/jobs/([^/]+)$')) AS job_id,
    NULLIF(resource_name, '') AS job_name,
    LOWER(IFNULL(sku_description, '')) AS sku,
    pricing_unit,
    usage_amount,
    gross_cost,
    net_cost,
    cud_credits,
    spend_cud_usage
  FROM `{{PROJECT_ID}}.{{DATASET}}.co_resource_cost_daily`
  WHERE svc = 'dataflow'
),
c AS (
  SELECT
    r.*,
    CASE
      WHEN REGEXP_CONTAINS(sku, r'gpu') THEN 'GPU'
      WHEN REGEXP_CONTAINS(sku, r'data compute unit|\bdcu') THEN 'DCU'
      WHEN REGEXP_CONTAINS(sku, r'vcpu|cpu time') THEN 'VCPU'
      WHEN REGEXP_CONTAINS(sku, r'\bram\b|memory') THEN 'MEMORY'
      WHEN REGEXP_CONTAINS(sku, r'\bpd\b|disk|local ssd') THEN 'PD'
      WHEN REGEXP_CONTAINS(sku, r'shuffle|streaming engine|data processed') THEN 'SHUFFLE_STREAMING_ENGINE'
      ELSE 'OTHER' END AS cost_type
  FROM r
),
jobs AS (
  -- Job type from any of the job's SKUs ("vCPU Time Streaming", "vCPU Time Batch", "Shuffle data processed for batch")
  SELECT
    project_id,
    job_id,
    CASE
      WHEN LOGICAL_OR(REGEXP_CONTAINS(sku, r'streaming')) THEN 'STREAMING'
      WHEN LOGICAL_OR(REGEXP_CONTAINS(sku, r'batch|flexrs|shuffle')) THEN 'BATCH' END AS job_type,
    ANY_VALUE(job_name) AS job_name
  FROM c
  GROUP BY project_id, job_id
),
agg AS (
  SELECT
    usage_date,
    project_id,
    ANY_VALUE(env_label) AS env_label,
    ANY_VALUE(region) AS region,
    job_id,
    cost_type,
    pricing_unit,
    SUM(usage_amount) AS usage_amount,
    SUM(gross_cost) AS gross_cost,
    SUM(net_cost) AS net_cost,
    SUM(cud_credits) AS cud_credits,
    LOGICAL_OR(spend_cud_usage) AS spend_cud_usage
  FROM c
  GROUP BY usage_date, project_id, job_id, cost_type, pricing_unit
)
SELECT
  a.usage_date,
  project_id,
  COALESCE(a.env_label, o.service_class) AS environment,
  a.region,
  a.job_id,
  j.job_name,
  j.job_type,
  a.cost_type,
  a.pricing_unit,
  a.usage_amount,
  a.gross_cost,
  a.net_cost,
  a.cud_credits,
  a.spend_cud_usage,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM agg AS a
LEFT JOIN jobs AS j USING (project_id, job_id)
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_recommendations`
OPTIONS (description = 'Dataflow job rules from the billing export (cost optimization pack, 32-column contract)')
AS
WITH settings AS (
  SELECT
    500.0 AS job_min_monthly_cost,  -- DATAFLOW_EXPENSIVE_JOBS: the job's net cost per month at least this
    7 AS long_running_min_days,     -- DATAFLOW_EXPENSIVE_JOBS: non-streaming jobs only when billed on at least this many days in the window
    0.4 AS se_min_share,            -- STREAMING_ENGINE_SHARE: Streaming Engine data-processed cost at least this share of the job's net cost
    100.0 AS se_min_monthly_cost    -- STREAMING_ENGINE_SHARE: and at least this much per month
),
d AS (
  SELECT *
  FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_daily`
  WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
    AND project_id IS NOT NULL
),
as_of AS (
  SELECT TIMESTAMP(DATE_ADD(MAX(usage_date), INTERVAL 1 DAY), '{{TIME_ZONE}}') AS as_of FROM d
),
j AS (
  -- One row per job over the window (monthly = total x 30.4 / days with cost)
  SELECT
    project_id,
    job_id,
    ANY_VALUE(job_name) AS job_name,
    ANY_VALUE(job_type) AS job_type,
    ANY_VALUE(region) AS region,
    ANY_VALUE(environment) AS environment,
    COUNT(DISTINCT usage_date) AS days,
    SUM(net_cost) AS net,
    SUM(net_cost) * 30.4 / COUNT(DISTINCT usage_date) AS monthly_net,
    SUM(IF(cost_type = 'VCPU', usage_amount, 0)) * 30.4 / COUNT(DISTINCT usage_date) AS vcpu_hours_month,
    SAFE_DIVIDE(SUM(IF(cost_type = 'VCPU', net_cost, 0)), SUM(IF(cost_type = 'VCPU', usage_amount, 0))) AS vcpu_price,
    SUM(IF(cost_type = 'VCPU', net_cost, 0)) AS vcpu_net,
    SUM(IF(cost_type = 'MEMORY', net_cost, 0)) AS memory_net,
    SUM(IF(cost_type = 'PD', net_cost, 0)) AS pd_net,
    SUM(IF(cost_type = 'SHUFFLE_STREAMING_ENGINE', net_cost, 0)) AS se_net,
    -- Streaming Engine / shuffle billed per GiB processed (the data-processed billing model)
    SUM(IF(cost_type = 'SHUFFLE_STREAMING_ENGINE' AND REGEXP_CONTAINS(LOWER(IFNULL(pricing_unit, '')), r'byte'), net_cost, 0)) AS se_data_net,
    SUM(IF(cost_type = 'SHUFFLE_STREAMING_ENGINE' AND REGEXP_CONTAINS(LOWER(IFNULL(pricing_unit, '')), r'byte'),
           usage_amount * IF(STARTS_WITH(LOWER(IFNULL(pricing_unit, '')), 'tebibyte'), 1024, 1), 0)) * 30.4 / COUNT(DISTINCT usage_date) AS se_data_gib_month_rate,
    SUM(IF(cost_type IN ('GPU', 'DCU', 'OTHER'), net_cost, 0)) AS other_net,
    LOGICAL_OR(cud_credits != 0 OR spend_cud_usage) AS cud_covered
  FROM d
  WHERE job_id IS NOT NULL
  GROUP BY project_id, job_id
),
recs AS (
  SELECT
    x.*,
    'DATAFLOW_EXPENSIVE_JOBS' AS rule,
    x.vcpu_hours_month AS current_value,
    'vCPU-hours per month' AS unit,
    x.vcpu_price AS unit_price,
    'job net vCPU price per vCPU-hour, billing export' AS price_basis,
    'Expensive long-running job. Worker utilization is not in the billing export: check CPU utilization, autoscaling and system lag in the Dataflow UI or Cloud Monitoring (job/aggregated_worker_utilization) before acting. Options: cap or lower workers (maxNumWorkers, autoscaling utilization hint), smaller or custom machine types, Streaming Engine or Dataflow Shuffle to move state off the workers, FlexRS for batch jobs that can wait, and Dataflow committed use discounts for steady streaming jobs.' AS details
  FROM j AS x
  CROSS JOIN settings AS s
  WHERE (x.job_type = 'STREAMING' OR x.days >= s.long_running_min_days)
    AND x.monthly_net >= s.job_min_monthly_cost

  UNION ALL
  SELECT
    x.*,
    'STREAMING_ENGINE_SHARE',
    SAFE_DIVIDE(x.se_data_net, x.net),
    'share of job cost: Streaming Engine billed by data processed',
    SAFE_DIVIDE(x.se_data_net * 30.4 / x.days, x.se_data_gib_month_rate),
    'net Streaming Engine price per GiB processed, billing export',
    FORMAT('Streaming Engine is billed by data processed (%.0f GiB, %.2f per month) and is %.0f%% of the job cost. Resource-based billing (Streaming Engine Compute Units, service option enable_streaming_engine_resource_based_billing) bills the backend resources used instead and may cost less for jobs that move a lot of data through shuffles and state: compare on a test run. Also look for avoidable shuffles (Reshuffle, GroupByKey on large keys) and large state.',
           x.se_data_gib_month_rate, x.se_data_net * 30.4 / x.days, 100 * IFNULL(SAFE_DIVIDE(x.se_data_net, x.net), 0))
  FROM j AS x
  CROSS JOIN settings AS s
  WHERE x.job_type = 'STREAMING'
    AND x.se_data_net * 30.4 / x.days >= s.se_min_monthly_cost
    AND SAFE_DIVIDE(x.se_data_net, x.net) >= s.se_min_share
)
SELECT
  a.as_of,
  'dataflow' AS service,
  'BILLING' AS source,
  project_id,
  COALESCE(x.environment, o.service_class) AS environment,
  o.owner_email,
  o.sbo_name AS department_name,
  x.region AS location,
  'dataflow_job' AS resource_type,
  x.job_name AS parent_id,
  x.job_id AS resource_id,
  IFNULL(CONCAT(x.job_name, ' (', x.job_id, ')'), x.job_id) AS resource_label,
  x.rule,
  'REVIEW' AS category,
  CAST(ROUND(x.current_value, 4) AS FLOAT64) AS current_value,
  CAST(NULL AS FLOAT64) AS recommended_value,
  x.unit,
  FORMAT('%s job billed on %d of the last 30 days, %.2f per month: vCPU %.0f%%, memory %.0f%%, disk %.0f%%, shuffle / Streaming Engine %.0f%%, other %.0f%%; %.0f vCPU-hours per month',
         IFNULL(x.job_type, 'Unknown-type'), x.days, x.monthly_net,
         100 * IFNULL(SAFE_DIVIDE(x.vcpu_net, x.net), 0), 100 * IFNULL(SAFE_DIVIDE(x.memory_net, x.net), 0),
         100 * IFNULL(SAFE_DIVIDE(x.pd_net, x.net), 0), 100 * IFNULL(SAFE_DIVIDE(x.se_net, x.net), 0),
         100 * IFNULL(SAFE_DIVIDE(x.other_net, x.net), 0), x.vcpu_hours_month) AS utilization_summary,
  CAST(NULL AS FLOAT64) AS est_monthly_savings,
  CAST(ROUND(x.monthly_net, 2) AS FLOAT64) AS current_monthly_cost,
  CAST(ROUND(x.unit_price, 6) AS FLOAT64) AS unit_price,
  x.price_basis,
  x.cud_covered,
  30 AS window_days,
  x.days * 24 AS hours_observed,
  x.details,
  CAST(NULL AS STRING) AS recommender_name,
  CAST(NULL AS STRING) AS recommender_subtype,
  o.sbo_name,
  o.finops_member,
  o.service_name,
  o.service_class
FROM recs AS x
CROSS JOIN as_of AS a
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id);

-- ---------------------------------------------------------------------------------------
-- Example queries (read-only)
-- ---------------------------------------------------------------------------------------

-- 12a. Pub/Sub cost by cost type, last 30 days. OTHER rows show SKUs the classification does not know [P1].
SELECT cost_type, ROUND(SUM(net_cost), 2) AS net_cost_30d, ROUND(SUM(gib), 1) AS gib_delivered, ROUND(SUM(gib_month), 2) AS gib_months_stored,
       COUNT(DISTINCT resource_id) AS resources
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY cost_type
ORDER BY net_cost_30d DESC;

-- 12b. The 25 most expensive Pub/Sub topics and subscriptions, last 30 days, with their storage share.
SELECT project_id, resource_kind, resource_id, ROUND(SUM(net_cost), 2) AS net_cost_30d,
       ROUND(SUM(IF(cost_type IN ('RETAINED_ACKED', 'TOPIC_RETENTION', 'SNAPSHOT', 'SUBSCRIPTION_BACKLOG'), net_cost, 0)), 2) AS storage_net_30d,
       ROUND(SUM(IF(cost_type = 'SUBSCRIPTION_BACKLOG', net_cost, 0)), 2) AS unacked_backlog_net_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_pubsub_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, resource_kind, resource_id
ORDER BY net_cost_30d DESC
LIMIT 25;

-- 12c. Spanner instances, last 30 days: compute vs. storage vs. backup (and whether compute had CUD coverage).
SELECT project_id, instance_id, ANY_VALUE(location) AS location, ANY_VALUE(edition) AS edition,
       ROUND(SUM(compute_net_cost), 2) AS compute_net_30d, ROUND(SUM(storage_net_cost), 2) AS storage_net_30d,
       ROUND(SUM(backup_net_cost), 2) AS backup_net_30d, ROUND(SUM(other_net_cost), 2) AS other_net_30d,
       ROUND(SAFE_DIVIDE(SUM(compute_net_cost), SUM(storage_net_cost)), 1) AS compute_to_storage, LOGICAL_OR(cud_covered) AS cud_covered
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, instance_id
ORDER BY compute_net_30d DESC;

-- 12d. Spanner compute cost per day for one instance (set the instance ID): did it scale down at night or on weekends?
SELECT usage_date, compute_hours, ROUND(compute_net_cost, 2) AS compute_net_cost, ROUND(storage_gib_est, 1) AS storage_gib_est
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_spanner_daily`
WHERE instance_id = 'your-instance-id'
ORDER BY usage_date;

-- 12e. Dataflow cost by cost type and job type, last 30 days. OTHER rows show SKUs the classification does not know [P1].
SELECT job_type, cost_type, pricing_unit, ROUND(SUM(net_cost), 2) AS net_cost_30d, ROUND(SUM(usage_amount), 1) AS usage_amount,
       COUNT(DISTINCT job_id) AS jobs
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY job_type, cost_type, pricing_unit
ORDER BY net_cost_30d DESC;

-- 12f. Recurring Dataflow jobs by job name, last 30 days: runs (job IDs), days and cost. Batch pipelines that run
--      often show up here even though each run is cheap [P5].
SELECT project_id, job_name, ANY_VALUE(job_type) AS job_type, COUNT(DISTINCT job_id) AS runs, COUNT(DISTINCT usage_date) AS days,
       ROUND(SUM(net_cost), 2) AS net_cost_30d, ROUND(SUM(IF(cost_type = 'VCPU', usage_amount, 0)), 1) AS vcpu_hours_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.vw_co_dataflow_daily`
WHERE usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY project_id, job_name
ORDER BY net_cost_30d DESC
LIMIT 25;
