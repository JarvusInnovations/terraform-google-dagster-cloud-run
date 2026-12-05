# Optional logs bucket (created only if logs_bucket_name not provided)
resource "google_storage_bucket" "logs" {
  count = var.logs_bucket_name == null ? 1 : 0

  name                        = "${var.name_prefix}-logs-${var.project_id}"
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  labels = local.common_labels

  # Delete logs after 30 days
  lifecycle_rule {
    condition {
      age = 30
    }
    action {
      type = "Delete"
    }
  }

  versioning {
    enabled = false
  }
}

# Optional state bucket for storage backends that keep Dagster state in object
# storage (var.state_bucket with create = true). It holds run history, so unlike
# the logs bucket it has NO lifecycle delete rule and force_destroy is off.
resource "google_storage_bucket" "state" {
  count = local.state_bucket_create ? 1 : 0

  name                        = coalesce(var.state_bucket.name, "${var.name_prefix}-state-${var.project_id}")
  location                    = var.region
  project                     = var.project_id
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  labels = local.common_labels
}
