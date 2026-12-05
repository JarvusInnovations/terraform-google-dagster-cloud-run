# Create database in the provided Cloud SQL instance (skipped without Cloud SQL,
# and in external mode — the shared-instance root provisions the tenant
# database itself)
resource "google_sql_database" "dagster" {
  count = local.uses_cloud_sql && local.manage_database ? 1 : 0

  name     = var.db_name
  instance = local.cloud_sql_instance_name
  project  = var.project_id
}

# Create database user (skipped in external mode; API-created users join
# cloudsqlsuperuser, which would pierce shared-instance tenant isolation)
resource "google_sql_user" "dagster" {
  count = local.uses_cloud_sql && local.manage_database ? 1 : 0

  name     = var.db_user
  instance = local.cloud_sql_instance_name
  password = random_password.db_password[0].result
  project  = var.project_id

  deletion_policy = "ABANDON"
}

# Local to extract instance name from connection name
locals {
  # Connection name format: project:region:instance (null without Cloud SQL)
  # try(): on a use_cloud_sql/connection-name conflict, leave the explanation
  # to the precondition on google_service_account.dagster.
  cloud_sql_instance_name = local.uses_cloud_sql ? try(element(split(":", var.cloud_sql_connection_name), 2), null) : null
}
