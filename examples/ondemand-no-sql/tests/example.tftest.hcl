# Offline test (mocked providers, no credentials): the example plans with the
# bucket_sensors.auto.tfvars.json its definitions export (kit/tests checks the
# file is what the export writes).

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
  webserver_image = "example.invalid/webserver:1"
  daemon_image    = "example.invalid/daemon:1"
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
