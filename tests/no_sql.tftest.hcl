# Offline tests (mocked providers, no credentials) for running without Cloud
# SQL, the state bucket, name_prefix, the on-demand daemon switch, wake
# schedules, and the cross-input preconditions.

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
}
mock_provider "google-beta" {
  mock_resource "google_cloud_run_v2_service" {
    defaults = {
      uri = "https://dagster-example.a.run.app"
    }
  }
}
mock_provider "random" {}

variables {
  project_id      = "example-project"
  region          = "us-central1"
  webserver_image = "example.invalid/webserver:1"
  daemon_image    = "example.invalid/daemon:1"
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

run "split_without_sql_creates_nothing_sql" {
  command = plan

  assert {
    condition = (
      length(google_sql_database.dagster) == 0 &&
      length(google_sql_user.dagster) == 0 &&
      length(random_password.db_password) == 0 &&
      length(google_secret_manager_secret.db_password) == 0 &&
      length(google_secret_manager_secret_version.db_password) == 0 &&
      length(google_secret_manager_secret.postgres_url) == 0 &&
      length(google_secret_manager_secret_version.postgres_url) == 0 &&
      length(google_secret_manager_secret_iam_member.dagster_postgres_url) == 0 &&
      length(google_secret_manager_secret_iam_member.run_worker_postgres_url) == 0 &&
      length(google_project_iam_member.dagster_cloudsql_client) == 0 &&
      length(google_project_iam_member.run_worker_cloudsql_client) == 0
    )
    error_message = "Without Cloud SQL no database, password, secret, secret IAM or cloudsql.client grant may exist."
  }

  assert {
    condition = (
      length(google_cloud_run_v2_service.webserver[0].template[0].volumes) == 0 &&
      length(google_cloud_run_v2_worker_pool.daemon[0].template[0].volumes) == 0 &&
      length(google_cloud_run_v2_service.code_server["pipeline"].template[0].volumes) == 0 &&
      length(google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].volumes) == 0 &&
      length(google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].volume_mounts) == 0 &&
      length(google_cloud_run_v2_service.webserver[0].template[0].containers[0].volume_mounts) == 0
    )
    error_message = "Without Cloud SQL there are no Cloud SQL volumes or mounts."
  }

  assert {
    condition = !anytrue([
      contains([for e in google_cloud_run_v2_service.webserver[0].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
      contains([for e in google_cloud_run_v2_worker_pool.daemon[0].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
      contains([for e in google_cloud_run_v2_service.code_server["pipeline"].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
      contains([for e in google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].env : e.name], "DAGSTER_POSTGRES_URL"),
    ])
    error_message = "Without Cloud SQL no container may receive DAGSTER_POSTGRES_URL."
  }

  assert {
    condition     = output.database_name == null
    error_message = "database_name is null without Cloud SQL."
  }
}

run "ondemand_without_sql_has_no_proxy" {
  command = plan

  variables {
    deployment_mode = "on-demand"
  }

  assert {
    condition     = [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.name] == ["code-server", "webserver", "daemon"]
    error_message = "Without Cloud SQL the consolidated service has no proxy container."
  }

  assert {
    condition = (
      google_cloud_run_v2_service.consolidated[0].template[0].containers[0].depends_on == null &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[1].depends_on == tolist(["code-server"]) &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[2].depends_on == tolist(["code-server"]) &&
      length(google_cloud_run_v2_service.consolidated[0].template[0].volumes) == 0 &&
      alltrue([for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : length(c.volume_mounts) == 0])
    )
    error_message = "No container may depend on the proxy or mount the socket without Cloud SQL."
  }

  assert {
    condition = !anytrue(flatten([
      for c in google_cloud_run_v2_service.consolidated[0].template[0].containers :
      [for e in c.env : e.name == "DAGSTER_POSTGRES_URL"]
    ]))
    error_message = "No consolidated container may receive DAGSTER_POSTGRES_URL without Cloud SQL."
  }

  assert {
    condition     = alltrue([for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.resources[0].cpu_idle == false])
    error_message = "With the daemon sidecar the service keeps instance-based billing."
  }
}

run "state_bucket_existing" {
  command = plan

  variables {
    state_bucket = {
      name   = "existing-state"
      prefix = "dagster"
    }
  }

  assert {
    condition = (
      length(google_storage_bucket.state) == 0 &&
      google_storage_bucket_iam_member.dagster_state[0].bucket == "existing-state" &&
      google_storage_bucket_iam_member.dagster_state[0].role == "roles/storage.objectUser" &&
      google_storage_bucket_iam_member.run_worker_state["pipeline"].bucket == "existing-state" &&
      google_storage_bucket_iam_member.run_worker_state["pipeline"].role == "roles/storage.objectUser" &&
      output.state_bucket_name == "existing-state"
    )
    error_message = "An existing state bucket is granted objectUser to the primary and run-worker SAs, not created."
  }

  assert {
    condition = alltrue([
      for envs in [
        google_cloud_run_v2_service.webserver[0].template[0].containers[0].env,
        google_cloud_run_v2_worker_pool.daemon[0].template[0].containers[0].env,
        google_cloud_run_v2_service.code_server["pipeline"].template[0].containers[0].env,
        google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].env,
      ] :
      contains([for e in envs : "${e.name}=${coalesce(e.value, "-")}"], "DAGSTER_STATE_BUCKET=existing-state") &&
      contains([for e in envs : "${e.name}=${coalesce(e.value, "-")}"], "DAGSTER_STATE_PREFIX=dagster")
    ])
    error_message = "Every component and the run worker receive DAGSTER_STATE_BUCKET and DAGSTER_STATE_PREFIX."
  }
}

run "state_bucket_created" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    state_bucket    = { create = true }
  }

  assert {
    condition = (
      google_storage_bucket.state[0].name == "dagster-state-example-project" &&
      google_storage_bucket.state[0].uniform_bucket_level_access == true &&
      google_storage_bucket.state[0].public_access_prevention == "enforced" &&
      google_storage_bucket.state[0].force_destroy == false &&
      length(google_storage_bucket.state[0].lifecycle_rule) == 0 &&
      output.state_bucket_name == "dagster-state-example-project"
    )
    error_message = "A created state bucket is private, uniform-access and has no lifecycle delete rule."
  }

  assert {
    condition = alltrue([
      for c in google_cloud_run_v2_service.consolidated[0].template[0].containers :
      contains([for e in c.env : "${e.name}=${coalesce(e.value, "-")}"], "DAGSTER_STATE_BUCKET=dagster-state-example-project") &&
      !contains([for e in c.env : e.name], "DAGSTER_STATE_PREFIX")
    ])
    error_message = "Every consolidated container receives DAGSTER_STATE_BUCKET, and no prefix env when prefix is unset."
  }
}

run "name_prefix_renames_everything" {
  command = plan

  variables {
    name_prefix          = "dagster-demo"
    enable_dbt_hmac_keys = true
    state_bucket         = { create = true }
  }

  assert {
    condition = (
      google_service_account.dagster.account_id == "dagster-demo" &&
      google_service_account.run_worker["pipeline"].account_id == "dagster-demo-rw-pipeline" &&
      google_cloud_run_v2_service.webserver[0].name == "dagster-demo-webserver" &&
      google_cloud_run_v2_worker_pool.daemon[0].name == "dagster-demo-daemon" &&
      google_cloud_run_v2_service.code_server["pipeline"].name == "dagster-demo-code-server-pipeline" &&
      google_cloud_run_v2_job.run_worker["pipeline"].name == "dagster-demo-run-worker-pipeline" &&
      google_storage_bucket.logs[0].name == "dagster-demo-logs-example-project" &&
      google_storage_bucket.state[0].name == "dagster-demo-state-example-project" &&
      google_secret_manager_secret.dbt_gcs_hmac_key_id["pipeline"].secret_id == "dagster-demo-dbt-gcs-hmac-key-id-pipeline" &&
      google_secret_manager_secret.dbt_gcs_hmac_secret["pipeline"].secret_id == "dagster-demo-dbt-gcs-hmac-secret-pipeline"
    )
    error_message = "name_prefix must prefix every project-unique name."
  }

  assert {
    condition     = google_cloud_run_v2_job.run_worker["pipeline"].labels["dagster-deployment"] == "dagster-demo"
    error_message = "The jobs' dagster-deployment label is name_prefix, so two instances in one project label their jobs apart."
  }
}

run "name_prefix_with_sql_renames_secrets" {
  command = plan

  variables {
    name_prefix               = "dagster-demo"
    deployment_mode           = "consolidated"
    cloud_sql_connection_name = "example-project:us-central1:dagster"
  }

  assert {
    condition = (
      google_cloud_run_v2_service.consolidated[0].name == "dagster-demo" &&
      google_secret_manager_secret.db_password[0].secret_id == "dagster-demo-db-password" &&
      google_secret_manager_secret.postgres_url[0].secret_id == "dagster-demo-postgres-url"
    )
    error_message = "name_prefix must prefix the consolidated service and the Cloud SQL secrets."
  }
}

run "default_prefix_keeps_hmac_secret_ids" {
  command = plan

  variables {
    enable_dbt_hmac_keys = true
  }

  assert {
    condition = (
      google_secret_manager_secret.dbt_gcs_hmac_key_id["pipeline"].secret_id == "dbt-gcs-hmac-key-id-pipeline" &&
      google_secret_manager_secret.dbt_gcs_hmac_secret["pipeline"].secret_id == "dbt-gcs-hmac-secret-pipeline"
    )
    error_message = "The default prefix keeps the historical unprefixed HMAC secret IDs."
  }
}

run "ondemand_daemon_none" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    ondemand_daemon = "none"
  }

  assert {
    condition     = [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.name] == ["code-server", "webserver"]
    error_message = "With ondemand_daemon = none the daemon container is not run."
  }

  assert {
    condition     = alltrue([for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.resources[0].cpu_idle == true])
    error_message = "Without the daemon every container uses request-based billing."
  }
}

