# Primary Dagster service account (webserver, daemon, code server)
resource "google_service_account" "dagster" {
  account_id   = var.name_prefix
  display_name = "Dagster Service Account"
  description  = "Service account for Dagster webserver, daemon, and code servers"
  project      = var.project_id

  # Cross-input checks. OpenTofu < 1.8 cannot reference other variables in a
  # variable validation, so they live here: this resource exists in every
  # configuration, and a failed precondition stops the plan.
  lifecycle {
    precondition {
      condition     = local.uses_cloud_sql == (var.cloud_sql_connection_name != null)
      error_message = "use_cloud_sql conflicts with cloud_sql_connection_name: use_cloud_sql = true requires a connection name, and use_cloud_sql = false requires it to be null."
    }
    precondition {
      condition     = local.uses_cloud_sql || var.manage_database != true
      error_message = "manage_database = true requires cloud_sql_connection_name. Leave manage_database unset (or false) when running without Cloud SQL."
    }
    precondition {
      condition     = local.uses_cloud_sql || var.db_password == null
      error_message = "db_password is set but cloud_sql_connection_name is null. db_password only applies to a Cloud SQL database."
    }
    precondition {
      condition     = local.is_ondemand || var.ondemand_daemon == "sidecar"
      error_message = "ondemand_daemon = \"${var.ondemand_daemon}\" only applies to deployment_mode = \"on-demand\"; deployment_mode is \"${var.deployment_mode}\"."
    }
    precondition {
      condition     = length(var.wake_schedules) == 0 || (local.is_ondemand && var.ondemand_daemon == "sidecar")
      error_message = "wake_schedules requires deployment_mode = \"on-demand\" with ondemand_daemon = \"sidecar\": other modes are always up, and without the daemon there is nothing to wake for."
    }
    precondition {
      condition     = length(var.bucket_sensors) == 0 || local.runs_daemon_sidecar
      error_message = "bucket_sensors requires the daemon: with ondemand_daemon = \"none\" nothing would evaluate the sensors. Remove the bucket sensors or set ondemand_daemon = \"sidecar\"."
    }
    precondition {
      condition     = alltrue([for s in values(local.bucket_sensors) : contains(keys(var.code_locations), coalesce(s.code_location, "-"))])
      error_message = "Every bucket_sensors entry needs a code_location that is a key of code_locations (it may be omitted only when there is exactly one code location). Re-run the kit's export with the right --code-location."
    }
    precondition {
      condition     = alltrue([for s in values(local.schedules) : contains(keys(var.code_locations), coalesce(s.code_location, "-"))])
      error_message = "Every schedules entry needs a code_location that is a key of code_locations (it may be omitted only when there is exactly one code location). Re-run the kit's export with the right --code-location."
    }
    precondition {
      condition = local.images_live || (
        var.webserver_image != null &&
        (var.daemon_image != null || !local.daemon_used) &&
        alltrue([for v in values(var.code_locations) : v.image != null])
      )
      error_message = "With images_from = \"inputs\" (the default) every image input is required: webserver_image, daemon_image (unless on-demand with ondemand_daemon = \"none\") and each code_locations entry's image. To read null images from what the instance runs, set images_from = \"live\"."
    }
    precondition {
      condition     = length(local.live_missing) == 0
      error_message = "images_from = \"live\": nothing running to read ${join(", ", local.live_missing)} from. Give that image once, to bootstrap; after that leave it null."
    }
  }
}

# Per-code-location run worker service accounts
resource "google_service_account" "run_worker" {
  for_each = var.code_locations

  account_id   = "${var.name_prefix}-rw-${each.key}"
  display_name = "Dagster Run Worker - ${each.key}"
  description  = "Service account for Dagster run workers in ${each.key} code location"
  project      = var.project_id
}

# Cloud Run admin for launching run jobs
resource "google_project_iam_member" "dagster_run_developer" {
  project = var.project_id
  role    = "roles/run.developer"
  member  = "serviceAccount:${google_service_account.dagster.email}"
}

# Allow primary SA to act as run worker SAs when launching jobs
resource "google_service_account_iam_member" "dagster_can_impersonate_run_workers" {
  for_each = google_service_account.run_worker

  service_account_id = each.value.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.dagster.email}"
}

