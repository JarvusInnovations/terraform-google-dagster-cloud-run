# Offline tests (mocked providers, no credentials): with Cloud SQL set and the
# new inputs at their defaults, the module keeps today's resource set, names,
# containers and env.

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
}
mock_provider "google-beta" {}
mock_provider "random" {}

variables {
  project_id                = "example-project"
  region                    = "us-central1"
  cloud_sql_connection_name = "example-project:us-central1:dagster"
  webserver_image           = "example.invalid/webserver:1"
  daemon_image              = "example.invalid/daemon:1"
  code_locations = {
    pipeline = {
      image             = "example.invalid/code:1"
      module_name       = "pipeline.definitions"
      port              = 3030
      run_worker_cpu    = "1"
      run_worker_memory = "2Gi"
    }
  }
}

run "split_with_sql_keeps_resource_set_and_names" {
  command = plan

  assert {
    condition = (
      length(google_sql_database.dagster) == 1 &&
      length(google_sql_user.dagster) == 1 &&
      length(random_password.db_password) == 1 &&
      length(google_secret_manager_secret.db_password) == 1 &&
      length(google_secret_manager_secret_version.db_password) == 1 &&
      length(google_secret_manager_secret.postgres_url) == 1 &&
      length(google_secret_manager_secret_version.postgres_url) == 1 &&
      length(google_secret_manager_secret_iam_member.dagster_postgres_url) == 1 &&
      length(google_secret_manager_secret_iam_member.run_worker_postgres_url) == 1 &&
      length(google_project_iam_member.dagster_cloudsql_client) == 1 &&
      length(google_project_iam_member.run_worker_cloudsql_client) == 1
    )
    error_message = "With Cloud SQL set, every Cloud SQL resource must still be created."
  }

  assert {
    condition = (
      google_sql_database.dagster[0].instance == "dagster" &&
      google_secret_manager_secret.db_password[0].secret_id == "dagster-db-password" &&
      google_secret_manager_secret.postgres_url[0].secret_id == "dagster-postgres-url" &&
      google_service_account.dagster.account_id == "dagster" &&
      google_service_account.run_worker["pipeline"].account_id == "dagster-rw-pipeline" &&
      google_cloud_run_v2_service.webserver[0].name == "dagster-webserver" &&
      google_cloud_run_v2_worker_pool.daemon[0].name == "dagster-daemon" &&
      google_cloud_run_v2_service.code_server["pipeline"].name == "dagster-code-server-pipeline" &&
      google_cloud_run_v2_job.run_worker["pipeline"].name == "dagster-run-worker-pipeline" &&
      google_storage_bucket.logs[0].name == "dagster-logs-example-project" &&
      google_storage_bucket.logs[0].public_access_prevention == "enforced"
    )
    error_message = "Default name_prefix must reproduce the historical resource names."
  }

  assert {
    condition = (
      length(google_cloud_run_v2_service.webserver[0].template[0].volumes) == 1 &&
      length(google_cloud_run_v2_worker_pool.daemon[0].template[0].volumes) == 1 &&
      length(google_cloud_run_v2_service.code_server["pipeline"].template[0].volumes) == 1 &&
      length(google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].volumes) == 1 &&
      google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].volumes[0].cloud_sql_instance[0].instances == tolist(["example-project:us-central1:dagster"])
    )
    error_message = "Split resources and run workers must keep the Cloud SQL volume."
  }

  assert {
    condition = alltrue([
      contains([for e in google_cloud_run_v2_service.webserver[0].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
      contains([for e in google_cloud_run_v2_worker_pool.daemon[0].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
      contains([for e in google_cloud_run_v2_service.code_server["pipeline"].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
      contains([for e in google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
    ])
    error_message = "Every component and the run worker must receive DAGSTER_POSTGRES_URL."
  }

  assert {
    condition     = !anytrue([for e in google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].env : contains(["DAGSTER_STATE_BUCKET", "DAGSTER_STATE_PREFIX"], e.name)])
    error_message = "No state env without state_bucket."
  }

  assert {
    condition     = length(google_storage_bucket.state) == 0 && length(google_service_account.wake) == 0 && length(google_cloud_scheduler_job.wake) == 0
    error_message = "Optional state bucket and wake resources must be absent by default."
  }
}

run "consolidated_with_sql_keeps_proxy_and_order" {
  command = plan

  variables {
    deployment_mode = "consolidated"
  }

  assert {
    condition     = [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.name] == ["cloudsql-proxy", "code-server", "webserver", "daemon"]
    error_message = "Consolidated service must keep the proxy, code server, webserver and daemon containers in order."
  }

  assert {
    condition = (
      google_cloud_run_v2_service.consolidated[0].name == "dagster" &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[1].depends_on == tolist(["cloudsql-proxy"]) &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[2].depends_on == tolist(["cloudsql-proxy", "code-server"]) &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[3].depends_on == tolist(["cloudsql-proxy", "code-server"]) &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[0].args[length(google_cloud_run_v2_service.consolidated[0].template[0].containers[0].args) - 1] == "example-project:us-central1:dagster" &&
      [for v in google_cloud_run_v2_service.consolidated[0].template[0].volumes : v.name] == ["pg-socket"]
    )
    error_message = "Consolidated service must keep the proxy dependency, socket volume and connection name."
  }

  assert {
    condition = alltrue([
      for c in google_cloud_run_v2_service.consolidated[0].template[0].containers :
      c.resources[0].cpu_idle == false
    ])
    error_message = "Every consolidated container keeps instance-based billing with the daemon sidecar."
  }

  assert {
    condition = alltrue([
      for c in slice(google_cloud_run_v2_service.consolidated[0].template[0].containers, 1, 4) :
      contains([for e in c.env : e.name], "DAGSTER_POSTGRES_URL")
    ])
    error_message = "Every Dagster container must receive DAGSTER_POSTGRES_URL."
  }
}

run "external_database_mode_unchanged" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    manage_database = false
    db_password     = "example-password"
  }

  assert {
    condition = (
      length(google_sql_database.dagster) == 0 &&
      length(google_sql_user.dagster) == 0 &&
      length(google_secret_manager_secret.postgres_url) == 1 &&
      length(google_project_iam_member.dagster_cloudsql_client) == 1 &&
      output.database_name == "dagster"
    )
    error_message = "External mode creates no database/user but keeps the URL secret and grants."
  }

  assert {
    condition     = google_cloud_run_v2_service.consolidated[0].template[0].scaling[0].min_instance_count == 0
    error_message = "On-demand scales to zero."
  }
}

run "explicit_use_cloud_sql_matches_inferred" {
  command = plan

  variables {
    deployment_mode = "consolidated"
    use_cloud_sql   = true
  }

  assert {
    condition = (
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.name] == ["cloudsql-proxy", "code-server", "webserver", "daemon"] &&
      length(google_secret_manager_secret.postgres_url) == 1 &&
      length(google_project_iam_member.run_worker_cloudsql_client) == 1
    )
    error_message = "use_cloud_sql = true wires Cloud SQL exactly as an inferred connection name does."
  }
}
