# Offline tests (mocked providers, no credentials) for bucket event sensors
# (var.bucket_sensors): per-entry resources, the on-demand wake (a push without
# IAP, a relay behind it), the code-server env in every topology, and the
# preconditions.

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      id    = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
  mock_resource "google_workflows_workflow" {
    defaults = {
      id = "projects/example-project/locations/us-central1/workflows/dagster-wake"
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

# --- Behind IAP the wake is a relay, not a push ---

run "iap_ondemand_relays_instead_of_pushing" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    path_prefix        = "/dagster"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
  }

  assert {
    condition = (
      length(google_pubsub_subscription.bucket_sensor_wake) == 0 &&
      length(google_pubsub_subscription.bucket_sensor) == 1 &&
      length(google_storage_notification.bucket_sensor) == 1
    )
    error_message = "Behind IAP there is no push wake subscription; the topic, notification and pull subscription stay."
  }

  assert {
    condition = (
      length(google_workflows_workflow.bucket_sensor_relay) == 1 &&
      google_workflows_workflow.bucket_sensor_relay[0].name == "dagster-wake" &&
      google_workflows_workflow.bucket_sensor_relay[0].region == "us-central1" &&
      google_workflows_workflow.bucket_sensor_relay[0].service_account == "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com" &&
      google_workflows_workflow.bucket_sensor_relay[0].deletion_protection == false &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "url: https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@example-project.iam.gserviceaccount.com:generateAccessToken") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "- openid") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "- https://www.googleapis.com/auth/userinfo.email") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "call: http.get") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "url: https://dagster-example.a.run.app/dagster/server_info") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "Authorization: $${\"Bearer \" + token.body.accessToken}") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "predicate: $${http.default_retry_predicate}") &&
      strcontains(google_workflows_workflow.bucket_sensor_relay[0].source_contents, "max_retries: 3")
    )
    error_message = "One workflow, run as the wake invoker, mints the invoker's openid/userinfo.email access token and GETs server_info under path_prefix, retrying only transient failures."
  }

  assert {
    condition = (
      keys(google_eventarc_trigger.bucket_sensor_relay) == ["landing_files"] &&
      google_eventarc_trigger.bucket_sensor_relay["landing_files"].name == "dagster-wake-landing-files" &&
      google_eventarc_trigger.bucket_sensor_relay["landing_files"].location == "us-central1" &&
      google_eventarc_trigger.bucket_sensor_relay["landing_files"].service_account == "sa@example-project.iam.gserviceaccount.com" &&
      google_eventarc_trigger.bucket_sensor_relay["landing_files"].transport[0].pubsub[0].topic == "projects/example-project/topics/mocked" &&
      google_eventarc_trigger.bucket_sensor_relay["landing_files"].destination[0].workflow == "projects/example-project/locations/us-central1/workflows/dagster-wake" &&
      one(google_eventarc_trigger.bucket_sensor_relay["landing_files"].matching_criteria).attribute == "type" &&
      one(google_eventarc_trigger.bucket_sensor_relay["landing_files"].matching_criteria).value == "google.cloud.pubsub.topic.v1.messagePublished"
    )
    error_message = "Each sensor's topic gets an Eventarc trigger, run as the wake invoker, that starts the workflow."
  }

  assert {
    condition = (
      google_project_iam_member.bucket_sensor_relay_invoker[0].role == "roles/workflows.invoker" &&
      google_project_iam_member.bucket_sensor_relay_invoker[0].member == "serviceAccount:sa@example-project.iam.gserviceaccount.com" &&
      google_service_account_iam_member.bucket_sensor_relay_token[0].role == "roles/iam.serviceAccountTokenCreator" &&
      google_service_account_iam_member.bucket_sensor_relay_token[0].service_account_id == "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com" &&
      google_service_account_iam_member.bucket_sensor_relay_token[0].member == "serviceAccount:sa@example-project.iam.gserviceaccount.com" &&
      google_iap_web_cloud_run_service_iam_member.wake_iap[0].role == "roles/iap.httpsResourceAccessor" &&
      length(google_cloud_run_v2_job.wake) == 0 &&
      length(google_cloud_scheduler_job.wake) == 0
    )
    error_message = "The invoker may start workflows and mint its own tokens, keeps its IAP access, and no wake Job or scheduler job appears without wake_schedules."
  }
}

run "no_iap_plans_no_relay" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    wake_schedules  = ["55 5 * * *"]
  }

  assert {
    condition = (
      keys(google_pubsub_subscription.bucket_sensor_wake) == ["landing_files"] &&
      length(google_workflows_workflow.bucket_sensor_relay) == 0 &&
      length(google_eventarc_trigger.bucket_sensor_relay) == 0 &&
      length(google_project_iam_member.bucket_sensor_relay_invoker) == 0 &&
      length(google_service_account_iam_member.bucket_sensor_relay_token) == 0 &&
      length(google_iap_web_cloud_run_service_iam_member.wake_iap) == 0 &&
      length(google_service_account.wake) == 1 &&
      length(google_cloud_run_v2_service_iam_member.wake_invoker) == 1 &&
      length(google_cloud_scheduler_job.wake) == 1
    )
    error_message = "Without IAP the push wake stays and no relay resource is planned."
  }
}