# Secret Manager access for primary SA (postgres URL with connection string;
# Cloud SQL only)
resource "google_secret_manager_secret_iam_member" "dagster_postgres_url" {
  count = local.uses_cloud_sql ? 1 : 0

  secret_id = google_secret_manager_secret.postgres_url[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.dagster.email}"
  project   = var.project_id
}

# Secret Manager access for run workers (postgres URL with connection string)
resource "google_secret_manager_secret_iam_member" "run_worker_postgres_url" {
  for_each = local.uses_cloud_sql ? google_service_account.run_worker : {}

  secret_id = google_secret_manager_secret.postgres_url[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${each.value.email}"
  project   = var.project_id
}

# GCS access for primary SA (logs bucket)
resource "google_storage_bucket_iam_member" "dagster_logs" {
  bucket = local.logs_bucket_name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.dagster.email}"
}

# Logs bucket metadata access for primary SA (GCSComputeLogManager needs storage.buckets.get)
resource "google_storage_bucket_iam_member" "dagster_logs_reader" {
  bucket = local.logs_bucket_name
  role   = "roles/storage.legacyBucketReader"
  member = "serviceAccount:${google_service_account.dagster.email}"
}

# Logs bucket access for run workers
resource "google_storage_bucket_iam_member" "run_worker_logs" {
  for_each = google_service_account.run_worker

  bucket = local.logs_bucket_name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${each.value.email}"
}

# Logs bucket metadata access for run workers (GCSComputeLogManager needs storage.buckets.get)
resource "google_storage_bucket_iam_member" "run_worker_logs_reader" {
  for_each = google_service_account.run_worker

  bucket = local.logs_bucket_name
  role   = "roles/storage.legacyBucketReader"
  member = "serviceAccount:${each.value.email}"
}

# Consumer-declared bucket grants (var.bucket_grants).
# Keys are the consumer's stable labels; run-worker grants are keyed
# "<grant-label>:<code-location>" so both dimensions stay addressable.
resource "google_storage_bucket_iam_member" "dagster_bucket" {
  for_each = { for k, g in var.bucket_grants : k => g if g.dagster_role != null }

  bucket = each.value.bucket
  role   = each.value.dagster_role
  member = "serviceAccount:${google_service_account.dagster.email}"
}

resource "google_storage_bucket_iam_member" "run_worker_bucket" {
  for_each = {
    for pair in setproduct(
      [for k, g in var.bucket_grants : k if g.run_worker_role != null],
      keys(var.code_locations)
      ) : "${pair[0]}:${pair[1]}" => {
      bucket   = var.bucket_grants[pair[0]].bucket
      role     = var.bucket_grants[pair[0]].run_worker_role
      location = pair[1]
    }
  }

  bucket = each.value.bucket
  role   = each.value.role
  member = "serviceAccount:${google_service_account.run_worker[each.value.location].email}"
}

# Cloud SQL client role for service accounts (required for socket connections)
resource "google_project_iam_member" "dagster_cloudsql_client" {
  count = local.uses_cloud_sql ? 1 : 0

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.dagster.email}"
}

resource "google_project_iam_member" "run_worker_cloudsql_client" {
  for_each = local.uses_cloud_sql ? google_service_account.run_worker : {}

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${each.value.email}"
}

# State bucket object access (var.state_bucket): read/create/delete objects.
resource "google_storage_bucket_iam_member" "dagster_state" {
  count = var.state_bucket != null ? 1 : 0

  bucket = local.state_bucket_name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${google_service_account.dagster.email}"
}

resource "google_storage_bucket_iam_member" "run_worker_state" {
  for_each = var.state_bucket != null ? google_service_account.run_worker : {}

  bucket = local.state_bucket_name
  role   = "roles/storage.objectUser"
  member = "serviceAccount:${each.value.email}"
}

# Consumer-declared Secret Manager grants (var.secret_grants).
resource "google_secret_manager_secret_iam_member" "dagster_secret" {
  for_each = { for k, g in var.secret_grants : k => g if g.dagster }

  secret_id = each.value.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.dagster.email}"
  project   = var.project_id
}

resource "google_secret_manager_secret_iam_member" "run_worker_secret" {
  for_each = {
    for pair in setproduct(
      [for k, g in var.secret_grants : k if g.run_worker],
      keys(var.code_locations)
      ) : "${pair[0]}:${pair[1]}" => {
      secret_id = var.secret_grants[pair[0]].secret_id
      location  = pair[1]
    }
  }

  secret_id = each.value.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run_worker[each.value.location].email}"
  project   = var.project_id
}
