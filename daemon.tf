# Cloud Run Worker Pool for Dagster daemon
# Worker Pools are designed for continuous background work without HTTP endpoints

resource "google_cloud_run_v2_worker_pool" "daemon" {
  # Only created in split mode; consolidated mode runs the daemon as a sidecar
  count = local.is_split ? 1 : 0

  name     = "${var.name_prefix}-daemon"
  location = var.region
  project  = var.project_id

  # google_cloud_run_v2_worker_pool graduated to GA in 2025; Google
  # auto-promoted deployed pools' launch_stage. Match that here so
  # tofu doesn't try to downgrade it back to BETA.
  launch_stage = "GA"

  # Prevent accidental deletion
  deletion_protection = false

  labels = local.common_labels

  # Manual scaling - daemon needs exactly 1 instance
  scaling {
    scaling_mode          = "MANUAL"
    manual_instance_count = 1
  }

  template {
    service_account = google_service_account.dagster.email

    # Cloud SQL volume mount for Unix socket connection (only with Cloud SQL)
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
      name  = "daemon"
      image = local.daemon_image

      # Run Dagster daemon
      command = ["dagster-daemon", "run"]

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

      # Code server URLs for gRPC connections
      dynamic "env" {
        for_each = google_cloud_run_v2_service.code_server
        content {
          name  = "CODE_SERVER_HOST_${upper(env.key)}"
          value = trimprefix(env.value.uri, "https://")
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

      resources {
        limits = {
          cpu    = var.daemon_resources.cpu
          memory = var.daemon_resources.memory
        }
      }

      # Note: No liveness probe - dagster-daemon doesn't expose HTTP/TCP endpoints
      # Cloud Run's automatic restart policy handles daemon crashes
    }
  }

  # Ensure 100% of instances on latest revision
  instance_splits {
    type    = "INSTANCE_SPLIT_ALLOCATION_TYPE_LATEST"
    percent = 100
  }

  depends_on = [
    google_secret_manager_secret_iam_member.dagster_postgres_url,
    google_cloud_run_v2_service.code_server
  ]

  lifecycle {
    ignore_changes = [
      # API doesn't return scaling_mode, causes perpetual diff
      # See: https://github.com/hashicorp/terraform-provider-google/issues/25580
      scaling[0].scaling_mode
    ]
  }
}