run "ondemand_daemon_none_with_sql_keeps_proxy" {
  command = plan

  variables {
    deployment_mode           = "on-demand"
    ondemand_daemon           = "none"
    cloud_sql_connection_name = "example-project:us-central1:dagster"
  }

  assert {
    condition     = [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.name] == ["cloudsql-proxy", "code-server", "webserver"]
    error_message = "With Cloud SQL and no daemon, the proxy, code server and webserver run."
  }

  assert {
    condition     = alltrue([for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.resources[0].cpu_idle == true])
    error_message = "Billing is uniform across containers, the proxy included."
  }
}

run "wake_schedules" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    path_prefix     = "/dagster"
    wake_schedules  = ["55 5 * * *", "25 17 * * 1-5"]
    wake_time_zone  = "America/New_York"
  }

  assert {
    condition = (
      length(google_cloud_scheduler_job.wake) == 2 &&
      google_service_account.wake[0].account_id == "dagster-wake" &&
      google_cloud_run_v2_service_iam_member.wake_invoker[0].role == "roles/run.invoker" &&
      google_cloud_run_v2_service_iam_member.wake_invoker[0].name == "dagster" &&
      length(google_iap_web_cloud_run_service_iam_member.wake_iap) == 0
    )
    error_message = "Wake schedules create one job per cron, a dedicated invoker SA and its run.invoker grant."
  }

  assert {
    condition = (
      google_cloud_scheduler_job.wake["55 5 * * *"].schedule == "55 5 * * *" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].time_zone == "America/New_York" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].http_method == "GET" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].uri == "https://dagster-example.a.run.app/dagster/server_info" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].oidc_token[0].audience == "https://dagster-example.a.run.app" &&
      startswith(google_cloud_scheduler_job.wake["55 5 * * *"].name, "dagster-wake-")
    )
    error_message = "Wake jobs GET /server_info under path_prefix with an OIDC token for the service."
  }
}

