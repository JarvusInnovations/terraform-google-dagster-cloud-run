# Offline tests (mocked providers, no credentials) for schedules fired by Cloud
# Scheduler (var.schedules): the tick Job and the Cloud Scheduler jobs in every
# topology, entry independence, the invoker and toggle rights, the tick's wake,
# the IAP token switch for wake_schedules, and the preconditions.

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
  mock_resource "google_project_iam_custom_role" {
    defaults = {
      name = "projects/example-project/roles/dagster_schedule_toggle"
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
  schedules = {
    nightly = {
      crons         = ["0 6 * * *"]
      time_zone     = "America/New_York"
      code_location = "pipeline"
    }
  }
}

run "ondemand_creates_tick_job_scheduler_job_and_rights" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    path_prefix     = "/dagster"
  }

  assert {
    condition = (
      keys(google_cloud_run_v2_job.schedule_tick) == ["pipeline"] &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].name == "dagster-tick-pipeline" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].service_account == "sa@example-project.iam.gserviceaccount.com" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].max_retries == 3 &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code:1" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].command == tolist(["python", "-m", "cloud_scheduler", "tick", "--module", "pipeline.definitions"])
    )
    error_message = "The location gets a tick Job on its code-server image, as the run worker, running the kit's tick for its module."
  }

  assert {
    condition = alltrue([
      for e in [
        "GCP_PROJECT_ID=example-project",
        "DAGSTER_HOME=/opt/dagster/dagster_home",
        "DAGSTER_CURRENT_IMAGE=example.invalid/code:1",
        "DAGSTER_SCHEDULE_TICK_WAKE_URL=https://dagster-example.a.run.app/dagster/server_info",
        "DAGSTER_SCHEDULE_TICK_WAKE_AUTH=id_token",
      ] :
      contains([for v in google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].env : "${v.name}=${coalesce(v.value, "-")}"], e)
    ])
    error_message = "The tick Job gets the run worker's environment and, in on-demand with the daemon, the wake URL with an ID token."
  }

  assert {
    condition = (
      keys(google_cloud_scheduler_job.schedule) == ["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"] &&
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].name == "dagster-schedule-nightly-${substr(sha1("0 6 * * *"), 0, 8)}" &&
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].schedule == "0 6 * * *" &&
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].time_zone == "America/New_York" &&
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].paused == false
    )
    error_message = "Each cron gets a Cloud Scheduler job named <name_prefix>-schedule-<name>-<8 hex of sha1(cron)>, in the entry's time zone, starting enabled."
  }

  assert {
    condition = (
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].http_target[0].http_method == "POST" &&
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].http_target[0].uri == "https://run.googleapis.com/v2/projects/example-project/locations/us-central1/jobs/dagster-tick-pipeline:run" &&
      jsondecode(base64decode(google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].http_target[0].body)) == {
        overrides = { containerOverrides = [{ args = ["--code-location", "pipeline", "--schedule", "nightly"] }] }
      } &&
      google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].http_target[0].oauth_token[0].scope == "https://www.googleapis.com/auth/cloud-platform" &&
      length(google_cloud_scheduler_job.schedule["nightly-${substr(sha1("0 6 * * *"), 0, 8)}"].http_target[0].oidc_token) == 0
    )
    error_message = "The job runs the tick Job through the Admin API with the location and schedule as argument overrides, with an OAuth token."
  }

  assert {
    condition = (
      google_service_account.schedule_invoker[0].account_id == "dagster-sched" &&
      google_cloud_run_v2_job_iam_member.schedule_invoker["pipeline"].name == "dagster-tick-pipeline" &&
      google_cloud_run_v2_job_iam_member.schedule_invoker["pipeline"].role == "roles/run.jobsExecutorWithOverrides" &&
      google_cloud_run_v2_job_iam_member.schedule_tick_launches_runs["pipeline"].name == "dagster-run-worker-pipeline" &&
      google_cloud_run_v2_job_iam_member.schedule_tick_launches_runs["pipeline"].role == "roles/run.jobsExecutorWithOverrides"
    )
    error_message = "The invoker may run the tick Job with overrides; the tick's account may run its run-worker Job with overrides."
  }

  assert {
    condition = (
      google_project_iam_custom_role.schedule_toggle[0].role_id == "dagster_schedule_toggle" &&
      google_project_iam_custom_role.schedule_toggle[0].permissions == toset(["cloudscheduler.jobs.get", "cloudscheduler.jobs.list", "cloudscheduler.jobs.pause", "cloudscheduler.jobs.enable"]) &&
      google_project_iam_member.schedule_toggle[0].role == "projects/example-project/roles/dagster_schedule_toggle" &&
      google_project_iam_member.schedule_toggle[0].member == "serviceAccount:sa@example-project.iam.gserviceaccount.com" &&
      keys(google_project_iam_member.schedule_tick_pause) == ["pipeline"] &&
      google_project_iam_member.schedule_tick_pause["pipeline"].role == "projects/example-project/roles/dagster_schedule_toggle" &&
      google_project_iam_member.schedule_tick_pause["pipeline"].member == "serviceAccount:sa@example-project.iam.gserviceaccount.com"
    )
    error_message = "The primary account and the tick's (run worker's) account get a custom role with only get, list, pause and resume."
  }

  assert {
    condition = (
      google_cloud_run_v2_service_iam_member.schedule_tick_wake_invoker["pipeline"].role == "roles/run.invoker" &&
      length(google_iap_web_cloud_run_service_iam_member.schedule_tick_wake_iap) == 0 &&
      length(google_service_account.wake) == 0 &&
      length(google_cloud_scheduler_job.wake) == 0
    )
    error_message = "The tick's account may invoke the webserver for its wake; schedules alone create no wake_schedules resources."
  }

  assert {
    condition = (
      output.schedule_tick_job_names == { pipeline = "dagster-tick-pipeline" } &&
      jsonencode(output.schedule_scheduler_job_names) == jsonencode({ nightly = ["dagster-schedule-nightly-${substr(sha1("0 6 * * *"), 0, 8)}"] })
    )
    error_message = "Outputs name the tick Jobs and the Cloud Scheduler jobs."
  }
}