run "iap_two_sensors_two_triggers_one_workflow" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
    wake_schedules     = ["55 5 * * *"]
    bucket_sensors = {
      landing_files = { bucket = "example-landing" }
      partner_drops = { bucket = "partner-bucket", bucket_project = "partner-project" }
    }
  }

  assert {
    condition = (
      keys(google_eventarc_trigger.bucket_sensor_relay) == ["landing_files", "partner_drops"] &&
      google_eventarc_trigger.bucket_sensor_relay["partner_drops"].name == "dagster-wake-partner-drops" &&
      length(google_workflows_workflow.bucket_sensor_relay) == 1 &&
      length(google_project_iam_member.bucket_sensor_relay_invoker) == 1 &&
      length(google_service_account_iam_member.bucket_sensor_relay_token) == 1 &&
      length(google_pubsub_subscription.bucket_sensor_wake) == 0
    )
    error_message = "Two sensors give two triggers, keyed by sensor name, and one workflow."
  }

  assert {
    condition = (
      length(google_service_account.wake) == 1 &&
      length(google_iap_web_cloud_run_service_iam_member.wake_iap) == 1 &&
      length(google_cloud_run_v2_job.wake) == 1 &&
      length(google_cloud_scheduler_job.wake) == 1
    )
    error_message = "The relay and the wake_schedules wake Job share the one invoker account."
  }
}

run "iap_long_sensor_name_gives_a_valid_trigger_id" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    name_prefix        = "dagster-longer"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
    bucket_sensors = {
      a_sensor_name_long_enough_that_the_trigger_id_needs_cutting_xx_ = { bucket = "example-landing" }
    }
  }

  assert {
    condition = alltrue([
      for t in values(google_eventarc_trigger.bucket_sensor_relay) :
      length(t.name) <= 63 && can(regex("^dagster-longer-wake-[a-z0-9-]*[a-z0-9]-[0-9a-f]{8}$", t.name))
    ])
    error_message = "A trigger ID stays within 63 characters of lowercase letters, digits and hyphens."
  }
}

run "iap_trailing_underscore_does_not_collide" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
    bucket_sensors = {
      drops  = { bucket = "example-landing" }
      drops_ = { bucket = "example-landing" }
    }
  }

  assert {
    condition = (
      google_eventarc_trigger.bucket_sensor_relay["drops"].name == "dagster-wake-drops" &&
      google_eventarc_trigger.bucket_sensor_relay["drops_"].name != "dagster-wake-drops" &&
      can(regex("^dagster-wake-drops-[0-9a-f]{8}$", google_eventarc_trigger.bucket_sensor_relay["drops_"].name))
    )
    error_message = "A key ending in an underscore gets a hashed trigger ID that cannot collide with its trimmed twin."
  }
}

run "iap_split_and_consolidated_have_no_relay" {
  command = plan

  variables {
    deployment_mode    = "consolidated"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
  }

  assert {
    condition = (
      length(google_pubsub_subscription.bucket_sensor) == 1 &&
      length(google_pubsub_subscription.bucket_sensor_wake) == 0 &&
      length(google_workflows_workflow.bucket_sensor_relay) == 0 &&
      length(google_eventarc_trigger.bucket_sensor_relay) == 0 &&
      length(google_project_iam_member.bucket_sensor_relay_invoker) == 0 &&
      length(google_service_account.wake) == 0
    )
    error_message = "Consolidated behind IAP creates no wake of either kind."
  }
}

run "iap_split_has_no_relay" {
  command = plan

  variables {
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
  }

  assert {
    condition = (
      length(google_pubsub_subscription.bucket_sensor) == 1 &&
      length(google_pubsub_subscription.bucket_sensor_wake) == 0 &&
      length(google_workflows_workflow.bucket_sensor_relay) == 0 &&
      length(google_eventarc_trigger.bucket_sensor_relay) == 0 &&
      length(google_project_iam_member.bucket_sensor_relay_invoker) == 0 &&
      length(google_service_account.wake) == 0
    )
    error_message = "Split behind IAP creates no wake of either kind."
  }
}

run "iap_ondemand_without_sensors_has_no_relay" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    project_number     = "123456789"
    bucket_sensors     = {}
  }

  assert {
    condition = (
      length(google_workflows_workflow.bucket_sensor_relay) == 0 &&
      length(google_eventarc_trigger.bucket_sensor_relay) == 0 &&
      length(google_project_iam_member.bucket_sensor_relay_invoker) == 0 &&
      length(google_service_account_iam_member.bucket_sensor_relay_token) == 0
    )
    error_message = "IAP without bucket sensors creates no relay."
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
