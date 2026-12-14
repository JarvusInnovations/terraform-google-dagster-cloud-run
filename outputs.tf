# Webserver outputs
output "deployment_mode" {
  description = "Active Dagster deployment topology (split, consolidated, or on-demand)"
  value       = var.deployment_mode
}

output "webserver_url" {
  description = "URL of the Dagster webserver (Cloud Run URL)"
  value       = local.webserver_service_uri
}

output "webserver_service_name" {
  description = "Name of the Cloud Run service serving the Dagster webserver"
  value       = local.webserver_service_name
}

output "webserver_iap_url" {
  description = "IAP-protected custom domain URL for Dagster webserver"
  value       = var.custom_domain != null ? "https://${var.custom_domain}" : null
}

output "webserver_iap_enabled" {
  description = "Whether IAP is enabled on the webserver"
  value       = var.iap_allowed_domain != null
}

# Service account outputs
output "dagster_service_account_email" {
  description = "Email of the primary Dagster service account"
  value       = google_service_account.dagster.email
}

output "run_worker_service_account_emails" {
  description = "Map of code location names to run worker service account emails"
  value       = { for k, v in google_service_account.run_worker : k => v.email }
}

# Code server outputs
output "code_server_urls" {
  description = "Map of code location names to code server URLs"
  value       = { for k, v in google_cloud_run_v2_service.code_server : k => v.uri }
}

# Run worker job outputs
output "run_worker_job_names" {
  description = "Map of code location names to run worker Cloud Run job names"
  value       = { for k, v in google_cloud_run_v2_job.run_worker : k => v.name }
}

# Database outputs
output "database_name" {
  description = "Name of the Dagster database"
  # Falls back to var.db_name in external mode (manage_database = false),
  # where the database is provisioned by the shared-instance root. Null
  # without Cloud SQL.
  value = local.uses_cloud_sql ? coalesce(one(google_sql_database.dagster[*].name), var.db_name) : null
}

# Logs bucket output
output "logs_bucket_name" {
  description = "Name of the GCS bucket for Dagster compute logs"
  value       = local.logs_bucket_name
}

# State bucket output
output "state_bucket_name" {
  description = "Name of the state bucket (var.state_bucket), or null when unset"
  value       = local.state_bucket_name
}

# Wake invoker output
output "wake_service_account_email" {
  description = "Email of the service account that wakes the on-demand service (wake_schedules jobs and bucket sensors' wake pushes), or null when neither needs it"
  value       = one(google_service_account.wake[*].email)
}

# Bucket sensor outputs
output "bucket_sensor_topics" {
  description = "Map of bucket sensor names to the Pub/Sub topic IDs their buckets notify"
  value       = { for k, v in google_pubsub_topic.bucket_sensor : k => v.id }
}

output "bucket_sensor_subscriptions" {
  description = "Map of bucket sensor names to the pull subscription paths their sensors read (also injected as DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<UPPERCASED_NAME>)"
  value       = { for k, v in google_pubsub_subscription.bucket_sensor : k => v.id }
}

# Schedule outputs
output "schedule_tick_job_names" {
  description = "Map of code location names to the Cloud Run Job that fires their schedules (var.schedules)"
  value       = { for k, v in google_cloud_run_v2_job.schedule_tick : k => v.name }
}

output "schedule_scheduler_job_names" {
  description = "Map of schedule names to the names of their Cloud Scheduler jobs, one per cron"
  value = {
    for k in keys(var.schedules) : k => sort([
      for jk, j in google_cloud_scheduler_job.schedule : j.name if local.schedule_jobs[jk].schedule == k
    ])
  }
}

output "schedule_invoker_service_account_email" {
  description = "Email of the service account Cloud Scheduler runs the tick Jobs as, or null without schedules"
  value       = one(google_service_account.schedule_invoker[*].email)
}

output "images" {
  description = "The image each image input is planned with, whether it was given (source = \"given\") or read from what runs (source = \"live\", images_from = \"live\"), and the Cloud Run resources that carry it."
  value = {
    webserver_image = {
      image  = local.webserver_image
      source = var.webserver_image != null ? "given" : "live"
      resources = concat(
        [local.webserver_holder],
        [for j in google_cloud_run_v2_job.wake : "job ${j.name}"],
      )
    }
    daemon_image = {
      image     = local.daemon_used ? local.daemon_image : null
      source    = !local.daemon_used ? null : var.daemon_image != null ? "given" : "live"
      resources = local.daemon_used ? [local.daemon_holder] : []
    }
    code_locations = {
      for k, v in var.code_locations : k => {
        image  = local.code_location_images[k]
        source = v.image != null ? "given" : "live"
        resources = concat(
          [local.code_server_holder[k], "job ${var.name_prefix}-run-worker-${k}"],
          contains(local.schedule_locations, k) ? ["job ${var.name_prefix}-tick-${k}"] : [],
        )
      }
    }
  }
}

output "cloud_run_jobs_by_image" {
  description = "The Cloud Run Jobs that run each image input, so a roll made outside Terraform can move all of them: webserver_image -> the wake Job (behind IAP with wake_schedules); code_locations[<key>].image -> that location's run-worker Job and its schedule tick Job. Services are not listed (webserver_service_name, and the daemon and code-server services in split)."
  value = {
    webserver_image = [for j in google_cloud_run_v2_job.wake : j.name]
    code_locations = {
      for k, v in google_cloud_run_v2_job.run_worker : k => concat(
        [v.name],
        [for t in google_cloud_run_v2_job.schedule_tick : t.name if t.name == "${var.name_prefix}-tick-${k}"],
      )
    }
  }
}

# Deploy identity outputs (var.deploy_identity): the two values a calling
# deploy workflow needs.
output "deploy_workload_identity_provider" {
  description = "Full name of the deploy identity's Workload Identity Federation provider (projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/github), the reusable deploy workflow's workload_identity_provider input. Null without deploy_identity."
  value       = one(google_iam_workload_identity_pool_provider.deploy[*].name)
}

output "deploy_service_account_email" {
  description = "Email of the deploy service account, the reusable deploy workflow's service_account input. Null without deploy_identity."
  value       = one(google_service_account.deploy[*].email)
}
