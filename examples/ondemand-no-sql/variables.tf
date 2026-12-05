variable "project_id" {
  description = "GCP project to deploy into"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
  default     = "us-central1"
}

variable "webserver_image" {
  description = "Dagster webserver image, with the object-storage backend installed and configured in its dagster.yaml"
  type        = string
}

variable "daemon_image" {
  description = "Dagster daemon image (same dagster.yaml as the webserver)"
  type        = string
}

variable "iap_allowed_domain" {
  description = "Google Workspace domain for IAP-gated UI access; null keeps the webserver private"
  type        = string
  default     = null
}

variable "code_locations" {
  description = "Code locations — on-demand mode requires exactly one entry"
  type = map(object({
    image             = string
    module_name       = string
    port              = number
    run_worker_cpu    = string
    run_worker_memory = string
  }))
  default = {
    pipeline = {
      image             = "us-docker.pkg.dev/EXAMPLE/EXAMPLE/dagster-code-server:latest"
      module_name       = "my_pipeline.definitions"
      port              = 3030
      run_worker_cpu    = "1"
      run_worker_memory = "2Gi"
    }
  }
}

variable "ondemand_daemon" {
  description = "\"sidecar\" (schedules/sensors while up) or \"none\" (no daemon; default run coordinator required)"
  type        = string
  default     = "sidecar"
}

variable "wake_schedules" {
  description = "Cron strings at which Cloud Scheduler wakes the instance, each a few minutes before a Dagster schedule (e.g. \"55 5 * * *\" for a 6:00 schedule)"
  type        = list(string)
  default     = []
}

variable "wake_time_zone" {
  description = "Time zone for wake_schedules"
  type        = string
  default     = "Etc/UTC"
}
