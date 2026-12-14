# Offline test (mocked providers, no credentials): the example plans with the
# bucket_sensors.auto.tfvars.json and schedules.auto.tfvars.json its definitions
# export (kit/tests checks each file is what the export writes).

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
  mock_data "google_storage_project_service_account" {
    defaults = {
      email_address = "service-123@gs-project-accounts.iam.gserviceaccount.com"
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

variables {
  project_id      = "example-project"
  region          = "us-central1"
  webserver_image = "example.invalid/webserver:1"
  daemon_image    = "example.invalid/daemon:1"
  code_locations = {
    pipeline = {
      image             = "example.invalid/code-server:1"
      module_name       = "my_pipeline.definitions"
      port              = 3030
      run_worker_cpu    = "1"
      run_worker_memory = "2Gi"
    }
  }
}

run "plans_with_the_exported_bucket_sensor" {
  command = plan

  assert {
    condition = (
      keys(var.bucket_sensors) == ["landing_files"] &&
      module.dagster.bucket_sensor_topics != null &&
      keys(module.dagster.bucket_sensor_subscriptions) == ["landing_files"]
    )
    error_message = "The example plans one bucket sensor, landing_files, from the generated file."
  }
}

run "plans_with_the_exported_schedule" {
  command = plan

  assert {
    condition = (
      keys(var.schedules) == ["nightly_report"] &&
      module.dagster.schedule_tick_job_names == { pipeline = "dagster-tick-pipeline" } &&
      jsonencode(module.dagster.schedule_scheduler_job_names) == jsonencode({
        nightly_report = ["dagster-schedule-nightly_report-${substr(sha1("0 6 * * *"), 0, 8)}"]
      })
    )
    error_message = "The example plans one schedule, nightly_report, from the generated file: a tick Job and one Cloud Scheduler job."
  }
}
