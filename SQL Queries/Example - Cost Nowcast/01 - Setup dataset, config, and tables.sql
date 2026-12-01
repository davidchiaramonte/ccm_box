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
   EXAMPLE: COST NOWCAST - FILE 01 of 07
   Setup: dataset, configuration, commitment overrides, snapshots
   -------------------------------------------------------------------------------------
   Placeholders (find-and-replace in every file):
     {{PROJECT_ID}}        Project that hosts the nowcast dataset
     {{NOWCAST_DATASET}}   Dataset for nowcast objects (created here)
     {{LOCATION}}          BigQuery location of the billing export datasets (e.g. US)
     {{STANDARD_EXPORT}}   project.dataset.gcp_billing_export_v1_XXXXXX_XXXXXX_XXXXXX
     {{DETAILED_EXPORT}}   project.dataset.gcp_billing_export_resource_v1_XXXXXX_XXXXXX_XXXXXX

   [REVIEW REQUIRED - K1] Values in nowcast_config are defaults measured in a test environment
   with no resource CUDs. Re-derive settled_after_hours / maturing_after_hours from file 00 run
   on your export, then UPDATE the row; nothing else needs to change.
   [REVIEW REQUIRED - K1] maturing_after_hours doubles as the "still arriving" boundary: hours younger
   than it get the run-rate floor. Pick the age at which >= ~97% of final GROSS is visible per
   key-hour (test environment: 12 h). run_rate_hours = 6 won the test backtest over 24 (it follows
   level shifts within ~3 h; a 24 h median lags them by ~12 h). Lengthen it if hourly spend is
   noisy, and re-check vw_nowcast_accuracy.
   ===================================================================================== */

CREATE SCHEMA IF NOT EXISTS `{{PROJECT_ID}}.{{NOWCAST_DATASET}}`
OPTIONS (location = '{{LOCATION}}', description = 'Cost nowcast POC: provisional hourly net cost before billing settles');

-- One-row configuration read by every nowcast function.
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_config` (
  config_id                   STRING NOT NULL,
  settled_after_hours         INT64  NOT NULL OPTIONS (description = 'Usage hours older than this are treated as settled (observed = final)'),
  maturing_after_hours        INT64  NOT NULL OPTIONS (description = 'Usage hours older than this (but not settled) are MATURING; younger observed hours are RECENT'),
  factor_lookback_days        INT64  NOT NULL OPTIONS (description = 'Settled days used to learn credit factors (credits / gross)'),
  run_rate_hours              INT64  NOT NULL OPTIONS (description = 'Matured hours (just before maturing_after_hours) whose median hourly gross per key is the run-rate floor for still-arriving hours'),
  updated_at                  TIMESTAMP,
  notes                       STRING
);

MERGE `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_config` AS t
USING (SELECT 'default' AS config_id) AS s
ON t.config_id = s.config_id
WHEN NOT MATCHED THEN
  INSERT (config_id, settled_after_hours, maturing_after_hours, factor_lookback_days, run_rate_hours,
          updated_at, notes)
  VALUES ('default', 48, 12, 28, 6, CURRENT_TIMESTAMP(),
          'Defaults from a test environment without resource CUDs - calibrate with file 00 (caveat K1)');

-- Optional manual / synthetic resource commitments, ADDED to commitments derived from
-- "Commitment v1:" fee SKUs in the export. Use for testing, or for commitments not yet visible.
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.cud_commitments_override` (
  cud_series           STRING  NOT NULL OPTIONS (description = 'Machine series as it appears in SKU descriptions, e.g. N2D, E2, C4'),
  cud_resource         STRING  NOT NULL OPTIONS (description = 'Core or Ram'),
  region               STRING  NOT NULL OPTIONS (description = 'Region code, e.g. us-west4'),
  committed_quantity   FLOAT64 NOT NULL OPTIONS (description = 'vCPUs (Core) or GiB (Ram) committed per hour'),
  start_time           TIMESTAMP NOT NULL,
  end_time             TIMESTAMP          OPTIONS (description = 'Exclusive; NULL = still active'),
  notes                STRING
);

-- Every refresh (and backtest run) appends its estimates here, so accuracy can be measured
-- once the same hours settle.
CREATE TABLE IF NOT EXISTS `{{PROJECT_ID}}.{{NOWCAST_DATASET}}.nowcast_snapshots` (
  as_of                    TIMESTAMP NOT NULL,
  snapshot_type            STRING    NOT NULL OPTIONS (description = 'LIVE (hourly refresh) or BACKTEST (replayed history)'),
  usage_hour               TIMESTAMP NOT NULL,
  billing_account_id       STRING,
  project_id               STRING,
  service                  STRING,
  sku_id                   STRING,
  region                   STRING,
  state                    STRING,
  row_source               STRING,
  gross_cost               FLOAT64,
  observed_net             FLOAT64,
  estimated_net            FLOAT64,
  uncovered_on_demand_cost FLOAT64
)
PARTITION BY DATE(as_of)
CLUSTER BY snapshot_type, service, project_id;
