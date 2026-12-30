# Logging for network cost attribution (optional)

The views in this folder attribute network cost from billing alone. They show which project, SKU and resource (VM, bucket, NAT gateway, load balancer) a cost came from, and when (file 05, by hour).

Billing can't say **who or what started a transfer**, such as a principal, a GKE workload or a destination. Logs can. This guide lists what to turn on, in two tiers, and how to centralize the logs so the optional part of file 05 can join them with billing.

Nothing here is needed to use the rest of the pack.

## What each log source answers

| Source | Answers | Cost | Default |
| :--- | :--- | :--- | :--- |
| **BigQuery job history** (`INFORMATION_SCHEMA.JOBS*`) | Who ran the queries, loads and copies behind BigQuery data-transfer charges | Free | Always on (file 05 uses it) |
| **Admin Activity audit logs** | Who created or changed resources: VMs, buckets, transfer jobs, replication settings, firewall and routing changes | Free | Always on, kept in each project |
| **VPC Flow Logs** | Which VM or GKE workload sent traffic, where it went (zone, region, internet) and roughly how many bytes. Covers inter-zone, inter-region and internet egress | Billed by volume: generation plus Cloud Logging ingestion | Off |
| **Cloud Storage Data Access logs** (DATA_READ) | Which principal read objects (for example a large download) | Billed by volume (Cloud Logging ingestion) | Off; turned on per service and project, not per bucket |
| **Cloud Storage usage logs** | Per-bucket requests with bytes sent and client IP, but no identity | Storage of the log files | Off; turned on per bucket |
| **Load balancer request logs** | Requests and response bytes per backend | Billed by volume | Off; turned on per backend service, with a sample rate |

## Tier 1: centralize what's already on (free logs, normal storage)

Admin Activity audit logs already exist in every project, but each project keeps its own. To query them with billing in BigQuery, copy them to one place without changing where they're kept today:

1. **A log bucket with Log Analytics** in a central project, in the same location as the billing data:

   ```bash
   gcloud logging buckets create central-cost-logs --project=<central project> \
     --location=us --enable-analytics --retention-days=30
   ```

2. **A non-intercepting aggregated sink** at the organization or a folder. It copies the logs; the source projects still keep theirs. This needs Logs Configuration Writer (`roles/logging.configWriter`) there.

   ```bash
   gcloud logging sinks create cost-attribution-sink \
     logging.googleapis.com/projects/<central project>/locations/us/buckets/central-cost-logs \
     --organization=<organization ID> --include-children \
     --log-filter='log_id("cloudaudit.googleapis.com/activity")'
   ```

   Then give the sink's writer identity (printed by the command) Logs Bucket Writer (`roles/logging.bucketWriter`) on the central project.

3. **A linked BigQuery dataset** on the bucket, which exposes the view `_AllLogs`:

   ```bash
   gcloud logging links create central_cost_logs --bucket=central-cost-logs --location=us --project=<central project>
   ```

   Linked datasets are read-only and don't copy data. Log Analytics only contains entries routed after the bucket was upgraded, so history starts now.

4. **File 05:** set `{{LOG_DATASET}}` to `<central project>.central_cost_logs` and uncomment its optional section.

## Tier 2: turn on targeted, billed sources

Start small and widen only if Tier 1 plus billing isn't enough. The aim is to cover the networks and projects behind most of the network cost: rank them with file 04 first.

- **VPC Flow Logs** on the subnets carrying most of the cross-zone, cross-region and internet traffic. Use 15-minute aggregation and 0.25 sampling to keep volume down. Include metadata, which adds GKE Pod and workload names:

  ```bash
  gcloud compute networks subnets update <subnet> --region=<region> --enable-flow-logs \
    --logging-aggregation-interval=interval-15-min --logging-flow-sampling=0.25 --logging-metadata=include-all
  ```

  Add `log_id("compute.googleapis.com/vpc_flows")` to the sink filter.
  - Sampled bytes are estimates, and Google says they aren't for cost accounting. File 05 uses them only as weights to split billed cost across sources and destinations.
  - Traffic from Pods to the internet shows the node, not the Pod.
- **Cloud Storage Data Access logs** (DATA_READ) in the projects of the buckets with the largest egress, from the Audit Logs page in IAM & Admin. They can't be limited to one bucket, so check volume after a day.
  - Add `log_id("cloudaudit.googleapis.com/data_access") AND protoPayload.serviceName="storage.googleapis.com"` to the sink filter.
  - For bytes and client IPs per bucket without identities, Cloud Storage usage logs are the cheaper option.
- **Load balancer logging** on the top backend services by network cost, with a low sample rate (for example 0.1): `gcloud compute backend-services update <name> --enable-logging --logging-sample-rate=0.1`.

## Cost notes

- Admin Activity audit logs are free to generate. Copying them to a second bucket is billed like other Cloud Logging storage. Their volume is small.
- VPC Flow Logs, Data Access logs and load balancer logs are billed by volume. Check the current Cloud Logging and Network Intelligence pricing pages before turning them on.
- Watch the first day's ingestion in Logging > Log storage, and tighten the sampling or filters if needed.
- If flow-log volume becomes large, route those logs to a BigQuery dataset with their own sink instead of the Log Analytics bucket. File 05's optional queries are written for the Log Analytics linked dataset (`_AllLogs`, with `json_payload` as JSON). A BigQuery sink writes one table per log, with the payload as `jsonPayload` struct columns, so both the table names and the field paths change (file 05's section B header shows how).

## Who does what

| Step | Who | Approval |
| :--- | :--- | :--- |
| Central bucket, Log Analytics, linked dataset | An owner of the central project | Usually none |
| Organization or folder sink | Logging admin at the organization or folder (`roles/logging.configWriter`) | Often a change request |
| VPC Flow Logs, Data Access logs, load balancer logging | Network or project owners | Usually a change request, since they add cost |
