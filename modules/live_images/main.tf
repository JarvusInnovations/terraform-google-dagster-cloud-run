# Reads the images Cloud Run resources run now, for images_from = "live"
# (../../images.tf). It reads and creates nothing else. A module of its own so
# offline tests can stand in for the reads (override_module) without spelling
# out the provider's whole schema.
#
# The provider's data sources fail with "<name> not found" when a resource does
# not exist: the root module reads only resources whose image input is null, and
# a consumer gives the image once to bootstrap.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.0"
    }
  }
}

variable "project_id" {
  description = "Project the resources are in"
  type        = string
}

variable "region" {
  description = "Region the resources are in"
  type        = string
}

variable "services" {
  description = "Cloud Run service names to read"
  type        = set(string)
  default     = []
}

variable "worker_pools" {
  description = "Cloud Run worker pool names to read"
  type        = set(string)
  default     = []
}

variable "jobs" {
  description = "Cloud Run Job names to read"
  type        = set(string)
  default     = []
}

data "google_cloud_run_v2_service" "this" {
  for_each = var.services

  project  = var.project_id
  location = var.region
  name     = each.key
}

data "google_cloud_run_v2_worker_pool" "this" {
  for_each = var.worker_pools

  project  = var.project_id
  location = var.region
  name     = each.key
}

data "google_cloud_run_v2_job" "this" {
  for_each = var.jobs

  project  = var.project_id
  location = var.region
  name     = each.key
}

output "services" {
  description = "Service name -> container name -> image, from each service's current template"
  value = {
    for k, s in data.google_cloud_run_v2_service.this : k => { for c in try(s.template[0].containers, []) : c.name => c.image }
  }
}

output "worker_pools" {
  description = "Worker pool name -> container name -> image, from each worker pool's current template"
  value = {
    for k, w in data.google_cloud_run_v2_worker_pool.this : k => { for c in try(w.template[0].containers, []) : c.name => c.image }
  }
}

output "jobs" {
  description = "Job name -> the image of its first container (null when it has none)"
  value = {
    for k, j in data.google_cloud_run_v2_job.this : k => try(j.template[0].template[0].containers[0].image, null)
  }
}
