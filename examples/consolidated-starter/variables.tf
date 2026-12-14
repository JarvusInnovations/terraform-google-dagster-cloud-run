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
  description = "Dagster webserver image (see kit/Containerfile webserver target)"
  type        = string
}

variable "daemon_image" {
  description = "Dagster daemon image (see kit/Containerfile daemon target)"
  type        = string
}

variable "iap_allowed_domain" {
  description = "Google Workspace domain for IAP-gated UI access; null keeps the webserver private"
  type        = string
  default     = null
}

variable "code_locations" {
  description = "Code locations — consolidated mode requires exactly one entry. No default: the code-server image is yours"
  type = map(object({
    image             = string
    module_name       = string
    port              = number
    run_worker_cpu    = string
    run_worker_memory = string
  }))
}

variable "deployment_mode" {
  description = "\"consolidated\" (always on) or \"on-demand\" (scale to zero when idle; demos)"
  type        = string
  default     = "consolidated"
}
