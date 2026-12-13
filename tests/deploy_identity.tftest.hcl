# Offline tests (mocked providers, no credentials) for the deploy identity
# (var.deploy_identity): nothing when unset; when set, the pool and provider
# with the attribute condition, the account, and one grant per resource in
# split and single-instance topologies, with IAP access for verify only when
# asked for and IAP is on. Whether Google refuses the account outside its
# grants, and whether the condition admits a real token, is checked on a real
# deployment (plans/deploy-on-merge.md).

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
    }
  }
  mock_resource "google_iam_workload_identity_pool" {
    defaults = {
      name = "projects/123456789012/locations/global/workloadIdentityPools/dagster-deploy"
    }
  }
  mock_resource "google_iam_workload_identity_pool_provider" {
    defaults = {
      name = "projects/123456789012/locations/global/workloadIdentityPools/dagster-deploy/providers/github"
    }
  }
  mock_resource "google_project_iam_custom_role" {
    defaults = {
      name = "projects/example-project/roles/dagster_deploy_list_jobs"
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
  project_number  = "123456789012"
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
      time_zone     = "Etc/UTC"
      code_location = "pipeline"
    }
  }
}

run "unset_creates_nothing" {
  command = plan

  assert {
    condition = (
      length(google_iam_workload_identity_pool.deploy) == 0 &&
      length(google_iam_workload_identity_pool_provider.deploy) == 0 &&
      length(google_service_account.deploy) == 0 &&
      length(google_service_account_iam_member.deploy_wif) == 0 &&
      length(google_artifact_registry_repository_iam_member.deploy_push) == 0 &&
      length(google_cloud_run_v2_service_iam_member.deploy) == 0 &&
      length(google_cloud_run_v2_worker_pool_iam_member.deploy) == 0 &&
      length(google_cloud_run_v2_job_iam_member.deploy) == 0 &&
      length(google_project_iam_custom_role.deploy_list_jobs) == 0 &&
      length(google_project_iam_member.deploy_list_jobs) == 0 &&
      length(google_service_account_iam_member.deploy_act_as) == 0 &&
      length(google_iap_web_cloud_run_service_iam_member.deploy_verify) == 0
    )
    error_message = "Without deploy_identity nothing is created."
  }

  assert {
    condition     = output.deploy_workload_identity_provider == null && output.deploy_service_account_email == null
    error_message = "Without deploy_identity both outputs are null."
  }
}

