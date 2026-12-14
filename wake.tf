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
#
# Without IAP the Cloud Scheduler job GETs /server_info itself with an OIDC
# token, which Cloud Run checks.
#
# With IAP (iap_allowed_domain set) that cannot work: IAP accepts a service
# account's OIDC token only when its audience is an OAuth client ID, which
# Google's managed IAP client does not give, and Cloud Scheduler attaches an
# OAuth access token only to a *.googleapis.com host (the API answers 400
# "Invalid url for HttpRequest.oauth_token" for any other). So the Cloud
# Scheduler job instead runs a small wake Cloud Run Job through the Cloud Run
# Admin API (a googleapis.com host, with an access token, as the schedule tick
# jobs are fired), and that Job makes the request: a GET of /server_info with an
# access token of its own identity (the same invoker account) carrying the
# openid and userinfo.email scopes, which IAP admits. The Job runs the
# webserver image with an inline, standard-library-only Python command, so it
# needs no kit file. A non-2xx answer fails the task, and the Job's own retries
# try again (the Admin API acknowledges once the execution exists, so Cloud
# Scheduler's retry cannot see how the wake ended). Bucket sensors' Pub/Sub wake
# pushes can carry only an OIDC token, so behind IAP they are replaced by a
# relay through Eventarc and Workflows (bucket_sensors.tf).
# Mode/daemon checks are preconditions on google_service_account.dagster.

locals {
  # The invoker account serves both wake carriers: Cloud Scheduler jobs
  # (wake_schedules) and bucket sensors' push subscriptions, or their relay
  # behind IAP (bucket_sensors.tf).
  # Its addresses stay count-indexed [0] whichever feature turns it on, and its
  # description is left as first released so existing deployments see no diff.
  wakes_enabled = length(var.wake_schedules) > 0 || local.bucket_sensor_wakes_enabled

  # Behind IAP, wake_schedules jobs run the wake Job instead of calling the
  # service (header above).
  wake_job_enabled = length(var.wake_schedules) > 0 && var.iap_allowed_domain != null

  # The wake Job's command: standard library only, no kit. The access token
  # comes from the metadata server with the scopes IAP needs, the same token
  # the schedule tick's wake gets through google-auth.
  wake_job_script = <<-EOT
    import json, os, sys, urllib.error, urllib.request
    md = ("http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"
          "?scopes=openid,https://www.googleapis.com/auth/userinfo.email")
    req = urllib.request.Request(md, headers={"Metadata-Flavor": "Google"})
    token = json.load(urllib.request.urlopen(req, timeout=30))["access_token"]
    url = os.environ["DAGSTER_WAKE_URL"]
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
    try:
        status = urllib.request.urlopen(req, timeout=300).status
    except urllib.error.HTTPError as exc:
        status = exc.code
    print("wake " + url + ": HTTP " + str(status), flush=True)
    sys.exit(0 if 200 <= status < 300 else 1)
  EOT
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

# The wake Job behind IAP: runs as the invoker account, which IAP admits
# (wake_iap above), and GETs /server_info with its own access token.
resource "google_cloud_run_v2_job" "wake" {
  count = local.wake_job_enabled ? 1 : 0

  name     = "${var.name_prefix}-wake"
  location = var.region
  project  = var.project_id

  deletion_protection = false

  labels = local.job_labels_webserver

  template {
    template {
      service_account = google_service_account.wake[0].email

      # A failed wake (non-2xx, or no answer) exits non-zero and the task is
      # retried here; Cloud Scheduler only starts the execution.
      max_retries = 3
      timeout     = "600s"

      containers {
        name    = "wake"
        image   = local.webserver_image
        command = ["python3", "-c", local.wake_job_script]

        env {
          name  = "DAGSTER_WAKE_URL"
          value = "${local.webserver_service_uri}${var.path_prefix}/server_info"
        }

        resources {
          limits = {
            cpu    = "1"
            memory = "512Mi"
          }
        }
      }
    }
  }

  depends_on = [google_iap_web_cloud_run_service_iam_member.wake_iap]

  # images_from = "live": a Job read live must run what its service runs (images.tf).
  lifecycle {
    precondition {
      condition     = local.live_job_agrees[local.wake_job_name]
      error_message = "images_from = \"live\": a deploy stopped halfway. Job ${local.wake_job_name} runs ${coalesce(lookup(local.live_jobs, local.wake_job_name, null), "nothing")} but ${local.webserver_holder} runs ${coalesce(local.webserver_image, "nothing")}. Run the deploy workflow again (or for the last good commit, to roll back), or give webserver_image to pin it."
    }
  }
}

# Cloud Scheduler runs the wake Job as the invoker account: roles/run.invoker
# on that one Job (run.jobs.run; no argument overrides are sent).
resource "google_cloud_run_v2_job_iam_member" "wake_job_runner" {
  count = local.wake_job_enabled ? 1 : 0

  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_job.wake[0].name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.wake[0].email}"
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

  # Without IAP: GET the service with an OIDC token. Behind IAP: run the wake
  # Job through the Cloud Run Admin API with an access token (header above).
  http_target {
    http_method = local.wake_job_enabled ? "POST" : "GET"
    uri = (
      local.wake_job_enabled
      ? "https://run.googleapis.com/v2/projects/${var.project_id}/locations/${var.region}/jobs/${google_cloud_run_v2_job.wake[0].name}:run"
      : "${local.webserver_service_uri}${var.path_prefix}/server_info"
    )
    headers = local.wake_job_enabled ? { "Content-Type" = "application/json" } : null
    body    = local.wake_job_enabled ? base64encode("{}") : null

    dynamic "oidc_token" {
      for_each = local.wake_job_enabled ? [] : [1]
      content {
        service_account_email = google_service_account.wake[0].email
        audience              = local.webserver_service_uri
      }
    }

    dynamic "oauth_token" {
      for_each = local.wake_job_enabled ? [1] : []
      content {
        service_account_email = google_service_account.wake[0].email
        scope                 = "https://www.googleapis.com/auth/cloud-platform"
      }
    }
  }

  depends_on = [
    google_cloud_run_v2_service_iam_member.wake_invoker,
    google_iap_web_cloud_run_service_iam_member.wake_iap,
    google_cloud_run_v2_job_iam_member.wake_job_runner,
  ]
}
