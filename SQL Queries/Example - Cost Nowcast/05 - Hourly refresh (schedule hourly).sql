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
   EXAMPLE: COST NOWCAST - FILE 05 of 07
   Hourly refresh: materialize the latest nowcast tables and append a LIVE snapshot
   -------------------------------------------------------------------------------------
   Schedule hourly (e.g. BigQuery scheduled query, a few minutes past the hour). Dashboards read
   nowcast_hourly_project_sku / nowcast_hourly_namespace; snapshots feed the accuracy view.
   [REVIEW REQUIRED - K9] Each run scans ~35 days of the standard export (credit factors) and
   6 days of the detailed export (partition-pruned). Check bytes processed on the first run and
   shorten factor_lookback_days or the 35-day window in file 03 if needed. Omit the namespace
   table (and file 04) if the detailed export is not enabled.
   ===================================================================================== */

BEGIN
  DECLARE v_as_of TIMESTAMP DEFAULT CURRENT_TIMESTAMP();

  CREATE OR REPLACE TABLE `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_hourly_project_sku`
  PARTITION BY DATE(usage_hour)
  CLUSTER BY service, project_id, sku_id
  OPTIONS (description = 'Latest provisional hourly net cost by project x SKU x region (refreshed hourly)')
  AS SELECT * FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_nowcast_project_sku`(v_as_of);

  CREATE OR REPLACE TABLE `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_hourly_namespace`
  PARTITION BY DATE(usage_hour)
  CLUSTER BY cluster_name, namespace
  OPTIONS (description = 'Latest provisional hourly net cost by GKE cluster x namespace x SKU (refreshed hourly)')
  AS SELECT * FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.tvf_nowcast_namespace`(v_as_of);

  INSERT INTO `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_snapshots`
    (as_of, snapshot_type, usage_hour, billing_account_id, project_id, service, sku_id, region,
     state, row_source, gross_cost, observed_net, estimated_net, uncovered_on_demand_cost)
  SELECT as_of, 'LIVE', usage_hour, billing_account_id, project_id, service, sku_id, region,
         state, row_source, gross_cost, observed_net, estimated_net, uncovered_on_demand_cost
  FROM `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_hourly_project_sku`
  WHERE state != 'SETTLED';
END;
