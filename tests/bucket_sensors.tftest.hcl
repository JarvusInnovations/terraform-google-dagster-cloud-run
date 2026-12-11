# Offline tests (mocked providers, no credentials) for bucket event sensors
# (var.bucket_sensors): per-entry resources, the on-demand wake, the code-server
# env in every topology, and the preconditions.

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
  mock_resource "google_pubsub_topic" {
    defaults = {
      id = "projects/example-project/topics/mocked"
    }
  }
  mock_resource "google_pubsub_subscription" {
    defaults = {
      id = "projects/example-project/subscriptions/mocked"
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
  bucket_sensors = {
    landing_files = {
      bucket             = "example-landing"
      object_name_prefix = "incoming/"
      code_location      = "pipeline"
    }
  }
}

run "ondemand_creates_topic_notification_subscriptions_and_wake" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    path_prefix     = "/dagster"
  }

  assert {
    condition = (
      google_pubsub_topic.bucket_sensor["landing_files"].name == "dagster-bs-landing_files" &&
      google_storage_notification.bucket_sensor["landing_files"].bucket == "example-landing" &&
      google_storage_notification.bucket_sensor["landing_files"].object_name_prefix == "incoming/" &&
      google_storage_notification.bucket_sensor["landing_files"].event_types == toset(["OBJECT_FINALIZE"]) &&
      google_storage_notification.bucket_sensor["landing_files"].payload_format == "JSON_API_V1" &&
      google_pubsub_topic_iam_member.bucket_sensor_publisher["landing_files"].role == "roles/pubsub.publisher" &&
      google_pubsub_topic_iam_member.bucket_sensor_publisher["landing_files"].member == "serviceAccount:service-123@gs-project-accounts.iam.gserviceaccount.com"
    )
    error_message = "Each entry gets a topic, a notification from its bucket, and the storage agent's publisher grant."
  }

  assert {
    condition = (
      google_pubsub_subscription.bucket_sensor["landing_files"].name == "dagster-bs-landing_files" &&
      length(google_pubsub_subscription.bucket_sensor["landing_files"].push_config) == 0 &&
      google_pubsub_subscription.bucket_sensor["landing_files"].message_retention_duration == "604800s" &&
      google_pubsub_subscription.bucket_sensor["landing_files"].expiration_policy[0].ttl == "" &&
      google_pubsub_subscription_iam_member.bucket_sensor_subscriber["landing_files"].role == "roles/pubsub.subscriber" &&
      google_pubsub_subscription_iam_member.bucket_sensor_subscriber["landing_files"].member == "serviceAccount:sa@example-project.iam.gserviceaccount.com"
    )
    error_message = "The pull subscription never expires, keeps 7 days, and the code server's account may consume it."
  }

  assert {
    condition = (
      length(google_pubsub_subscription.bucket_sensor_wake) == 1 &&
      google_pubsub_subscription.bucket_sensor_wake["landing_files"].name == "dagster-bs-landing_files-wake" &&
      google_pubsub_subscription.bucket_sensor_wake["landing_files"].message_retention_duration == "600s" &&
      google_pubsub_subscription.bucket_sensor_wake["landing_files"].push_config[0].push_endpoint == "https://dagster-example.a.run.app/dagster/graphql?query=%7B__typename%7D" &&
      google_pubsub_subscription.bucket_sensor_wake["landing_files"].push_config[0].oidc_token[0].audience == "https://dagster-example.a.run.app" &&
      google_pubsub_subscription.bucket_sensor_wake["landing_files"].push_config[0].oidc_token[0].service_account_email == "sa@example-project.iam.gserviceaccount.com" &&
      google_pubsub_subscription.bucket_sensor_wake["landing_files"].push_config[0].no_wrapper[0].write_metadata == false
    )
    error_message = "On-demand gets an unwrapped push wake to the GraphQL route under path_prefix, with the invoker's OIDC token."
  }

  assert {
    condition = (
      google_service_account.wake[0].account_id == "dagster-wake" &&
      google_cloud_run_v2_service_iam_member.wake_invoker[0].role == "roles/run.invoker" &&
      length(google_cloud_scheduler_job.wake) == 0
    )
    error_message = "A bucket sensor alone creates the wake invoker and its grant, and no scheduler job."
  }

  assert {
    condition = (
      contains(
        [for e in google_cloud_run_v2_service.consolidated[0].template[0].containers[0].env : "${e.name}=${coalesce(e.value, "-")}"],
        "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_LANDING_FILES=projects/example-project/subscriptions/mocked"
      ) &&
      google_cloud_run_v2_service.consolidated[0].template[0].containers[0].name == "code-server" &&
      !anytrue(flatten([
        for c in slice(google_cloud_run_v2_service.consolidated[0].template[0].containers, 1, 3) :
        [for e in c.env : startswith(e.name, "DAGSTER_BUCKET_SENSOR_")]
      ]))
    )
    error_message = "Only the code-server container receives the subscription path."
  }

  assert {
    condition     = output.bucket_sensor_subscriptions == { landing_files = "projects/example-project/subscriptions/mocked" }
    error_message = "The subscriptions output maps sensor names to subscription paths."
  }
}