run "consolidated_creates_them_without_a_wake" {
  command = plan

  variables {
    deployment_mode = "consolidated"
    schedules = {
      # code_location defaults to the only one. "paused" is what an older
      # generated file carried: it is discarded, and the job starts enabled.
      nightly = { crons = ["0 6 * * *"], paused = true }
    }
  }

  assert {
    condition = (
      length(google_cloud_run_v2_job.schedule_tick) == 1 &&
      length(google_cloud_scheduler_job.schedule) == 1 &&
      one(values(google_cloud_scheduler_job.schedule)).paused == false &&
      one(values(google_cloud_scheduler_job.schedule)).time_zone == "Etc/UTC" &&
      length(google_cloud_run_v2_service_iam_member.schedule_tick_wake_invoker) == 0 &&
      !anytrue([for v in google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].env : startswith(v.name, "DAGSTER_SCHEDULE_TICK_")])
    )
    error_message = "Consolidated creates the tick Job and the job (enabled, whatever an older file's paused says), with no wake."
  }
}

run "split_creates_them_for_the_named_location" {
  command = plan

  variables {
    code_locations = {
      pipeline = {
        image             = "example.invalid/code:1"
        module_name       = "pipeline.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
      reports = {
        image             = "example.invalid/reports:1"
        module_name       = "reports.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
    }
    schedules = {
      weekly_report = { crons = ["0 8 * * 1"], code_location = "reports" }
    }
  }

  assert {
    condition = (
      keys(google_cloud_run_v2_job.schedule_tick) == ["reports"] &&
      google_cloud_run_v2_job.schedule_tick["reports"].template[0].template[0].containers[0].command[5] == "reports.definitions" &&
      google_cloud_run_v2_job.schedule_tick["reports"].template[0].template[0].containers[0].image == "example.invalid/reports:1" &&
      keys(google_cloud_run_v2_job_iam_member.schedule_tick_launches_runs) == ["reports"] &&
      google_cloud_run_v2_job_iam_member.schedule_tick_launches_runs["reports"].name == "dagster-run-worker-reports" &&
      keys(google_project_iam_member.schedule_tick_pause) == ["reports"] &&
      one(values(google_cloud_scheduler_job.schedule)).http_target[0].uri == "https://run.googleapis.com/v2/projects/example-project/locations/us-central1/jobs/dagster-tick-reports:run" &&
      length(google_cloud_run_v2_service_iam_member.schedule_tick_wake_invoker) == 0
    )
    error_message = "Split creates a tick Job only for the location that has schedules, and its jobs run that Job."
  }

  assert {
    condition = (
      google_cloud_run_v2_job.run_worker["pipeline"].labels["dagster-code-location"] == "pipeline" &&
      google_cloud_run_v2_job.run_worker["reports"].labels["dagster-code-location"] == "reports" &&
      google_cloud_run_v2_job.schedule_tick["reports"].labels["dagster-code-location"] == "reports" &&
      google_cloud_run_v2_job.schedule_tick["reports"].labels["dagster-image"] == "code-server"
    )
    error_message = "With two code locations each job's labels name its own location, so a roll of one location's image finds only its jobs."
  }
}

run "two_entries_are_independent" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    schedules = {
      nightly = { crons = ["0 6 * * *"] }
      twice   = { crons = ["30 6 * * MON-FRI", "0 12 1 * *"], time_zone = "Europe/Berlin" }
    }
  }

  assert {
    condition = (
      jsonencode(keys(google_cloud_scheduler_job.schedule)) == jsonencode(sort([
        "nightly-${substr(sha1("0 6 * * *"), 0, 8)}",
        "twice-${substr(sha1("30 6 * * MON-FRI"), 0, 8)}",
        "twice-${substr(sha1("0 12 1 * *"), 0, 8)}",
      ])) &&
      google_cloud_scheduler_job.schedule["twice-${substr(sha1("0 12 1 * *"), 0, 8)}"].schedule == "0 12 1 * *" &&
      google_cloud_scheduler_job.schedule["twice-${substr(sha1("0 12 1 * *"), 0, 8)}"].time_zone == "Europe/Berlin" &&
      length(google_cloud_run_v2_job.schedule_tick) == 1 &&
      length(google_service_account.schedule_invoker) == 1 &&
      length(output.schedule_scheduler_job_names["twice"]) == 2
    )
    error_message = "Every Cloud Scheduler job is keyed by its schedule and cron; the location's tick Job and the invoker are shared."
  }
}

