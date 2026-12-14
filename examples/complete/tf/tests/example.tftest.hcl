# Offline test (mocked providers, no credentials) of the complete example: it
# plans with the schedules.auto.tfvars.json and bucket_sensors.auto.tfvars.json
# its definitions export (CI checks each file is what the export writes), with
# IAP, a hostname and the deploy identity on, the images given once to
# bootstrap; it refuses the definitions' placeholder bucket and a hostname
# without sign-in.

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
  mock_data "google_project" {
    defaults = {
      number = "123456789012"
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
  project_id         = "example-project"
  region             = "us-central1"
  iap_allowed_domain = "example.com"
  github_repository  = "example-org/example-pipeline"
  webserver_image    = "example.invalid/webserver:1"
  daemon_image       = "example.invalid/daemon:1"
  code_server_image  = "example.invalid/code-server:1"
}

run "the_placeholder_sensor_bucket_fails_the_plan" {
  command = plan

  expect_failures = [google_storage_bucket.sensor]
}

run "a_hostname_without_sign_in_fails_the_plan" {
  command = plan

  variables {
    iap_allowed_domain    = null
    hostname              = "dagster.example.com"
    create_sensor_buckets = false
  }

  expect_failures = [terraform_data.hostname_needs_sign_in]
}

run "plans_the_whole_setup" {
  command = plan

  variables {
    hostname = "dagster.example.com"
    bucket_sensors = {
      landing_files = {
        bucket             = "example-landing-bucket"
        code_location      = "pipeline"
        event_types        = ["OBJECT_FINALIZE"]
        object_name_prefix = "incoming/"
      }
    }
  }

  assert {
    condition = (
      keys(google_storage_bucket.sensor) == ["example-landing-bucket"] &&
      local.bucket_sensors["landing_files"].bucket == "example-landing-bucket" &&
      keys(module.dagster.bucket_sensor_subscriptions) == ["landing_files"]
    )
    error_message = "The example creates the sensor's bucket and passes its name to the module through the bucket resource."
  }

  assert {
    condition = (
      keys(var.schedules) == ["daily_report"] &&
      module.dagster.schedule_tick_job_names == { pipeline = "dagster-tick-pipeline" } &&
      jsonencode(module.dagster.schedule_scheduler_job_names) == jsonencode({
        daily_report = ["dagster-schedule-daily_report-${substr(sha1("0 6 * * *"), 0, 8)}"]
      })
    )
    error_message = "The example plans one schedule, daily_report, from the generated file: a tick Job and one Cloud Scheduler job."
  }

  assert {
    condition = (
      module.dagster.deployment_mode == "on-demand" &&
      module.dagster.webserver_iap_enabled &&
      module.dagster.webserver_iap_url == "https://dagster.example.com" &&
      output.dagster_url == "https://dagster.example.com" &&
      module.dagster.state_bucket_name == "dagster-state-example-project"
    )
    error_message = "The example plans the on-demand service behind IAP, on the hostname, with a state bucket."
  }

  assert {
    condition = (
      module.dagster.images.webserver_image.source == "given" &&
      module.dagster.images.daemon_image.source == "given" &&
      module.dagster.images.code_locations.pipeline.source == "given"
    )
    error_message = "Given images (the bootstrap) are used as given, with nothing read from the project."
  }
}

run "plans_without_a_hostname_or_deploy_identity" {
  command = plan

  variables {
    github_repository     = null
    create_sensor_buckets = false
  }

  assert {
    condition = (
      module.dagster.webserver_iap_url == null &&
      output.dagster_url == "https://dagster-example.a.run.app" &&
      module.dagster.deploy_service_account_email == null
    )
    error_message = "Without a hostname the UI is the run.app URL behind sign-in; without github_repository there is no deploy identity."
  }
}
