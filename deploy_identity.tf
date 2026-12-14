# The keyless identity a GitHub Actions deploy workflow rolls this instance's
# images with (var.deploy_identity; the repo's .github/workflows/deploy.yml).
# Off unless deploy_identity is set. Lifted from an adopting project's deploy
# configuration and made generic.
#
# What the deploy account may do, and nothing more:
#   - push and read images in one Artifact Registry repository;
#   - update this instance's Cloud Run services, its daemon worker pool (split)
#     and every Job that runs an image input (cloud_run_jobs_by_image), each by
#     a grant on that one resource (roles/run.developer), never project-wide;
#   - deploy them as the identities they already run as
#     (roles/iam.serviceAccountUser on those accounts only), which Cloud Run
#     requires to create a revision;
#   - list Cloud Run Jobs in the project (one custom role holding only
#     run.jobs.list), so the workflow finds the Jobs by label. Listing is the one
#     thing that cannot be granted per Job; it reveals names and labels, and the
#     account can change none of the Jobs it is not granted on;
#   - with verify = true and IAP on, pass IAP to the webserver to ask Dagster a
#     read-only GraphQL question after a roll.
# No Secret Manager role, no bucket, no other project role. It cannot apply
# Terraform, read or change a secret, or touch another instance. The code it
# deploys runs as the instance's own accounts, which may read what they are
# granted: deploying is the same trust as merging to a deploying branch.
#
# Its own Workload Identity pool: a principalSet on a pool spans all of the
# pool's providers, so a pool shared with a broader provider would let that
# provider's tokens reach this account too. This pool has one provider whose
# condition admits only the calling workflow file in one repository, on the
# deploying branches, on a push or a manual dispatch.
#
# The condition is written against the claims GitHub puts in the token of a job
# that calls a reusable workflow (docs.github.com, "Using OpenID Connect with
# reusable workflows"): repository, ref, event_name and workflow_ref describe
# the CALLER (its repository and its own workflow file), and job_workflow_ref
# names the called workflow in this repository. So the condition names the
# calling repository's workflow file through workflow_ref, and holds whether
# the caller uses this repo's reusable workflow, the composite actions alone,
# or a pipeline of its own.

locals {
  deploy_enabled = var.deploy_identity != null
  deploy_member  = local.deploy_enabled ? "serviceAccount:${google_service_account.deploy[0].email}" : null

  deploy_repository = try(var.deploy_identity.repository, "-")
  deploy_refs       = [for b in try(var.deploy_identity.branches, []) : "refs/heads/${b}"]
  deploy_workflow_refs = [
    for r in local.deploy_refs : "${local.deploy_repository}/${try(var.deploy_identity.workflow, "-")}@${r}"
  ]
  deploy_condition = join(" && ", [
    "assertion.repository == '${local.deploy_repository}'",
    "(${join(" || ", [for r in local.deploy_refs : "assertion.ref == '${r}'"])})",
    "(${join(" || ", [for w in local.deploy_workflow_refs : "assertion.workflow_ref == '${w}'"])})",
    "(assertion.event_name == 'push' || assertion.event_name == 'workflow_dispatch')",
  ])

  # The Artifact Registry repository: an id in project_id/region, or a full name.
  deploy_image_repo_parts = local.deploy_enabled ? (
    startswith(var.deploy_identity.image_repository, "projects/")
    ? split("/", var.deploy_identity.image_repository)
    : ["projects", var.project_id, "locations", var.region, "repositories", var.deploy_identity.image_repository]
  ) : []

  # Every Cloud Run service of the instance (each carries an image input).
  deploy_services = local.deploy_enabled ? merge(
    local.uses_single_instance ? { instance = one(google_cloud_run_v2_service.consolidated[*].name) } : {},
    local.is_split ? { webserver = one(google_cloud_run_v2_service.webserver[*].name) } : {},
    { for k, s in google_cloud_run_v2_service.code_server : "code-server-${k}" => s.name },
  ) : {}

  # Every Job that runs an image input, the same set as cloud_run_jobs_by_image
  # (keyed by role so the keys are known at plan).
  deploy_jobs = local.deploy_enabled ? merge(
    { for k, j in google_cloud_run_v2_job.run_worker : "run-worker-${k}" => j.name },
    { for k, j in google_cloud_run_v2_job.schedule_tick : "tick-${k}" => j.name },
    { for i, j in google_cloud_run_v2_job.wake : "wake" => j.name },
  ) : {}

  # The identities those resources run as: the primary account (services and
  # the worker pool), each run-worker account (run-worker and tick Jobs) and the
  # wake account (the wake Job).
  deploy_runtime_accounts = local.deploy_enabled ? merge(
    { dagster = google_service_account.dagster.name },
    { for k, sa in google_service_account.run_worker : "run-worker-${k}" => sa.name },
    local.wake_job_enabled ? { wake = google_service_account.wake[0].name } : {},
  ) : {}
}

