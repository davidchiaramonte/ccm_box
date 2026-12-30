/* =====================================================================================
   03 - Owner mapping: project -> service -> service budget owner (SBO) -> FinOps member
   -------------------------------------------------------------------------------------
   Creates:
     vw_co_project_owner   One row per project: service integration, service name and class, Jira key,
                           SBO and FinOps member, and mapping_status. Every recommendations view joins it.

   Placeholders: {{PROJECT_ID}}, {{DATASET}}, {{PROJECTS_TABLE}}, {{SERVICE_CATALOG_TABLE}}, {{SBO_FINOPS_TABLE}}

   Join path (from the organization's own tables):
     {{PROJECTS_TABLE}}.project_id -> .service_integration_name
       -> {{SERVICE_CATALOG_TABLE}}.integration_name -> .service_budget_owner
       -> {{SBO_FINOPS_TABLE}}.sbo_name -> .finops_member
   Joins are trimmed and case-insensitive. A key that repeats (history rows, duplicates) is collapsed to one row,
   so costs are never multiplied; check 3a below shows whether that happens.

   No owner tables? Replace the body with the commented fallback at the end (project labels from billing).

   CAVEATS
     [O1] Names, not emails. service_budget_owner and finops_member hold people's names (or "Other"). The
          views show them as sbo_name / finops_member; owner_email is filled only when finops_member looks
          like an email. Alerting by email or Slack needs a table of emails. [REVIEW REQUIRED - O1]
     [O2] "Other" means the service has no budget owner yet: mapping_status = 'BUDGET_OWNER_OTHER'.
   ===================================================================================== */

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner`
OPTIONS (description = 'One row per project: service, class, SBO and FinOps member (cost optimization pack)')
AS
WITH projects AS (
  SELECT project_id, ANY_VALUE(NULLIF(TRIM(service_integration_name), '')) AS service_integration_name
  FROM `{{PROJECTS_TABLE}}`
  WHERE project_id IS NOT NULL
  GROUP BY project_id
),
catalog AS (
  SELECT
    LOWER(TRIM(integration_name)) AS integration_key,
    ANY_VALUE(name) AS service_name,
    ANY_VALUE(service_class) AS service_class,
    ANY_VALUE(jira_project_key) AS jira_project_key,
    ANY_VALUE(NULLIF(TRIM(service_budget_owner), '')) AS sbo_name
  FROM `{{SERVICE_CATALOG_TABLE}}`
  WHERE integration_name IS NOT NULL
  GROUP BY integration_key
),
finops AS (
  SELECT LOWER(TRIM(sbo_name)) AS sbo_key, STRING_AGG(DISTINCT TRIM(finops_member), ', ') AS finops_member
  FROM `{{SBO_FINOPS_TABLE}}`
  WHERE sbo_name IS NOT NULL AND finops_member IS NOT NULL
  GROUP BY sbo_key
)
SELECT
  p.project_id,
  p.service_integration_name,
  c.service_name,
  c.service_class,
  c.jira_project_key,
  c.sbo_name,
  f.finops_member,
  IF(REGEXP_CONTAINS(IFNULL(f.finops_member, ''), r'^[^@\s,]+@[^@\s,]+$'), f.finops_member, NULL) AS owner_email,
  CASE
    WHEN p.service_integration_name IS NULL THEN 'NO_INTEGRATION'
    WHEN c.integration_key IS NULL THEN 'NOT_IN_SERVICE_CATALOG'
    WHEN c.sbo_name IS NULL THEN 'NO_BUDGET_OWNER'
    WHEN LOWER(c.sbo_name) = 'other' THEN 'BUDGET_OWNER_OTHER'
    WHEN f.finops_member IS NULL THEN 'NO_FINOPS_MEMBER'
    ELSE 'MAPPED' END AS mapping_status
FROM projects AS p
LEFT JOIN catalog AS c ON c.integration_key = LOWER(p.service_integration_name)
LEFT JOIN finops AS f ON f.sbo_key = LOWER(c.sbo_name);

-- ---------------------------------------------------------------------------------------
-- Data quality checks (read-only; run each on its own)
-- ---------------------------------------------------------------------------------------

-- 3a. One row per key? row_count > distinct_keys means history rows or duplicates (the view collapses them).
SELECT 'projects' AS source_table, COUNT(*) AS row_count, COUNT(DISTINCT project_id) AS distinct_keys
FROM `{{PROJECTS_TABLE}}`
UNION ALL
SELECT 'service catalog', COUNT(*), COUNT(DISTINCT LOWER(TRIM(integration_name))) FROM `{{SERVICE_CATALOG_TABLE}}`
UNION ALL
SELECT 'sbo -> finops', COUNT(*), COUNT(DISTINCT LOWER(TRIM(sbo_name))) FROM `{{SBO_FINOPS_TABLE}}`;

-- 3b. How much of the last 30 days' net cost reaches a FinOps member, by mapping status.
SELECT
  IFNULL(o.mapping_status, IF(d.project_id IS NULL, 'NO_PROJECT (account-level charges)', 'PROJECT_NOT_IN_TABLE')) AS mapping_status,
  COUNT(DISTINCT d.project_id) AS projects,
  ROUND(SUM(d.net_cost), 2) AS net_cost_30d,
  ROUND(100 * SUM(d.net_cost) / SUM(SUM(d.net_cost)) OVER (), 1) AS pct_of_net_cost
FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily` AS d
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE d.usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
GROUP BY mapping_status
ORDER BY net_cost_30d DESC;

-- 3c. The 25 most expensive projects that don't reach a FinOps member.
SELECT d.project_id, ANY_VALUE(d.project_name) AS project_name, IFNULL(ANY_VALUE(o.mapping_status), 'PROJECT_NOT_IN_TABLE') AS mapping_status,
       ANY_VALUE(o.service_integration_name) AS service_integration_name, ROUND(SUM(d.net_cost), 2) AS net_cost_30d
FROM `{{PROJECT_ID}}.{{DATASET}}.co_project_daily` AS d
LEFT JOIN `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS o USING (project_id)
WHERE d.usage_date >= DATE_SUB(CURRENT_DATE('{{TIME_ZONE}}'), INTERVAL 30 DAY)
  AND d.project_id IS NOT NULL
  AND IFNULL(o.mapping_status, 'PROJECT_NOT_IN_TABLE') != 'MAPPED'
GROUP BY d.project_id
ORDER BY net_cost_30d DESC
LIMIT 25;

/* Fallback when there are no owner tables: owners from project labels in the billing export. Edit the label keys.

CREATE OR REPLACE VIEW `{{PROJECT_ID}}.{{DATASET}}.vw_co_project_owner` AS
SELECT
  project.id AS project_id,
  CAST(NULL AS STRING) AS service_integration_name,
  ANY_VALUE((SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = 'service' LIMIT 1)) AS service_name,
  ANY_VALUE((SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = '{{ENV_LABEL_KEY}}' LIMIT 1)) AS service_class,
  CAST(NULL AS STRING) AS jira_project_key,
  ANY_VALUE((SELECT l.value FROM UNNEST(project.labels) AS l WHERE l.key = 'team' LIMIT 1)) AS sbo_name,
  CAST(NULL AS STRING) AS finops_member,
  CAST(NULL AS STRING) AS owner_email,
  'LABELS' AS mapping_status
FROM `{{STANDARD_EXPORT}}`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(TIMESTAMP_TRUNC(CURRENT_TIMESTAMP(), DAY), INTERVAL 37 DAY)
  AND project.id IS NOT NULL
GROUP BY project_id;
*/