run "on_single_instance_behind_iap_with_verify" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    wake_schedules     = ["55 5 * * *"]
    deploy_identity = {
      repository       = "example-org/example-pipeline"
      branches         = ["main", "release"]
      workflow         = ".github/workflows/deploy.yml"
      image_repository = "dagster"
      verify           = true
    }
  }

  assert {
    condition = (
      google_iam_workload_identity_pool.deploy[0].workload_identity_pool_id == "dagster-deploy" &&
      google_iam_workload_identity_pool_provider.deploy[0].workload_identity_pool_provider_id == "github" &&
      google_iam_workload_identity_pool_provider.deploy[0].oidc[0].issuer_uri == "https://token.actions.githubusercontent.com" &&
      google_iam_workload_identity_pool_provider.deploy[0].attribute_condition == join(" && ", [
        "assertion.repository == 'example-org/example-pipeline'",
        "(assertion.ref == 'refs/heads/main' || assertion.ref == 'refs/heads/release')",
        "(assertion.workflow_ref == 'example-org/example-pipeline/.github/workflows/deploy.yml@refs/heads/main' || assertion.workflow_ref == 'example-org/example-pipeline/.github/workflows/deploy.yml@refs/heads/release')",
        "(assertion.event_name == 'push' || assertion.event_name == 'workflow_dispatch')",
      ])
    )
    error_message = "The provider admits only the calling workflow file of the one repository, on its branches, on a push or a dispatch."
  }

  assert {
    condition = (
      google_service_account.deploy[0].account_id == "dagster-deploy" &&
      google_service_account_iam_member.deploy_wif[0].role == "roles/iam.workloadIdentityUser" &&
      google_service_account_iam_member.deploy_wif[0].member == "principalSet://iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/dagster-deploy/attribute.repository/example-org/example-pipeline"
    )
    error_message = "Only tokens through the deploy pool, from the one repository, may act as the deploy account."
  }

  assert {
    condition = (
      google_artifact_registry_repository_iam_member.deploy_push[0].project == "example-project" &&
      google_artifact_registry_repository_iam_member.deploy_push[0].location == "us-central1" &&
      google_artifact_registry_repository_iam_member.deploy_push[0].repository == "dagster" &&
      google_artifact_registry_repository_iam_member.deploy_push[0].role == "roles/artifactregistry.writer"
    )
    error_message = "Write on the one image repository, found in project_id and region from its id."
  }

  assert {
    condition = (
      keys(google_cloud_run_v2_service_iam_member.deploy) == ["instance"] &&
      google_cloud_run_v2_service_iam_member.deploy["instance"].name == "dagster" &&
      google_cloud_run_v2_service_iam_member.deploy["instance"].role == "roles/run.developer" &&
      length(google_cloud_run_v2_worker_pool_iam_member.deploy) == 0
    )
    error_message = "Update on the one service, and no worker pool outside split."
  }

  assert {
    condition = (
      toset(keys(google_cloud_run_v2_job_iam_member.deploy)) == toset(["run-worker-pipeline", "tick-pipeline", "wake"]) &&
      toset([for g in google_cloud_run_v2_job_iam_member.deploy : g.name]) == toset(flatten([output.cloud_run_jobs_by_image.webserver_image, values(output.cloud_run_jobs_by_image.code_locations)])) &&
      alltrue([for g in google_cloud_run_v2_job_iam_member.deploy : g.role == "roles/run.developer"])
    )
    error_message = "Update on each Job in cloud_run_jobs_by_image, one grant per Job."
  }

  assert {
    condition = (
      toset(keys(google_service_account_iam_member.deploy_act_as)) == toset(["dagster", "run-worker-pipeline", "wake"]) &&
      alltrue([for g in google_service_account_iam_member.deploy_act_as : g.role == "roles/iam.serviceAccountUser"])
    )
    error_message = "Act-as on the accounts the service and the Jobs run as, and no other."
  }

  assert {
    condition = (
      google_project_iam_custom_role.deploy_list_jobs[0].role_id == "dagster_deploy_list_jobs" &&
      google_project_iam_custom_role.deploy_list_jobs[0].permissions == toset(["run.jobs.list"]) &&
      google_project_iam_member.deploy_list_jobs[0].role == "projects/example-project/roles/dagster_deploy_list_jobs"
    )
    error_message = "The only project-level grant is a custom role holding run.jobs.list alone."
  }

  assert {
    condition = (
      length(google_iap_web_cloud_run_service_iam_member.deploy_verify) == 1 &&
      google_iap_web_cloud_run_service_iam_member.deploy_verify[0].cloud_run_service_name == "dagster" &&
      google_iap_web_cloud_run_service_iam_member.deploy_verify[0].role == "roles/iap.httpsResourceAccessor"
    )
    error_message = "verify with IAP on gives IAP access on the webserver."
  }

  assert {
    condition = (
      output.deploy_workload_identity_provider == "projects/123456789012/locations/global/workloadIdentityPools/dagster-deploy/providers/github" &&
      output.deploy_service_account_email == "sa@example-project.iam.gserviceaccount.com"
    )
    error_message = "The outputs carry the provider's full name and the account's email."
  }
}

