# Offline tests (mocked providers, no credentials) for where images come from
# (var.images_from): "inputs" reads nothing and changes nothing; "live" reads a
# null image from what runs, keeps a given one, and fails a plan for a deploy
# stopped halfway or a missing container. What runs is stood in for by
# override_module on modules/live_images (the reads). A read of a resource that
# does not exist (the provider's own "not found" error) cannot be mocked and is
# checked on a real deployment.

mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name  = "projects/example-project/serviceAccounts/sa@example-project.iam.gserviceaccount.com"
      email = "sa@example-project.iam.gserviceaccount.com"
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
  webserver_image = "example.invalid/webserver:given"
  daemon_image    = "example.invalid/daemon:given"
  code_locations = {
    pipeline = {
      image             = "example.invalid/code:given"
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

# --- "inputs" (the default) ----------------------------------------------------

run "inputs_reads_nothing_and_uses_the_inputs" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    wake_schedules     = ["55 5 * * *"]
  }

  assert {
    condition     = length(module.live_images) == 0 && !local.live_read_any
    error_message = "With the default images_from nothing is read."
  }

  assert {
    condition = (
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "webserver"] == ["example.invalid/webserver:given"] &&
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "daemon"] == ["example.invalid/daemon:given"] &&
      google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code:given" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code:given" &&
      google_cloud_run_v2_job.wake[0].template[0].template[0].containers[0].image == "example.invalid/webserver:given"
    )
    error_message = "Every resource runs the given images."
  }

  assert {
    condition = (
      output.images.webserver_image.source == "given" &&
      output.images.daemon_image.source == "given" &&
      output.images.code_locations["pipeline"].source == "given" &&
      output.images.code_locations["pipeline"].image == "example.invalid/code:given" &&
      join(",", output.images.webserver_image.resources) == join(",", ["service dagster", "job dagster-wake"]) &&
      join(",", output.images.code_locations["pipeline"].resources) == join(",", ["service dagster", "job dagster-run-worker-pipeline", "job dagster-tick-pipeline"])
    )
    error_message = "The images output says every image was given, and which resources carry it."
  }
}

run "inputs_rejects_a_null_image" {
  command = plan

  variables {
    webserver_image = null
  }

  expect_failures = [google_service_account.dagster]
}

run "inputs_allows_no_daemon_image_without_a_daemon" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    ondemand_daemon = "none"
    daemon_image    = null
    schedules       = {}
  }

  assert {
    condition     = output.images.daemon_image.image == null && length(output.images.daemon_image.resources) == 0
    error_message = "With no daemon the daemon image is unused."
  }
}

# --- "live", single-instance ------------------------------------------------------

run "live_single_instance_keeps_what_runs" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    wake_schedules     = ["55 5 * * *"]
    images_from        = "live"
    webserver_image    = null
    daemon_image       = null
    code_locations = {
      pipeline = {
        module_name       = "pipeline.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
    }
  }

  override_module {
    target = module.live_images
    outputs = {
      services = {
        dagster = {
          code-server = "example.invalid/code@sha256:cccc"
          webserver   = "example.invalid/webserver@sha256:aaaa"
          daemon      = "example.invalid/daemon@sha256:bbbb"
        }
      }
      worker_pools = {}
      jobs = {
        dagster-run-worker-pipeline = "example.invalid/code@sha256:cccc"
        dagster-tick-pipeline       = "example.invalid/code@sha256:cccc"
        dagster-wake                = "example.invalid/webserver@sha256:aaaa"
      }
    }
  }

  assert {
    condition = (
      length(module.live_images) == 1 &&
      local.live_read_services == toset(["dagster"]) &&
      length(local.live_read_worker_pools) == 0 &&
      local.live_read_jobs == toset(["dagster-run-worker-pipeline", "dagster-tick-pipeline", "dagster-wake"])
    )
    error_message = "The single service and every Job that carries an image are read."
  }

  assert {
    condition = (
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "webserver"] == ["example.invalid/webserver@sha256:aaaa"] &&
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "daemon"] == ["example.invalid/daemon@sha256:bbbb"] &&
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "code-server"] == ["example.invalid/code@sha256:cccc"] &&
      contains([for e in [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c if c.name == "code-server"][0].env : "${e.name}=${coalesce(e.value, "-")}"], "DAGSTER_CURRENT_IMAGE=example.invalid/code@sha256:cccc") &&
      google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code@sha256:cccc" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code@sha256:cccc" &&
      google_cloud_run_v2_job.wake[0].template[0].template[0].containers[0].image == "example.invalid/webserver@sha256:aaaa"
    )
    error_message = "Every resource is planned with the image it runs now, DAGSTER_CURRENT_IMAGE included."
  }

  assert {
    condition = (
      output.images.webserver_image.source == "live" &&
      output.images.daemon_image.source == "live" &&
      output.images.code_locations["pipeline"].source == "live" &&
      output.images.webserver_image.image == "example.invalid/webserver@sha256:aaaa"
    )
    error_message = "The images output says the images were read live."
  }
}