run "no_schedules_creates_nothing" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    schedules       = {}
  }

  assert {
    condition = (
      length(google_cloud_run_v2_job.schedule_tick) == 0 &&
      length(google_cloud_scheduler_job.schedule) == 0 &&
      length(google_service_account.schedule_invoker) == 0 &&
      length(google_project_iam_custom_role.schedule_toggle) == 0 &&
      length(google_project_iam_member.schedule_toggle) == 0 &&
      length(google_cloud_run_v2_job_iam_member.schedule_tick_launches_runs) == 0 &&
      length(google_cloud_run_v2_service_iam_member.schedule_tick_wake_invoker) == 0
    )
    error_message = "Without schedules nothing schedule-related is created."
  }

  assert {
    condition     = output.cloud_run_jobs_by_image.code_locations == { pipeline = ["dagster-run-worker-pipeline"] }
    error_message = "Without schedules a location's image runs only in its run-worker Job."
  }
}

run "pause_role_can_be_turned_off" {
  command = plan

  variables {
    schedule_pause_role = false
  }

  assert {
    condition = (
      length(google_project_iam_custom_role.schedule_toggle) == 0 &&
      length(google_project_iam_member.schedule_toggle) == 0 &&
      length(google_project_iam_member.schedule_tick_pause) == 0 &&
      length(google_cloud_scheduler_job.schedule) == 1
    )
    error_message = "schedule_pause_role = false creates no custom role and no grant of it, and still creates the jobs."
  }
}

run "no_daemon_tells_the_tick" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    ondemand_daemon = "none"
  }

  assert {
    condition = (
      length(google_cloud_scheduler_job.schedule) == 1 &&
      contains([for v in google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].env : "${v.name}=${coalesce(v.value, "-")}"], "DAGSTER_SCHEDULE_TICK_NO_DAEMON=1") &&
      !contains([for v in google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].env : v.name], "DAGSTER_SCHEDULE_TICK_WAKE_URL") &&
      length(google_cloud_run_v2_service_iam_member.schedule_tick_wake_invoker) == 0
    )
    error_message = "With no daemon the schedule still works; the tick is told so (it refuses the queued coordinator) and makes no wake."
  }
}

