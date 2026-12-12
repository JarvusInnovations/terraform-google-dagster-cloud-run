# Optional wake-ups for deployment_mode = "on-demand" (var.wake_schedules, and
# the invoker identity bucket sensors' wake pushes use; see bucket_sensors.tf).
#
# An on-demand instance runs its daemon sidecar only while the instance is up,
# so schedules fire only then. Each entry in var.wake_schedules creates a Cloud
# Scheduler job that makes an authenticated GET to the webserver's /server_info
# shortly before a Dagster schedule's cron time; Cloud Run then keeps the
# instance up for its idle window (about 15 minutes, not guaranteed) and the
# daemon ticks through the schedule. The consumer writes each cron already
# offset; nothing here reads Dagster's schedule definitions.
#
# The job authenticates as a dedicated invoker service account that holds only
# roles/run.invoker on the webserver Service, and IAP access when IAP is on.
# Without IAP it sends an OIDC token, which Cloud Run checks. With IAP, IAP
# checks the request first and accepts a service account's OIDC token only when
# its audience is an OAuth client ID, which Google's managed IAP client does not
# give; so with iap_allowed_domain set the job sends an OAuth access token with
# the openid and userinfo.email scopes instead. (Bucket sensors' Pub/Sub wake
# pushes can carry only an OIDC token, so behind IAP they are still refused.)
# Mode/daemon checks are preconditions on google_service_account.dagster.

locals {
  # The invoker account serves both wake carriers: Cloud Scheduler jobs
  # (wake_schedules) and bucket sensors' push subscriptions (bucket_sensors.tf).
  # Its addresses stay count-indexed [0] whichever feature turns it on, and its
  # description is left as first released so existing deployments see no diff.
  wakes_enabled = length(var.wake_schedules) > 0 || local.bucket_sensor_wakes_enabled
}

resource "google_service_account" "wake" {
  count = local.wakes_enabled ? 1 : 0

  account_id   = "${var.name_prefix}-wake"
  display_name = "Dagster Wake Invoker"
  description  = "Cloud Scheduler identity that wakes the on-demand Dagster service before scheduled runs"
  project      = var.project_id
}

resource "google_cloud_run_v2_service_iam_member" "wake_invoker" {
  count = local.wakes_enabled ? 1 : 0

  provider = google-beta
  name     = local.webserver_service_name
  location = var.region
  project  = var.project_id
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.wake[0].email}"
}

resource "google_iap_web_cloud_run_service_iam_member" "wake_iap" {
  count = local.wakes_enabled && var.iap_allowed_domain != null ? 1 : 0

  provider               = google-beta
  project                = var.project_number # Must use project number, not ID
  location               = var.region
  cloud_run_service_name = local.webserver_service_name
  role                   = "roles/iap.httpsResourceAccessor"
  member                 = "serviceAccount:${google_service_account.wake[0].email}"
}

resource "google_cloud_scheduler_job" "wake" {
  # Keyed by the cron string so adding or removing one entry leaves the others.
  for_each = toset(var.wake_schedules)

  name        = "${var.name_prefix}-wake-${substr(sha1(each.key), 0, 8)}"
  description = "Wake the on-demand Dagster service (${each.key})"
  project     = var.project_id
  region      = var.region
  schedule    = each.key
  time_zone   = var.wake_time_zone

  # A cold start runs the code server's startup probe before the webserver
  # answers; allow for it.
  attempt_deadline = "320s"

  http_target {
    http_method = "GET"
    uri         = "${local.webserver_service_uri}${var.path_prefix}/server_info"

    dynamic "oidc_token" {
      for_each = var.iap_allowed_domain == null ? [1] : []
      content {
        service_account_email = google_service_account.wake[0].email
        audience              = local.webserver_service_uri
      }
    }

    dynamic "oauth_token" {
      for_each = var.iap_allowed_domain != null ? [1] : []
      content {
        service_account_email = google_service_account.wake[0].email
        scope                 = "openid https://www.googleapis.com/auth/userinfo.email"
      }
    }
  }

  depends_on = [
    google_cloud_run_v2_service_iam_member.wake_invoker,
    google_iap_web_cloud_run_service_iam_member.wake_iap,
  ]
}