run "live_given_image_wins_and_is_not_read" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    images_from     = "live"
    daemon_image    = null
    # webserver_image and the code image stay given (file-level variables).
  }

  override_module {
    target = module.live_images
    outputs = {
      services = {
        dagster = {
          code-server = "example.invalid/code@sha256:cccc"
          webserver   = "example.invalid/webserver@sha256:aaaa"
          daemon      = "example.invalid/daemon@sha256:bbbb"
        }
      }
      worker_pools = {}
      jobs         = {}
    }
  }

  assert {
    condition = (
      local.live_read_services == toset(["dagster"]) &&
      length(local.live_read_jobs) == 0 &&
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "webserver"] == ["example.invalid/webserver:given"] &&
      [for c in google_cloud_run_v2_service.consolidated[0].template[0].containers : c.image if c.name == "daemon"] == ["example.invalid/daemon@sha256:bbbb"] &&
      google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code:given" &&
      output.images.webserver_image.source == "given" &&
      output.images.daemon_image.source == "live"
    )
    error_message = "A given image is used as given and its Jobs are not read; a null one is read."
  }
}

run "live_all_given_reads_nothing" {
  command = plan

  variables {
    deployment_mode = "split"
    images_from     = "live"
  }

  assert {
    condition     = length(module.live_images) == 0 && google_cloud_run_v2_service.webserver[0].template[0].containers[0].image == "example.invalid/webserver:given"
    error_message = "With every image given (a bootstrap) nothing is read."
  }
}

run "live_missing_container_fails" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    images_from     = "live"
    daemon_image    = null
  }

  # The service runs without the daemon sidecar (it was just switched on).
  override_module {
    target = module.live_images
    outputs = {
      services = {
        dagster = {
          code-server = "example.invalid/code@sha256:cccc"
          webserver   = "example.invalid/webserver@sha256:aaaa"
        }
      }
      worker_pools = {}
      jobs         = {}
    }
  }

  expect_failures = [google_service_account.dagster]
}