run "wake_schedules_with_iap_grants_iap_access" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    wake_schedules     = ["55 5 * * *"]
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
  }

  assert {
    condition     = google_iap_web_cloud_run_service_iam_member.wake_iap[0].role == "roles/iap.httpsResourceAccessor"
    error_message = "With IAP enabled the wake SA also gets IAP access."
  }
}

# --- Conflicting inputs fail at plan time ---

run "manage_database_true_without_sql_fails" {
  command = plan

  variables {
    manage_database = true
  }

  expect_failures = [google_service_account.dagster]
}

run "db_password_without_sql_fails" {
  command = plan

  variables {
    db_password = "example-password"
  }

  expect_failures = [google_service_account.dagster]
}

run "ondemand_daemon_none_outside_ondemand_fails" {
  command = plan

  variables {
    deployment_mode = "consolidated"
    ondemand_daemon = "none"
  }

  expect_failures = [google_service_account.dagster]
}

run "wake_schedules_outside_ondemand_fails" {
  command = plan

  variables {
    wake_schedules = ["55 5 * * *"]
  }

  expect_failures = [google_service_account.dagster]
}

run "wake_schedules_without_daemon_fails" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    ondemand_daemon = "none"
    wake_schedules  = ["55 5 * * *"]
  }

  expect_failures = [google_service_account.dagster]
}

run "state_bucket_without_name_fails" {
  command = plan

  variables {
    state_bucket = { prefix = "x" }
  }

  expect_failures = [var.state_bucket]
}

run "name_prefix_too_short_fails" {
  command = plan

  variables {
    name_prefix = "dg"
  }

  expect_failures = [var.name_prefix]
}

run "extra_env_cannot_override_state_env" {
  command = plan

  variables {
    extra_env = { DAGSTER_STATE_BUCKET = "x" }
  }

  expect_failures = [var.extra_env]
}

# (use_cloud_sql = true without a connection name also fails the same
# precondition, but provider schema errors on the Cloud SQL resources fail
# alongside it, which expect_failures cannot express.)

run "use_cloud_sql_false_with_connection_name_fails" {
  command = plan

  variables {
    use_cloud_sql             = false
    cloud_sql_connection_name = "example-project:us-central1:dagster"
  }

  expect_failures = [google_service_account.dagster]
}