# --- Behind IAP the wake runs a Job; the tick wakes with an access token ---

run "iap_wake_schedules_run_a_wake_job_through_the_admin_api" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
    wake_schedules     = ["55 5 * * *"]
  }

  assert {
    condition = (
      google_cloud_scheduler_job.wake["55 5 * * *"].name == "dagster-wake-${substr(sha1("55 5 * * *"), 0, 8)}" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].http_method == "POST" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].uri == "https://run.googleapis.com/v2/projects/example-project/locations/us-central1/jobs/dagster-wake:run" &&
      length(google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].oidc_token) == 0 &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].oauth_token[0].scope == "https://www.googleapis.com/auth/cloud-platform" &&
      google_cloud_scheduler_job.wake["55 5 * * *"].http_target[0].oauth_token[0].service_account_email == "sa@example-project.iam.gserviceaccount.com"
    )
    error_message = "Behind IAP the wake job keeps its address and name and runs the wake Job through the Cloud Run Admin API (a googleapis.com host) with an access token."
  }

  assert {
    condition = (
      google_cloud_run_v2_job.wake[0].name == "dagster-wake" &&
      google_cloud_run_v2_job.wake[0].template[0].template[0].service_account == "sa@example-project.iam.gserviceaccount.com" &&
      google_cloud_run_v2_job.wake[0].template[0].template[0].containers[0].image == "example.invalid/webserver:1" &&
      google_cloud_run_v2_job.wake[0].template[0].template[0].containers[0].command[0] == "python3" &&
      strcontains(google_cloud_run_v2_job.wake[0].template[0].template[0].containers[0].command[2], "scopes=openid,https://www.googleapis.com/auth/userinfo.email") &&
      contains([for v in google_cloud_run_v2_job.wake[0].template[0].template[0].containers[0].env : "${v.name}=${v.value}"], "DAGSTER_WAKE_URL=https://dagster-example.a.run.app/server_info") &&
      google_cloud_run_v2_job.wake[0].template[0].template[0].max_retries == 3
    )
    error_message = "The wake Job runs the webserver image as the invoker account, with an inline command that GETs /server_info with an access token carrying the IAP scopes."
  }

  assert {
    condition = (
      google_cloud_run_v2_job_iam_member.wake_job_runner[0].name == "dagster-wake" &&
      google_cloud_run_v2_job_iam_member.wake_job_runner[0].role == "roles/run.invoker" &&
      google_cloud_run_v2_job_iam_member.wake_job_runner[0].member == "serviceAccount:sa@example-project.iam.gserviceaccount.com" &&
      google_iap_web_cloud_run_service_iam_member.wake_iap[0].role == "roles/iap.httpsResourceAccessor"
    )
    error_message = "The invoker may run that one Job (roles/run.invoker on it) and pass IAP."
  }

  assert {
    condition = (
      output.cloud_run_jobs_by_image.webserver_image == ["dagster-wake"] &&
      output.cloud_run_jobs_by_image.code_locations == { pipeline = ["dagster-run-worker-pipeline", "dagster-tick-pipeline"] }
    )
    error_message = "cloud_run_jobs_by_image lists the wake Job under webserver_image and each location's run-worker and tick Jobs under its key."
  }

  assert {
    condition = (
      google_cloud_run_v2_job.wake[0].labels["dagster-deployment"] == "dagster" &&
      google_cloud_run_v2_job.wake[0].labels["dagster-image"] == "webserver" &&
      !contains(keys(google_cloud_run_v2_job.wake[0].labels), "dagster-code-location") &&
      google_cloud_run_v2_job.wake[0].labels["component"] == "dagster" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].labels["dagster-deployment"] == "dagster" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].labels["dagster-image"] == "code-server" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].labels["dagster-code-location"] == "pipeline" &&
      google_cloud_run_v2_job.run_worker["pipeline"].labels["dagster-deployment"] == "dagster" &&
      google_cloud_run_v2_job.run_worker["pipeline"].labels["dagster-image"] == "code-server" &&
      google_cloud_run_v2_job.run_worker["pipeline"].labels["dagster-code-location"] == "pipeline"
    )
    error_message = "Every job that runs an image is labelled with the deployment (name_prefix), the image it runs and, for code-server jobs, the code location."
  }

  assert {
    condition = (
      contains([for v in google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].env : "${v.name}=${coalesce(v.value, "-")}"], "DAGSTER_SCHEDULE_TICK_WAKE_AUTH=access_token") &&
      google_iap_web_cloud_run_service_iam_member.schedule_tick_wake_iap["pipeline"].role == "roles/iap.httpsResourceAccessor" &&
      google_iap_web_cloud_run_service_iam_member.schedule_tick_wake_iap["pipeline"].project == "123456789"
    )
    error_message = "Behind IAP the tick wakes with an access token and its account may pass IAP."
  }
}