resource "google_iam_workload_identity_pool" "deploy" {
  count = local.deploy_enabled ? 1 : 0

  project                   = var.project_id
  workload_identity_pool_id = "${var.name_prefix}-deploy"
  display_name              = "Dagster deploy (${var.name_prefix})"
  description               = "Only ${try(var.deploy_identity.workflow, "")} in ${local.deploy_repository} on its deploying branches."
}

resource "google_iam_workload_identity_pool_provider" "deploy" {
  count = local.deploy_enabled ? 1 : 0

  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.deploy[0].workload_identity_pool_id
  workload_identity_pool_provider_id = "github"
  display_name                       = "GitHub deploy workflow"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }

  attribute_mapping = {
    "google.subject"         = "assertion.sub"
    "attribute.repository"   = "assertion.repository"
    "attribute.ref"          = "assertion.ref"
    "attribute.workflow_ref" = "assertion.workflow_ref"
  }

  attribute_condition = local.deploy_condition
}

resource "google_service_account" "deploy" {
  count = local.deploy_enabled ? 1 : 0

  project      = var.project_id
  account_id   = "${var.name_prefix}-deploy"
  display_name = "Dagster deploy workflow (${var.name_prefix})"
  description  = "Used by ${try(var.deploy_identity.workflow, "")} in ${local.deploy_repository} through Workload Identity Federation to push images and roll this instance's images. No key."
}

resource "google_service_account_iam_member" "deploy_wif" {
  count = local.deploy_enabled ? 1 : 0

  service_account_id = google_service_account.deploy[0].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.deploy[0].name}/attribute.repository/${local.deploy_repository}"
}

resource "google_artifact_registry_repository_iam_member" "deploy_push" {
  count = local.deploy_enabled ? 1 : 0

  project    = local.deploy_image_repo_parts[1]
  location   = local.deploy_image_repo_parts[3]
  repository = local.deploy_image_repo_parts[5]
  role       = "roles/artifactregistry.writer"
  member     = local.deploy_member
}

resource "google_cloud_run_v2_service_iam_member" "deploy" {
  for_each = local.deploy_services

  provider = google-beta
  project  = var.project_id
  location = var.region
  name     = each.value
  role     = "roles/run.developer"
  member   = local.deploy_member
}

resource "google_cloud_run_v2_worker_pool_iam_member" "deploy" {
  count = local.deploy_enabled && local.is_split ? 1 : 0

  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_worker_pool.daemon[0].name
  role     = "roles/run.developer"
  member   = local.deploy_member
}

resource "google_cloud_run_v2_job_iam_member" "deploy" {
  for_each = local.deploy_jobs

  project  = var.project_id
  location = var.region
  name     = each.value
  role     = "roles/run.developer"
  member   = local.deploy_member
}

# Finding the Jobs by label (gcloud run jobs list) needs run.jobs.list, which
# no narrower resource than the project holds, and no predefined role holds
# less than every Cloud Run read.
resource "google_project_iam_custom_role" "deploy_list_jobs" {
  count = local.deploy_enabled ? 1 : 0

  project     = var.project_id
  role_id     = "${replace(var.name_prefix, "-", "_")}_deploy_list_jobs"
  title       = "Dagster deploy: list Cloud Run Jobs (${var.name_prefix})"
  description = "Lets the Dagster deploy workflow list Cloud Run Jobs to find the ones to roll by label"
  permissions = ["run.jobs.list"]
}

resource "google_project_iam_member" "deploy_list_jobs" {
  count = local.deploy_enabled ? 1 : 0

  project = var.project_id
  role    = google_project_iam_custom_role.deploy_list_jobs[0].name
  member  = local.deploy_member
}

resource "google_service_account_iam_member" "deploy_act_as" {
  for_each = local.deploy_runtime_accounts

  service_account_id = each.value
  role               = "roles/iam.serviceAccountUser"
  member             = local.deploy_member
}

# Optional: lets the workflow pass IAP to ask GraphQL after a roll. Through IAP
# there are no Dagster roles, so this is a way to call Dagster (and so to launch
# runs) for an identity that can already replace its code.
resource "google_iap_web_cloud_run_service_iam_member" "deploy_verify" {
  count = local.deploy_enabled && try(var.deploy_identity.verify, false) && var.iap_allowed_domain != null ? 1 : 0

  provider               = google-beta
  project                = var.project_number # Must use project number, not ID
  location               = var.region
  cloud_run_service_name = local.webserver_service_name
  role                   = "roles/iap.httpsResourceAccessor"
  member                 = local.deploy_member
}
