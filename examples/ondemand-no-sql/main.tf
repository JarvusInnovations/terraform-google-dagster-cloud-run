# Scale-to-zero Dagster with no SQL database — the "nothing at rest" rung.
# Same single-instance topology as consolidated-starter in on-demand mode, but
# run storage is a storage backend that keeps Dagster state in object storage
# (your images' dagster.yaml configures it), so there is no Cloud SQL instance,
# no proxy sidecar and no Postgres secret. At idle the deployment costs only
# the objects it stores.
#
# The module creates a private state bucket and hands its name to every
# container and run worker as DAGSTER_STATE_BUCKET (and DAGSTER_STATE_PREFIX).
# Optional wake_schedules let schedules fire without anyone opening the UI, and
# a bucket sensor (my_pipeline/definitions.py) starts a run when a file lands.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.0"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = ">= 7.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

module "dagster" {
  source = "../.." # registry consumers: JarvusInnovations/dagster-cloud-run/google

  project_id = var.project_id
  region     = var.region

  # No cloud_sql_connection_name: nothing Cloud SQL-related is created.
  deployment_mode = "on-demand"

  # A private bucket for run storage: uniform access, public access
  # prevention, no lifecycle delete rule. Pass { name = "..." } instead to
  # use a bucket you already have.
  state_bucket = {
    create = true
    prefix = "dagster"
  }

  # "sidecar" keeps schedules/sensors working while the instance is up;
  # "none" drops the daemon (default run coordinator required).
  ondemand_daemon = var.ondemand_daemon

  # Wake the instance a few minutes before each schedule's cron time.
  wake_schedules = var.wake_schedules
  wake_time_zone = var.wake_time_zone

  # Generated: `python -m bucket_sensor export` writes these from the
  # definitions into bucket_sensors.auto.tfvars.json (see README.md).
  bucket_sensors = var.bucket_sensors

  webserver_image = var.webserver_image
  daemon_image    = var.daemon_image
  code_locations  = var.code_locations

  # Private by default: grant roles/run.invoker to whoever should reach the UI,
  # or set iap_allowed_domain for IAP.
  iap_allowed_domain = var.iap_allowed_domain
  public_ingress     = false
}

output "webserver_url" {
  value = module.dagster.webserver_url
}

output "state_bucket_name" {
  value = module.dagster.state_bucket_name
}

output "bucket_sensor_subscriptions" {
  value = module.dagster.bucket_sensor_subscriptions
}

output "run_worker_job_names" {
  description = "Wire these into dagster.yaml's run-launcher job_name_by_code_location."
  value       = module.dagster.run_worker_job_names
}
