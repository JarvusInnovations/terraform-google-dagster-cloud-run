# Postgres credentials and connection URL. Only created with Cloud SQL
# (var.cloud_sql_connection_name set); see moved.tf for the address history.

# Database password - randomly generated, unless supplied externally
# (manage_database = false / shared-instance tenancy)
resource "random_password" "db_password" {
  count = local.uses_cloud_sql ? 1 : 0

  length           = 32
  special          = true
  override_special = "_-" # Conservative set safe for connection strings
}

locals {
  effective_db_password = var.db_password != null ? var.db_password : one(random_password.db_password[*].result)
}

# Store database password in Secret Manager
resource "google_secret_manager_secret" "db_password" {
  count = local.uses_cloud_sql ? 1 : 0

  secret_id = "${var.name_prefix}-db-password"
  project   = var.project_id

  labels = local.common_labels

  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "db_password" {
  count = local.uses_cloud_sql ? 1 : 0

  secret      = google_secret_manager_secret.db_password[0].id
  secret_data = local.effective_db_password
}

# Full PostgreSQL connection URL for Unix socket connections
# Format: postgresql://user:pass@/dbname?host=/cloudsql/connection
resource "google_secret_manager_secret" "postgres_url" {
  count = local.uses_cloud_sql ? 1 : 0

  secret_id = "${var.name_prefix}-postgres-url"
  project   = var.project_id

  labels = local.common_labels

  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "postgres_url" {
  count = local.uses_cloud_sql ? 1 : 0

  secret      = google_secret_manager_secret.postgres_url[0].id
  secret_data = "postgresql://${var.db_user}:${local.effective_db_password}@/${var.db_name}?host=${local.db_socket_path}"
}