run "consolidated_has_no_wake" {
  command = plan

  variables {
    deployment_mode = "consolidated"
  }

  assert {
    condition = (
      length(google_pubsub_topic.bucket_sensor) == 1 &&
      length(google_storage_notification.bucket_sensor) == 1 &&
      length(google_pubsub_subscription.bucket_sensor) == 1 &&
      length(google_pubsub_subscription_iam_member.bucket_sensor_subscriber) == 1 &&
      length(google_pubsub_subscription.bucket_sensor_wake) == 0 &&
      length(google_service_account.wake) == 0 &&
      length(google_cloud_run_v2_service_iam_member.wake_invoker) == 0
    )
    error_message = "Consolidated creates the topic, notification and pull subscription, and no wake."
  }

  assert {
    condition = contains(
      [for e in google_cloud_run_v2_service.consolidated[0].template[0].containers[0].env : e.name],
      "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_LANDING_FILES"
    )
    error_message = "The consolidated code server receives the subscription path."
  }
}

run "split_injects_into_code_server_without_wake" {
  command = plan

  variables {
    bucket_sensors = {
      landing_files = { bucket = "example-landing" } # code_location defaults to the only one
    }
  }

  assert {
    condition = (
      length(google_pubsub_subscription.bucket_sensor_wake) == 0 &&
      length(google_service_account.wake) == 0 &&
      contains(
        [for e in google_cloud_run_v2_service.code_server["pipeline"].template[0].containers[0].env : e.name],
        "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_LANDING_FILES"
      ) &&
      !contains(
        [for e in google_cloud_run_v2_service.webserver[0].template[0].containers[0].env : e.name],
        "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_LANDING_FILES"
      ) &&
      !contains(
        [for e in google_cloud_run_v2_worker_pool.daemon[0].template[0].containers[0].env : e.name],
        "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_LANDING_FILES"
      )
    )
    error_message = "Split injects the subscription into the code server only and creates no wake."
  }
}

run "split_routes_env_to_the_named_location" {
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
    bucket_sensors = {
      report_drops = { bucket = "example-reports", code_location = "reports" }
    }
  }

  assert {
    condition = (
      contains(
        [for e in google_cloud_run_v2_service.code_server["reports"].template[0].containers[0].env : e.name],
        "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_REPORT_DROPS"
      ) &&
      !contains(
        [for e in google_cloud_run_v2_service.code_server["pipeline"].template[0].containers[0].env : e.name],
        "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_REPORT_DROPS"
      )
    )
    error_message = "With several code locations the env goes only to the entry's code_location."
  }
}

run "two_entries_are_independent" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    wake_schedules  = ["55 5 * * *"]
    bucket_sensors = {
      landing_files = { bucket = "example-landing", code_location = "pipeline" }
      partner_drops = {
        bucket         = "partner-bucket"
        bucket_project = "partner-project"
        event_types    = ["OBJECT_FINALIZE", "OBJECT_DELETE"]
      }
    }
  }

  assert {
    condition = (
      keys(google_pubsub_topic.bucket_sensor) == ["landing_files", "partner_drops"] &&
      keys(google_storage_notification.bucket_sensor) == ["landing_files", "partner_drops"] &&
      keys(google_pubsub_subscription.bucket_sensor) == ["landing_files", "partner_drops"] &&
      keys(google_pubsub_subscription.bucket_sensor_wake) == ["landing_files", "partner_drops"] &&
      keys(google_pubsub_topic_iam_member.bucket_sensor_publisher) == ["landing_files", "partner_drops"] &&
      keys(google_pubsub_subscription_iam_member.bucket_sensor_subscriber) == ["landing_files", "partner_drops"]
    )
    error_message = "Every per-sensor resource is keyed by the sensor name."
  }

  assert {
    condition = (
      keys(data.google_storage_project_service_account.bucket_sensor) == ["example-project", "partner-project"] &&
      data.google_storage_project_service_account.bucket_sensor["partner-project"].project == "partner-project" &&
      google_storage_notification.bucket_sensor["partner_drops"].event_types == toset(["OBJECT_FINALIZE", "OBJECT_DELETE"])
    )
    error_message = "A bucket in another project uses that project's storage service agent."
  }

  assert {
    condition = (
      length(google_service_account.wake) == 1 &&
      length(google_cloud_scheduler_job.wake) == 1 &&
      length(google_cloud_run_v2_service_iam_member.wake_invoker) == 1
    )
    error_message = "Scheduled wakes and bucket sensor wakes share one invoker account."
  }
}

run "no_bucket_sensors_creates_nothing" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    bucket_sensors  = {}
  }

  assert {
    condition = (
      length(google_pubsub_topic.bucket_sensor) == 0 &&
      length(google_storage_notification.bucket_sensor) == 0 &&
      length(google_pubsub_subscription.bucket_sensor) == 0 &&
      length(google_pubsub_subscription.bucket_sensor_wake) == 0 &&
      length(data.google_storage_project_service_account.bucket_sensor) == 0 &&
      length(google_service_account.wake) == 0
    )
    error_message = "Without bucket sensors nothing Pub/Sub-related or wake-related is created."
  }
}

# --- Conflicting inputs fail at plan time ---

run "bucket_sensors_without_daemon_fails" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    ondemand_daemon = "none"
  }

  expect_failures = [google_service_account.dagster]
}

run "bucket_sensor_unknown_code_location_fails" {
  command = plan

  variables {
    bucket_sensors = {
      landing_files = { bucket = "example-landing", code_location = "nope" }
    }
  }

  expect_failures = [google_service_account.dagster]
}

run "bucket_sensor_key_shape_is_validated" {
  command = plan

  variables {
    bucket_sensors = {
      "Landing-Files" = { bucket = "example-landing" }
    }
  }

  expect_failures = [var.bucket_sensors]
}

run "bucket_sensor_event_types_are_validated" {
  command = plan

  variables {
    bucket_sensors = {
      landing_files = { bucket = "example-landing", event_types = ["OBJECT_CREATED"] }
    }
  }

  expect_failures = [var.bucket_sensors]
}