run "live_halfway_deploy_fails" {
  command = plan

  variables {
    deployment_mode = "on-demand"
    images_from     = "live"
    code_locations = {
      pipeline = {
        module_name       = "pipeline.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
    }
  }

  # The service rolled; the run-worker Job did not.
  override_module {
    target = module.live_images
    outputs = {
      services = {
        dagster = {
          code-server = "example.invalid/code@sha256:new"
          webserver   = "example.invalid/webserver@sha256:aaaa"
          daemon      = "example.invalid/daemon@sha256:bbbb"
        }
      }
      worker_pools = {}
      jobs = {
        dagster-run-worker-pipeline = "example.invalid/code@sha256:old"
        dagster-tick-pipeline       = "example.invalid/code@sha256:new"
      }
    }
  }

  expect_failures = [google_cloud_run_v2_job.run_worker]
}

run "live_halfway_wake_job_fails" {
  command = plan

  variables {
    deployment_mode    = "on-demand"
    iap_allowed_domain = "example.com"
    wake_schedules     = ["55 5 * * *"]
    images_from        = "live"
    webserver_image    = null
  }

  override_module {
    target = module.live_images
    outputs = {
      services = {
        dagster = {
          code-server = "example.invalid/code@sha256:cccc"
          webserver   = "example.invalid/webserver@sha256:new"
          daemon      = "example.invalid/daemon@sha256:bbbb"
        }
      }
      worker_pools = {}
      jobs = {
        dagster-wake = "example.invalid/webserver@sha256:old"
      }
    }
  }

  expect_failures = [google_cloud_run_v2_job.wake]
}

# --- "live", split ------------------------------------------------------------------

run "live_split_reads_each_resource" {
  command = plan

  variables {
    deployment_mode = "split"
    images_from     = "live"
    webserver_image = null
    daemon_image    = null
    code_locations = {
      pipeline = {
        module_name       = "pipeline.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
      b = {
        image             = "example.invalid/code-b:given"
        module_name       = "b.definitions"
        port              = 3030
        run_worker_cpu    = "1"
        run_worker_memory = "2Gi"
      }
    }
  }

  override_module {
    target = module.live_images
    outputs = {
      services = {
        dagster-webserver            = { webserver = "example.invalid/webserver@sha256:aaaa" }
        dagster-code-server-pipeline = { code-server = "example.invalid/code@sha256:cccc" }
      }
      worker_pools = {
        dagster-daemon = { daemon = "example.invalid/daemon@sha256:bbbb" }
      }
      jobs = {
        dagster-run-worker-pipeline = "example.invalid/code@sha256:cccc"
        dagster-tick-pipeline       = "example.invalid/code@sha256:cccc"
      }
    }
  }

  assert {
    condition = (
      local.live_read_services == toset(["dagster-webserver", "dagster-code-server-pipeline"]) &&
      local.live_read_worker_pools == toset(["dagster-daemon"]) &&
      local.live_read_jobs == toset(["dagster-run-worker-pipeline", "dagster-tick-pipeline"])
    )
    error_message = "Split reads the webserver service, the daemon worker pool and the code server and Jobs of each location whose image is null, and nothing for a given one."
  }

  assert {
    condition = (
      google_cloud_run_v2_service.webserver[0].template[0].containers[0].image == "example.invalid/webserver@sha256:aaaa" &&
      google_cloud_run_v2_worker_pool.daemon[0].template[0].containers[0].image == "example.invalid/daemon@sha256:bbbb" &&
      google_cloud_run_v2_service.code_server["pipeline"].template[0].containers[0].image == "example.invalid/code@sha256:cccc" &&
      google_cloud_run_v2_job.run_worker["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code@sha256:cccc" &&
      google_cloud_run_v2_job.schedule_tick["pipeline"].template[0].template[0].containers[0].image == "example.invalid/code@sha256:cccc" &&
      google_cloud_run_v2_service.code_server["b"].template[0].containers[0].image == "example.invalid/code-b:given" &&
      google_cloud_run_v2_job.run_worker["b"].template[0].template[0].containers[0].image == "example.invalid/code-b:given"
    )
    error_message = "Each split resource is planned with what it runs now, or the given image."
  }

  assert {
    condition = (
      join(",", output.images.daemon_image.resources) == join(",", ["worker pool dagster-daemon"]) &&
      join(",", output.images.code_locations["pipeline"].resources) == join(",", ["service dagster-code-server-pipeline", "job dagster-run-worker-pipeline", "job dagster-tick-pipeline"]) &&
      output.images.code_locations["pipeline"].source == "live" &&
      output.images.code_locations["b"].source == "given"
    )
    error_message = "The images output names the split resources."
  }
}