run "iap_without_wake_schedules_makes_no_wake_job" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
  }

  assert {
    condition     = length(google_cloud_run_v2_job.wake) == 0 && length(google_cloud_run_v2_job_iam_member.wake_job_runner) == 0 && length(google_cloud_scheduler_job.wake) == 0
    error_message = "The wake Job and its grant exist only with IAP on and wake_schedules set."
  }

  assert {
    condition     = output.cloud_run_jobs_by_image.webserver_image == []
    error_message = "Without the wake Job, no Job runs the webserver image."
  }
}

run "wake_schedules_without_iap_keep_the_oidc_token" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    wake_schedules  = ["55 5 * * *"]
    schedules       = {}
  }

  assert {
    condition = (
      google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].name == "dagster-wake-${substr(sha1("55 5 * * *"), 0, 8)}" &&
      length(google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].http_target[0].oauth_token) == 0 &&
      google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].http_target[0].oidc_token[0].audience == "https://dagster-example.a.run.app" &&
      google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].http_target[0].oidc_token[0].service_account_email == "sa@example-project.iam.gserviceaccount.com" &&
      google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].http_target[0].http_method == "GET" &&
      google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].http_target[0].uri == "https://dagster-example.a.run.app/server_info" &&
      google_cloud_scheduler_job.wake[one(keys(google_cloud_scheduler_job.wake))].http_target[0].body == null &&
      length(google_cloud_run_v2_job.wake) == 0 &&
      length(google_cloud_run_v2_job_iam_member.wake_job_runner) == 0 &&
      length(google_cloud_scheduler_job.schedule) == 0
    )
    error_message = "Without IAP a wake_schedules job is unchanged: same name, a GET of /server_info with an OIDC token for the service URL, no access token, no wake Job."
  }
}

# --- Conflicting inputs fail at plan time ---

run "schedule_unknown_code_location_fails" {
  command = plan

  variables {
    schedules = {
      nightly = { crons = ["0 6 * * *"], code_location = "nope" }
    }
  }

  expect_failures = [google_service_account.dagster]
}

run "schedule_without_location_and_two_locations_fails" {
  command = plan

  variables {
    code_locations = {
      pipeline = {
        image             = "example.invalid/code:1"
        module_name       = "pipeline.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
      reports = {
        image             = "example.invalid/reports:1"
        module_name       = "reports.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
    }
    schedules = {
      nightly = { crons = ["0 6 * * *"] }
    }
  }

  expect_failures = [google_service_account.dagster]
}

run "schedule_key_shape_is_validated" {
  command = plan

  variables {
    schedules = {
      "nightly-run" = { crons = ["0 6 * * *"] }
    }
  }

  expect_failures = [var.schedules]
}

run "schedule_macro_cron_is_rejected" {
  command = plan

  variables {
    schedules = {
      nightly = { crons = ["@daily"] }
    }
  }

  expect_failures = [var.schedules]
}

run "schedule_six_field_cron_is_rejected" {
  command = plan

  variables {
    schedules = {
      nightly = { crons = ["0 0 6 * * *"] }
    }
  }

  expect_failures = [var.schedules]
}

run "schedule_empty_or_repeated_crons_are_rejected" {
  command = plan

  variables {
    schedules = {
      nightly = { crons = [] }
      twice   = { crons = ["0 6 * * *", "0 6 * * *"] }
    }
  }

  expect_failures = [var.schedules]
}