run "on_split_without_iap" {
  command = plan

  variables {
    deployment_mode = "split"
    name_prefix     = "dagster-two"
    schedules       = {}
    code_locations = {
      a = {
        image             = "example.invalid/code-a:1"
        module_name       = "a.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
      b = {
        image             = "example.invalid/code-b:1"
        module_name       = "b.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
    }
    deploy_identity = {
      repository       = "example-org/example-pipeline"
      branches         = ["main"]
      workflow         = ".github/workflows/deploy.yml"
      image_repository = "projects/registry-project/locations/us/repositories/images"
      verify           = true
    }
  }

  assert {
    condition = (
      google_iam_workload_identity_pool.deploy[0].workload_identity_pool_id == "dagster-two-deploy" &&
      google_service_account.deploy[0].account_id == "dagster-two-deploy" &&
      google_project_iam_custom_role.deploy_list_jobs[0].role_id == "dagster_two_deploy_list_jobs"
    )
    error_message = "Names follow name_prefix, so two instances in a project get two identities."
  }

  assert {
    condition = (
      google_artifact_registry_repository_iam_member.deploy_push[0].project == "registry-project" &&
      google_artifact_registry_repository_iam_member.deploy_push[0].location == "us" &&
      google_artifact_registry_repository_iam_member.deploy_push[0].repository == "images"
    )
    error_message = "A full repository name is used as given, in another project if need be."
  }

  assert {
    condition = (
      toset(keys(google_cloud_run_v2_service_iam_member.deploy)) == toset(["webserver", "code-server-a", "code-server-b"]) &&
      toset([for g in google_cloud_run_v2_service_iam_member.deploy : g.name]) == toset(["dagster-two-webserver", "dagster-two-code-server-a", "dagster-two-code-server-b"]) &&
      google_cloud_run_v2_worker_pool_iam_member.deploy[0].name == "dagster-two-daemon" &&
      google_cloud_run_v2_worker_pool_iam_member.deploy[0].role == "roles/run.developer"
    )
    error_message = "Split: update on the webserver, each code server and the daemon worker pool."
  }

  assert {
    condition = (
      toset([for g in google_cloud_run_v2_job_iam_member.deploy : g.name]) == toset(["dagster-two-run-worker-a", "dagster-two-run-worker-b"]) &&
      toset(keys(google_service_account_iam_member.deploy_act_as)) == toset(["dagster", "run-worker-a", "run-worker-b"])
    )
    error_message = "Split: each run-worker Job, and act-as on the primary and run-worker accounts only (no wake Job, no wake account)."
  }

  assert {
    condition     = length(google_iap_web_cloud_run_service_iam_member.deploy_verify) == 0
    error_message = "Without IAP verify grants no IAP access."
  }
}

run "on_behind_iap_without_verify" {
  command = plan

  variables {
    deployment_mode    = "split"
    iap_allowed_domain = "example.com"
    schedules          = {}
    deploy_identity = {
      repository       = "example-org/example-pipeline"
      branches         = ["main"]
      workflow         = ".github/workflows/deploy.yml"
      image_repository = "dagster"
    }
  }

  assert {
    condition     = length(google_iap_web_cloud_run_service_iam_member.deploy_verify) == 0
    error_message = "verify defaults to false: no IAP access."
  }
}

run "rejects_a_ref_for_a_branch" {
  command = plan

  variables {
    deploy_identity = {
      repository       = "example-org/example-pipeline"
      branches         = ["refs/heads/main"]
      workflow         = ".github/workflows/deploy.yml"
      image_repository = "dagster"
    }
  }

  expect_failures = [var.deploy_identity]
}

run "rejects_no_branches" {
  command = plan

  variables {
    deploy_identity = {
      repository       = "example-org/example-pipeline"
      branches         = []
      workflow         = ".github/workflows/deploy.yml"
      image_repository = "dagster"
    }
  }

  expect_failures = [var.deploy_identity]
}

run "rejects_a_workflow_outside_workflows" {
  command = plan

  variables {
    deploy_identity = {
      repository       = "example-org/example-pipeline"
      branches         = ["main"]
      workflow         = "deploy.yml"
      image_repository = "dagster"
    }
  }

  expect_failures = [var.deploy_identity]
}
