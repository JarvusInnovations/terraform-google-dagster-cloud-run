# Cloud Run jobs for Dagster run workers
# One job per code location, launched by CloudRunRunLauncher

resource "google_cloud_run_v2_job" "run_worker" {
  for_each = var.code_locations

  name     = "${var.name_prefix}-run-worker-${each.key}"
  location = var.region
  project  = var.project_id

  # Allow replacement during development
  deletion_protection = false

  labels = local.job_labels_code_server[each.key]

  template {
    template {
      # Use per-code-location service account for fine-grained IAM
      service_account = google_service_account.run_worker[each.key].email

      # No retries - Dagster handles run failure
      max_retries = 0

      # Job timeout
      timeout = "${var.run_timeout_seconds}s"

      # Cloud SQL volume mount (only with Cloud SQL)
      dynamic "volumes" {
        for_each = local.cloud_sql_instances
        content {
          name = "cloudsql"
          cloud_sql_instance {
            instances = [volumes.value]
          }
        }
      }

      containers {
        name  = "run-worker"
        image = local.code_location_images[each.key]

        # Command is set dynamically by CloudRunRunLauncher via overrides
        # Default command won't be used - launcher provides dagster api execute_run args

        # Mount Cloud SQL socket (only with Cloud SQL)
        dynamic "volume_mounts" {
          for_each = local.cloud_sql_instances
          content {
            name       = "cloudsql"
            mount_path = "/cloudsql"
          }
        }

        # Environment variables
        dynamic "env" {
          for_each = local.common_env
          content {
            name  = env.key
            value = env.value
          }
        }

        # Database connection URL from Secret Manager (includes password); Cloud SQL only
        dynamic "env" {
          for_each = local.postgres_secret_env
          content {
            name = env.key
            value_source {
              secret_key_ref {
                secret  = env.value
                version = "latest"
              }
            }
          }
        }

        # Consumer-declared secret-backed env vars (var.run_worker_secret_env).
        # Deliberately run-worker only: code servers introspect the asset graph
        # and shouldn't hold materialization credentials.
        dynamic "env" {
          for_each = var.run_worker_secret_env
          content {
            name = env.key
            value_source {
              secret_key_ref {
                secret  = env.value
                version = "latest"
              }
            }
          }
        }

        # GCS HMAC credentials for DuckDB/dbt-duckdb httpfs writes — see hmac.tf.
        # Env names come from var.hmac_env_names to match whatever the consumer's
        # profiles.yml reads via env_var().
        dynamic "env" {
          for_each = var.enable_dbt_hmac_keys ? {
            (var.hmac_env_names.key_id) = google_secret_manager_secret.dbt_gcs_hmac_key_id[each.key].secret_id
            (var.hmac_env_names.secret) = google_secret_manager_secret.dbt_gcs_hmac_secret[each.key].secret_id
          } : {}
          content {
            name = env.key
            value_source {
              secret_key_ref {
                secret  = env.value
                version = "latest"
              }
            }
          }
        }

        # Current image for Dagster to identify the code location image
        env {
          name  = "DAGSTER_CURRENT_IMAGE"
          value = local.code_location_images[each.key]
        }

        resources {
          limits = {
            cpu    = each.value.run_worker_cpu
            memory = each.value.run_worker_memory
          }
        }
      }
    }
  }

  depends_on = [
    google_secret_manager_secret_iam_member.run_worker_postgres_url,
    # Empty when enable_dbt_hmac_keys = false
    google_secret_manager_secret_iam_member.run_worker_hmac_key_id,
    google_secret_manager_secret_iam_member.run_worker_hmac_secret,
  ]

  # images_from = "live": a Job read live must run what its service runs (images.tf).
  lifecycle {
    precondition {
      condition     = local.live_job_agrees[local.run_worker_job_names[each.key]]
      error_message = "images_from = \"live\": a deploy stopped halfway. Job ${local.run_worker_job_names[each.key]} runs ${coalesce(lookup(local.live_jobs, local.run_worker_job_names[each.key], null), "nothing")} but ${local.code_server_holder[each.key]} runs ${coalesce(local.code_location_images[each.key], "nothing")}. Run the deploy workflow again (or for the last good commit, to roll back), or give code_locations[\"${each.key}\"].image to pin it."
    }
  }
}
