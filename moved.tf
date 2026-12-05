# State-address history. Cloud SQL became optional (cloud_sql_connection_name
# may be null), so these singletons gained `count`. With Cloud SQL set they are
# the same objects at index [0]; these blocks make that a no-op for existing
# deployments instead of a destroy/create. Keep them: removing a moved block
# breaks upgrades for anyone who skipped the release that added it.

moved {
  from = random_password.db_password
  to   = random_password.db_password[0]
}

moved {
  from = google_secret_manager_secret.db_password
  to   = google_secret_manager_secret.db_password[0]
}

moved {
  from = google_secret_manager_secret_version.db_password
  to   = google_secret_manager_secret_version.db_password[0]
}

moved {
  from = google_secret_manager_secret.postgres_url
  to   = google_secret_manager_secret.postgres_url[0]
}

moved {
  from = google_secret_manager_secret_version.postgres_url
  to   = google_secret_manager_secret_version.postgres_url[0]
}

moved {
  from = google_secret_manager_secret_iam_member.dagster_postgres_url
  to   = google_secret_manager_secret_iam_member.dagster_postgres_url[0]
}

moved {
  from = google_project_iam_member.dagster_cloudsql_client
  to   = google_project_iam_member.dagster_cloudsql_client[0]
}
