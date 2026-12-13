# Dagster Cloud Run Deployment Module
# Deploys Dagster to Google Cloud Run with:
# - Webserver (Cloud Run Service)
# - Daemon (Cloud Run Worker Pool)
# - Code Server (Cloud Run Service per code location)
# - Run Worker (Cloud Run Job per code location)

locals {
  # Labels applied to all resources
  common_labels = merge(var.labels, {
    managed-by = "terraform"
    component  = "dagster"
  })

  # Labels on every Cloud Run Job that runs an image input, so something other than Terraform
  # (a deploy workflow) can find the jobs to roll with a label filter instead of a list of names:
  # dagster-deployment is name_prefix (unique per instance in a project), dagster-image is the image
  # input the job runs, and code-server jobs also carry their code location's key.
  job_labels_webserver = merge(local.common_labels, {
    dagster-deployment = var.name_prefix
    dagster-image      = "webserver"
  })
  job_labels_code_server = {
    for k in keys(var.code_locations) : k => merge(local.common_labels, {
      dagster-deployment    = var.name_prefix
      dagster-image         = "code-server"
      dagster-code-location = k
    })
  }

  # Deployment topology toggles (see var.deployment_mode)
  is_consolidated = var.deployment_mode == "consolidated"
  is_ondemand     = var.deployment_mode == "on-demand"
  is_split        = var.deployment_mode == "split"

  # "consolidated" and "on-demand" share the identical single-instance topology
  # (webserver + daemon + code server in one Service); they differ only in the
  # scaling floor: consolidated pins min=1 (always on), on-demand sets min=0
  # (scales to zero when idle, cold-starts on the next UI visit).
  uses_single_instance = local.is_consolidated || local.is_ondemand

  # Consolidated/on-demand co-locate a single code location. Pick the (only) entry.
  consolidated_location_key = try(keys(var.code_locations)[0], null)
  consolidated_location     = try(var.code_locations[local.consolidated_location_key], null)

  # The Service that carries the webserver ingress, used to wire IAP, the public
  # invoker, and the custom domain mapping in every mode. Splats + one() stay safe
  # when the non-active resource has count = 0.
  webserver_service_name = local.uses_single_instance ? one(google_cloud_run_v2_service.consolidated[*].name) : one(google_cloud_run_v2_service.webserver[*].name)
  webserver_service_uri  = local.uses_single_instance ? one(google_cloud_run_v2_service.consolidated[*].uri) : one(google_cloud_run_v2_service.webserver[*].uri)

  # Use provided logs bucket or create one
  logs_bucket_name = var.logs_bucket_name != null ? var.logs_bucket_name : google_storage_bucket.logs[0].name

  # Run storage. Cloud SQL is optional: with no connection name the module
  # creates nothing SQL-related (see database.tf, secrets.tf, iam.tf) and the
  # images' dagster.yaml configures a storage backend that needs no database.
  # var.use_cloud_sql exists because count/for_each need a value known at
  # plan time, and a connection name from a resource created in the same
  # apply is not.
  uses_cloud_sql  = var.use_cloud_sql != null ? var.use_cloud_sql : var.cloud_sql_connection_name != null
  manage_database = coalesce(var.manage_database, local.uses_cloud_sql)

  # Database connection string for Unix socket
  # Cloud Run mounts Cloud SQL at /cloudsql/{connection_name}
  db_socket_path = local.uses_cloud_sql ? try("/cloudsql/${var.cloud_sql_connection_name}", null) : null

  # Secret-backed DAGSTER_POSTGRES_URL env (env name -> secret ID), empty without
  # Cloud SQL. Every component and the run-worker Job iterate this.
  postgres_secret_env = local.uses_cloud_sql ? {
    DAGSTER_POSTGRES_URL = one(google_secret_manager_secret.postgres_url[*].secret_id)
  } : {}

  # Cloud SQL connection names for the managed socket volume (split-mode
  # resources and run workers); empty without Cloud SQL.
  cloud_sql_instances = local.uses_cloud_sql ? [var.cloud_sql_connection_name] : []

  # Optional state bucket for object-storage run storage (see storage.tf)
  state_bucket_create = try(var.state_bucket.create, false)
  state_bucket_name = (
    var.state_bucket == null ? null :
    local.state_bucket_create ? one(google_storage_bucket.state[*].name) :
    var.state_bucket.name
  )
  state_env = merge(
    local.state_bucket_name != null ? { DAGSTER_STATE_BUCKET = local.state_bucket_name } : {},
    try(var.state_bucket.prefix, null) != null ? { DAGSTER_STATE_PREFIX = var.state_bucket.prefix } : {},
  )

  # On-demand daemon switch (var.ondemand_daemon). Outside on-demand the daemon
  # always runs; a non-default value there fails a precondition in iam.tf.
  runs_daemon_sidecar = !(local.is_ondemand && var.ondemand_daemon == "none")

  # Single-instance billing: always-allocated CPU (cpu_idle = false) exists for
  # the daemon sidecar; without it, request-based billing (see consolidated.tf).
  consolidated_cpu_idle = !local.runs_daemon_sidecar

  # HMAC secret IDs predate name_prefix and were never prefixed; keep them
  # unprefixed at the default so existing secrets are not renamed.
  hmac_secret_prefix = var.name_prefix == "dagster" ? "dbt-gcs-hmac" : "${var.name_prefix}-dbt-gcs-hmac"

  # Common environment variables for all Dagster components
  # Note: Database connection is via DAGSTER_POSTGRES_URL secret (includes socket path)
  # Note: Run worker job names go in the consumer's dagster.yaml run-launcher config
  # (see kit/ templates; Permissive config doesn't resolve env vars)
  # Consumer-domain variables (bucket names, secret IDs the app resolves itself)
  # come in through var.extra_env — the module defines only Dagster-generic ones.
  common_env = merge(
    {
      GCP_PROJECT_ID      = var.project_id
      GCP_REGION          = var.region
      DAGSTER_HOME        = "/opt/dagster/dagster_home"
      DAGSTER_LOGS_BUCKET = local.logs_bucket_name
    },
    local.state_env,
    var.extra_env
  )
}

# Note: Dagster config files are baked into container images at build time
# with environment variable placeholders. All values passed via env vars.
