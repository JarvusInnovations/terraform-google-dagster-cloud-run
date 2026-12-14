# The images every resource is planned with (var.images_from).
#
# "inputs" (the default): the image inputs, as given. Nothing is read, and a
# null image fails a precondition on google_service_account.dagster.
#
# "live": a consumer whose deploy workflow rolls images outside Terraform (the
# repo's .github/workflows/deploy.yml) leaves the image inputs null, and each is
# read at plan time from what the instance runs now, so a plan after a roll
# shows no image change and an unrelated apply never rolls images back. Every
# resource that carries a null image input is read (modules/live_images): the
# webserver, daemon and each code server from their containers, each Job from
# its own template. A given image is used as given, and nothing that carries it
# is read (to bootstrap before anything runs, or to pin by hand).
#
# Terraform stays the only writer of everything but the image references, and
# never ignores them: it reads them. There is no ignore_changes anywhere
# (principles: Terraform is the image mover).
#
# Two things stop the plan instead of planning something wrong:
#   - nothing running to read a null image from. When the resource itself does
#     not exist yet, the provider's data source fails with "<name> not found"
#     before any check here runs; when it exists without the container (the
#     daemon sidecar just switched on), a precondition on
#     google_service_account.dagster says so. Either way: give the image once.
#   - resources that should run the same image running different ones (a deploy
#     stopped halfway): a precondition on each Job that carries the image names
#     the Job, the service and both images.
#
# The read module has count = 0 unless something is read, so an existing
# consumer on "inputs" sees no new address and no changed value.

locals {
  images_live = var.images_from == "live"

  # Which inputs are read. The daemon image is unused (and may stay null) in
  # on-demand with ondemand_daemon = "none".
  daemon_used    = local.is_split || local.runs_daemon_sidecar
  read_webserver = local.images_live && var.webserver_image == null
  read_daemon    = local.images_live && var.daemon_image == null && local.daemon_used
  read_locations = local.images_live ? toset([for k, v in var.code_locations : k if v.image == null]) : toset([])

  # The names the module gives the resources that carry each image input.
  webserver_service_name_for_images = local.uses_single_instance ? var.name_prefix : "${var.name_prefix}-webserver"
  code_server_service_names         = { for k in keys(var.code_locations) : k => local.uses_single_instance ? var.name_prefix : "${var.name_prefix}-code-server-${k}" }
  daemon_worker_pool_name           = "${var.name_prefix}-daemon"
  run_worker_job_names              = { for k in keys(var.code_locations) : k => "${var.name_prefix}-run-worker-${k}" }
  tick_job_names                    = { for k in local.schedule_locations : k => "${var.name_prefix}-tick-${k}" }
  wake_job_name                     = "${var.name_prefix}-wake"

  # What to read.
  live_read_services = toset(concat(
    local.read_webserver ? [local.webserver_service_name_for_images] : [],
    local.read_daemon && local.uses_single_instance ? [var.name_prefix] : [],
    [for k in local.read_locations : local.code_server_service_names[k]],
  ))
  live_read_worker_pools = toset(local.read_daemon && local.is_split ? [local.daemon_worker_pool_name] : [])
  live_read_jobs = toset(concat(
    [for k in local.read_locations : local.run_worker_job_names[k]],
    [for k in local.read_locations : local.tick_job_names[k] if contains(local.schedule_locations, k)],
    local.read_webserver && local.wake_job_enabled ? [local.wake_job_name] : [],
  ))
  live_read_any = length(local.live_read_services) + length(local.live_read_worker_pools) + length(local.live_read_jobs) > 0

  live_services     = try(module.live_images[0].services, {})
  live_worker_pools = try(module.live_images[0].worker_pools, {})
  live_jobs         = try(module.live_images[0].jobs, {})

  # What each resource is planned with.
  webserver_image = var.webserver_image != null ? var.webserver_image : (
    local.read_webserver ? lookup(lookup(local.live_services, local.webserver_service_name_for_images, {}), "webserver", null) : null
  )
  daemon_image = var.daemon_image != null ? var.daemon_image : (
    !local.read_daemon ? null :
    local.uses_single_instance ? lookup(lookup(local.live_services, var.name_prefix, {}), "daemon", null) :
    lookup(lookup(local.live_worker_pools, local.daemon_worker_pool_name, {}), "daemon", null)
  )
  code_location_images = {
    for k, v in var.code_locations : k => v.image != null ? v.image : (
      contains(local.read_locations, k) ? lookup(lookup(local.live_services, local.code_server_service_names[k], {}), "code-server", null) : null
    )
  }

  # Each null input read live that came back empty: the resource exists but
  # runs no such container.
  live_missing = concat(
    local.read_webserver && local.webserver_image == null ? ["webserver_image (no webserver container in service ${local.webserver_service_name_for_images})"] : [],
    local.read_daemon && local.daemon_image == null ? ["daemon_image (no daemon container in ${local.uses_single_instance ? "service ${var.name_prefix}" : "worker pool ${local.daemon_worker_pool_name}"})"] : [],
    [for k in local.read_locations : "code_locations[\"${k}\"].image (no code-server container in service ${local.code_server_service_names[k]})" if local.code_location_images[k] == null],
  )

  # Human-readable holders, for messages and the images output.
  webserver_holder   = "service ${local.webserver_service_name_for_images}"
  daemon_holder      = local.uses_single_instance ? "service ${var.name_prefix}" : "worker pool ${local.daemon_worker_pool_name}"
  code_server_holder = { for k, n in local.code_server_service_names : k => "service ${n}" }

  # A Job read live that runs another image than its service: a deploy stopped
  # halfway. Job name -> true when it agrees (or was not read).
  live_job_agrees = merge(
    { for k, n in local.run_worker_job_names : n => !contains(local.read_locations, k) || lookup(local.live_jobs, n, null) == local.code_location_images[k] },
    { for k, n in local.tick_job_names : n => !contains(local.read_locations, k) || lookup(local.live_jobs, n, null) == local.code_location_images[k] },
    { (local.wake_job_name) = !(local.read_webserver && local.wake_job_enabled) || lookup(local.live_jobs, local.wake_job_name, null) == local.webserver_image },
  )
}

module "live_images" {
  source = "./modules/live_images"
  count  = local.live_read_any ? 1 : 0

  project_id   = var.project_id
  region       = var.region
  services     = local.live_read_services
  worker_pools = local.live_read_worker_pools
  jobs         = local.live_read_jobs
}
