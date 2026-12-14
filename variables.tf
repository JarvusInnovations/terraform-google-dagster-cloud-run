# Required variables
variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region for resources"
  type        = string
}

variable "cloud_sql_connection_name" {
  description = <<-EOT
    Cloud SQL instance connection name (project:region:instance) for Postgres run
    storage. Null (the default) runs without any SQL database: no database, user,
    password, secrets, cloudsql.client grants, socket volumes, proxy sidecar, or
    DAGSTER_POSTGRES_URL are created. The images' dagster.yaml must then configure
    a storage backend that needs no SQL database (see state_bucket).
  EOT
  type        = string
  default     = null
}

variable "use_cloud_sql" {
  description = "Whether to wire Cloud SQL. Null (default) infers it from cloud_sql_connection_name != null. Set true when the connection name is only known after apply (e.g. the instance is created in the same configuration, or is being replaced): count/for_each cannot branch on an unknown value."
  type        = bool
  default     = null
}

variable "name_prefix" {
  description = "Prefix for every project-unique name the module creates (Cloud Run services, Worker Pool and Jobs, service account IDs, secret IDs, bucket names), so two instances can share one project. The default reproduces the historical names exactly. It is also the primary service account ID, so it must be 6-20 characters."
  type        = string
  default     = "dagster"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,18}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 6-20 characters: a lowercase letter, then lowercase letters, digits or hyphens, not ending in a hyphen."
  }
}

variable "state_bucket" {
  description = <<-EOT
    Optional GCS bucket for Dagster storage backends that keep state in object
    storage. Null (default) creates and injects nothing. When set, the primary SA
    and every run-worker SA get roles/storage.objectUser on the bucket, and every
    container and run-worker Job receive DAGSTER_STATE_BUCKET (plus
    DAGSTER_STATE_PREFIX when prefix is set). Fields:
      - name:   bucket name. Required when create = false; defaults to
                "<name_prefix>-state-<project_id>" when create = true.
      - create: create a private bucket (uniform access, public access
                prevention enforced, no lifecycle delete rule) instead of using
                an existing one. Default false.
      - prefix: optional object prefix passed as DAGSTER_STATE_PREFIX.
    Never point this at the logs bucket: that has a 30-day delete rule.
  EOT
  type = object({
    name   = optional(string)
    create = optional(bool, false)
    prefix = optional(string)
  })
  default = null

  validation {
    condition     = var.state_bucket == null || try(var.state_bucket.create || var.state_bucket.name != null, false)
    error_message = "state_bucket.name is required unless state_bucket.create = true."
  }
}

# Generic consumer-domain wiring.
# The module deliberately has no project-specific variables (bucket names,
# API-credential secrets, etc.); consumers express those through these maps.

variable "extra_env" {
  description = "Additional plain environment variables injected into every Dagster component (webserver, daemon, code servers, run workers). Use for consumer-domain config like bucket names or secret IDs the app resolves itself."
  type        = map(string)
  default     = {}

  validation {
    condition     = length(setintersection(keys(var.extra_env), ["GCP_PROJECT_ID", "GCP_REGION", "DAGSTER_HOME", "DAGSTER_LOGS_BUCKET", "DAGSTER_STATE_BUCKET", "DAGSTER_STATE_PREFIX"])) == 0
    error_message = "extra_env must not override the module-managed env vars GCP_PROJECT_ID, GCP_REGION, DAGSTER_HOME, DAGSTER_LOGS_BUCKET, DAGSTER_STATE_BUCKET, or DAGSTER_STATE_PREFIX."
  }
}

variable "bucket_grants" {
  description = <<-EOT
    GCS bucket IAM grants for the Dagster service accounts. Map key is a stable
    label (it becomes part of the Terraform resource key — renaming it moves
    state). Per entry:
      - bucket:          bucket name to grant on
      - dagster_role:    role for the primary SA (webserver/daemon/code servers),
                         or null for no grant
      - run_worker_role: role for each per-code-location run-worker SA, or null
  EOT
  type = map(object({
    bucket          = string
    dagster_role    = optional(string)
    run_worker_role = optional(string)
  }))
  default = {}
}

variable "secret_grants" {
  description = <<-EOT
    Secret Manager accessor grants for the Dagster service accounts. Map key is a
    stable label (part of the Terraform resource key). Per entry:
      - secret_id:  Secret Manager secret ID
      - dagster:    grant to the primary SA (default false)
      - run_worker: grant to each run-worker SA (default true)
  EOT
  type = map(object({
    secret_id  = string
    dagster    = optional(bool, false)
    run_worker = optional(bool, true)
  }))
  default = {}
}

variable "run_worker_secret_env" {
  description = "Environment variables injected into run workers as Secret Manager references: env var name -> secret ID. The secret must also be granted via secret_grants (run_worker = true)."
  type        = map(string)
  default     = {}
}

variable "enable_dbt_hmac_keys" {
  description = "Issue a GCS HMAC key per run-worker SA and expose it to run workers via Secret Manager-backed env vars (see hmac.tf). For DuckDB/dbt-duckdb httpfs writes to gs:// via the S3-compatible API."
  type        = bool
  default     = false
}

variable "hmac_env_names" {
  description = "Env var names the run worker receives the HMAC credentials under (only used when enable_dbt_hmac_keys = true). Match what the consumer's profiles.yml/env_var() reads."
  type = object({
    key_id = optional(string, "DAGSTER_GCS_HMAC_KEY_ID")
    secret = optional(string, "DAGSTER_GCS_HMAC_SECRET")
  })
  default = {}
}

# Container images
variable "webserver_image" {
  description = "Container image URL for Dagster webserver. Required with images_from = \"inputs\" (the default). With images_from = \"live\", null (the default) reads the image the instance runs now; a value is used as given (to bootstrap, or to pin by hand)."
  type        = string
  default     = null
}

variable "daemon_image" {
  description = "Container image URL for Dagster daemon. Required with images_from = \"inputs\" (the default), except in on-demand with ondemand_daemon = \"none\". With images_from = \"live\", null (the default) reads the image the instance runs now; a value is used as given."
  type        = string
  default     = null
}

variable "images_from" {
  description = <<-EOT
    Where image inputs left null come from:
      - "inputs" (default): nowhere. Every image input must be given, and the
                  given images are what every resource runs (Terraform moves images).
      - "live":   read at plan time from what the instance runs now (the
                  webserver, daemon and each code server from their containers,
                  each Job from its own template), so a plan after a deploy
                  workflow rolled new images shows no image change. A given image
                  is still used as given. The plan fails when a null image has
                  nothing running to read it from (give the images once, to
                  bootstrap) and when resources that should run the same image
                  run different ones (a deploy stopped halfway).
    Never ignore_changes either way. See README, "Deploy on merge".
  EOT
  type        = string
  default     = "inputs"

  validation {
    condition     = contains(["inputs", "live"], var.images_from)
    error_message = "images_from must be \"inputs\" or \"live\"."
  }
}

# Code locations configuration
variable "code_locations" {
  description = "Map of code location configurations. image is required with images_from = \"inputs\" (the default); with images_from = \"live\" a null or omitted image reads the one the location runs now."
  type = map(object({
    image             = optional(string)
    module_name       = string
    port              = number
    run_worker_cpu    = string
    run_worker_memory = string
  }))
}

# Deployment topology
variable "deployment_mode" {
  description = <<-EOT
    Dagster topology:
      - "split"        (default): webserver, daemon, and code server each run as
                       their own Cloud Run resource. Webserver scales 0->N, daemon
                       is a single-instance Worker Pool, code server is isolated.
                       Use when you need horizontal UI scaling or multiple code
                       locations.
      - "consolidated": webserver (ingress) + daemon + code server run as three
                       containers in ONE always-on Cloud Run Service instance.
                       Lowest steady-state cost floor; single code location only.
                       Pinned to exactly 1 instance (daemon must be a singleton),
                       always-allocated CPU so the daemon isn't starved.
      - "on-demand":   identical single-instance topology to "consolidated" but
                       min=0, so it scales to zero when idle and cold-starts on the
                       next UI visit. Always-allocated CPU while up (including the
                       ~15 min idle window) keeps the daemon reliable during a
                       session. Best for demo / occasional-manual-run instances:
                       pay only while in use, $0 otherwise (Cloud SQL, if used,
                       is then the dominant remaining cost). Schedules/sensors
                       only fire while the instance is up — see wake_schedules
                       and ondemand_daemon.
  EOT
  type        = string
  default     = "split"

  validation {
    condition     = contains(["split", "consolidated", "on-demand"], var.deployment_mode)
    error_message = "deployment_mode must be one of \"split\", \"consolidated\", or \"on-demand\"."
  }
}

# Per-container resource limits for the consolidated/on-demand deployment.
# Two Cloud Run API rules bind here (learned at apply, not plan — see the
# apply-verification notes in plans/):
#   1. Always-allocated CPU (cpu_idle = false) requires the INSTANCE TOTAL
#      (sum across containers) to be >= 1 vCPU.
#   2. Per-container CPU<->memory coupling: 0.25 vCPU allows at most 512Mi;
#      1Gi memory needs >= 0.5 vCPU.
# Defaults (incl. the cloudsql-proxy sidecar, consolidated_proxy_resources) sum
# to 1.25 vCPU / 2.25Gi — non-integer totals >1 are accepted (probed) — and
# satisfy both rules: ~$65-70/mo always-allocated, still well under the ~$100/mo
# split idle floor.
#
# Cost break-even (us-central1, always-allocated, no CUD): a consolidated instance
# runs ~$65-70/mo at the 1.25 vCPU default (incl. proxy sidecar) but ~$105-110/mo
# at 2 vCPU / 2.5Gi — the
# latter is a wash against a loaded split deployment's idle floor (~$100/mo:
# always-on daemon + daemon-kept-warm code server). Consolidation only *saves*
# money at roughly <=1.5 vCPU total; above that it's a topology simplification,
# not a cost cut. Size up only if the UI or code server is actually starved.
# If Cloud Run rejects the fractional per-container split at apply time, fall
# back to whole-CPU containers (1000m each, 3 vCPU total).
variable "consolidated_resources" {
  description = "Per-container resource limits for deployment_mode = consolidated. Instance cost scales with the SUM across containers; see the break-even note above this variable."
  type = object({
    webserver   = object({ cpu = string, memory = string })
    daemon      = object({ cpu = string, memory = string })
    code_server = object({ cpu = string, memory = string })
  })
  default = {
    webserver   = { cpu = "250m", memory = "512Mi" } # startup boost covers UI load; size up if sluggish
    code_server = { cpu = "500m", memory = "1Gi" }   # heavy definition imports need the memory (1Gi requires >= 0.5 vCPU)
    daemon      = { cpu = "250m", memory = "512Mi" } # 0.25 vCPU caps memory at 512Mi; size up long-term for busy schedulers
  }
}

# Optional variables with defaults
variable "db_name" {
  description = "Database name for Dagster"
  type        = string
  default     = "dagster"
}

variable "db_user" {
  description = "Database user for Dagster"
  type        = string
  default     = "dagster"
}

variable "webserver_resources" {
  description = "Resource limits for webserver"
  type = object({
    cpu    = string
    memory = string
  })
  default = {
    cpu    = "1"
    memory = "2Gi"
  }
}

variable "daemon_resources" {
  description = "Resource limits for daemon"
  type = object({
    cpu    = string
    memory = string
  })
  default = {
    cpu    = "1"
    memory = "1Gi"
  }
}

variable "code_server_resources" {
  description = "Resource limits for code server"
  type = object({
    cpu    = string
    memory = string
  })
  default = {
    cpu    = "1"
    memory = "1Gi"
  }
}

variable "run_timeout_seconds" {
  description = "Timeout for run worker jobs in seconds"
  type        = number
  default     = 86400 # 24 hours
}

variable "logs_bucket_name" {
  description = "GCS bucket name for Dagster compute logs (creates one if not provided)"
  type        = string
  default     = null
}

variable "labels" {
  description = "Labels to apply to all resources"
  type        = map(string)
  default     = {}
}

# Web exposure mode
# Three patterns are supported:
# 1. Public + IAP    — set iap_allowed_domain (+ custom_domain); webserver gets a
#    public ingress with Google-managed IAP gating the @domain login.
# 2. Public          — iap_allowed_domain null, public_ingress true: an allUsers
#    invoker binding is created. Unauthenticated; opt-in only.
# 3. Private + proxy — iap_allowed_domain null, public_ingress false; no invoker
#    binding is created and callers invoke through Cloud Run IAM (e.g. another
#    Cloud Run service forwarding requests with an ID token). Pair with
#    path_prefix when the proxy mounts the UI under a subpath.
variable "iap_allowed_domain" {
  description = "Google Workspace domain for IAP access. Null disables IAP (see public_ingress for the non-IAP postures)."
  type        = string
  default     = null
}

variable "custom_domain" {
  description = "Custom domain for the webserver (requires DNS record). Creates a Cloud Run domain mapping whenever set, independent of IAP; pair with an ingress posture that makes the domain reachable."
  type        = string
  default     = null
}

variable "project_number" {
  description = "GCP project number. Used only for IAP (the IAP service agent's invoker binding and the IAP access grants); leave null without IAP. Reading it with a google_project data source needs the Cloud Resource Manager API (cloudresourcemanager.googleapis.com) enabled."
  type        = string
  default     = null
}

variable "public_ingress" {
  description = "If true and IAP is disabled, an allUsers run.invoker binding exposes the webserver publicly. If false, access happens via run.invoker IAM granted (outside the module) to a specific caller SA."
  type        = bool
  default     = true
}

variable "path_prefix" {
  description = "URL path prefix the webserver serves under (passed to dagster-webserver --path-prefix). Empty string means served at root. Set to e.g. \"/dagster\" when a reverse proxy forwards a subpath."
  type        = string
  default     = ""

  validation {
    # Interpolated into Cloud Run probe paths (must start with "/") and passed
    # to --path-prefix; a trailing slash would yield "//server_info".
    condition     = var.path_prefix == "" || (startswith(var.path_prefix, "/") && !endswith(var.path_prefix, "/"))
    error_message = "path_prefix must be empty, or start with \"/\" and not end with \"/\" (e.g. \"/dagster\")."
  }
}

variable "webserver_min_instances" {
  description = "Minimum webserver instances in split mode. 0 scales to zero (cold start on first UI hit); 1 keeps the UI warm for a small always-on memory cost."
  type        = number
  default     = 0
}

variable "code_server_min_instances" {
  description = "Minimum code-server instances in split mode. The always-on daemon keeps the code server warm in practice, so 0 is usually fine; 1 makes the warmth explicit and removes sensor-tick cold starts."
  type        = number
  default     = 0
}

# --- External database mode (shared-instance tenancy) ------------------------

variable "manage_database" {
  description = "Create the database + user in the target instance via the Admin API. Set false when the instance is externally provisioned (e.g. a multi-tenant shared instance whose root creates the isolated database + SQL-native user itself — API-created users would carry cloudsqlsuperuser and pierce tenant isolation). Null (default) means true when cloud_sql_connection_name is set and false when it is null; true without a connection name fails at plan time."
  type        = bool
  default     = null
}

variable "db_password" {
  description = "Externally-provisioned password for db_user (use with manage_database = false). When null, the module generates one and manages its own user."
  type        = string
  sensitive   = true
  default     = null
}

variable "cloud_sql_proxy_image" {
  description = "Cloud SQL Auth Proxy image for the consolidated/on-demand sidecar. Pin a specific version for reproducible deploys."
  type        = string
  default     = "gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.23.0"
}

variable "consolidated_proxy_resources" {
  description = "Resource limits for the Cloud SQL Auth Proxy sidecar in consolidated/on-demand mode. Counts toward the instance-total >= 1 vCPU rule."
  type = object({
    cpu    = optional(string, "250m")
    memory = optional(string, "256Mi")
  })
  default = {}
}

# --- On-demand mode extras ---------------------------------------------------

variable "ondemand_daemon" {
  description = <<-EOT
    How deployment_mode = "on-demand" runs the Dagster daemon:
      - "sidecar" (default): a daemon container in the instance, ticking while
                  the instance is up.
      - "none":   no daemon. Schedules, sensors, backfills, run monitoring and
                  the queued run coordinator do not work; the images'
                  dagster.yaml must use the default run coordinator so the
                  webserver launches runs directly. The Service switches to
                  request-based billing (no background work remains).
    Values other than "sidecar" fail at plan time outside on-demand mode.
  EOT
  type        = string
  default     = "sidecar"

  validation {
    condition     = contains(["sidecar", "none"], var.ondemand_daemon)
    error_message = "ondemand_daemon must be \"sidecar\" or \"none\"."
  }
}

variable "wake_schedules" {
  description = "On-demand mode only: cron strings (Cloud Scheduler syntax, in wake_time_zone) at which a Cloud Scheduler job wakes the instance with an authenticated GET of the webserver's /server_info, so the daemon sidecar is up to fire schedules. Offset each entry a few minutes before the Dagster schedule it serves (e.g. \"55 5 * * *\" for a 6:00 schedule). Creates a dedicated invoker service account when non-empty."
  type        = list(string)
  default     = []
}

variable "wake_time_zone" {
  description = "Time zone (tz database name) for wake_schedules."
  type        = string
  default     = "Etc/UTC"
}

# --- Bucket event sensors ----------------------------------------------------

variable "bucket_sensors" {
  description = <<-EOT
    Cloud Storage buckets that announce their changes to Dagster sensors. Do not
    write this by hand: the kit's export command (kit/bucket_sensor.py) generates
    it from the code location's definitions as bucket_sensors.auto.tfvars.json.
    Map key is the Dagster sensor's name (lowercase letters, digits and
    underscores, starting with a letter, at most 63 characters); it becomes part
    of the Pub/Sub resource names and of the env var
    DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<UPPERCASED_KEY>. Per entry:
      - bucket:             the bucket to watch (the module manages a
                            notification on it, never the bucket)
      - bucket_project:     the bucket's project, for the publisher grant to its
                            Cloud Storage service agent. Default project_id.
      - object_name_prefix: only objects whose names start with this
      - event_types:        default ["OBJECT_FINALIZE"]
      - code_location:      the code_locations key whose code server evaluates
                            the sensor. Optional when there is one location.
    Each entry creates a topic, the bucket notification, a pull subscription the
    sensor reads, and in on-demand mode with the daemon sidecar a push
    subscription that wakes the instance. Fails at plan time with
    ondemand_daemon = "none".
  EOT
  type = map(object({
    bucket             = string
    bucket_project     = optional(string)
    object_name_prefix = optional(string)
    event_types        = optional(list(string), ["OBJECT_FINALIZE"])
    code_location      = optional(string)
  }))
  default = {}

  validation {
    condition     = alltrue([for k in keys(var.bucket_sensors) : can(regex("^[a-z][a-z0-9_]{0,62}$", k))])
    error_message = "bucket_sensors keys must be Dagster sensor names of 1-63 characters: a lowercase letter, then lowercase letters, digits or underscores."
  }

  validation {
    condition = alltrue(flatten([
      for s in values(var.bucket_sensors) : concat([length(s.event_types) > 0], [
        for t in s.event_types : contains(["OBJECT_FINALIZE", "OBJECT_METADATA_UPDATE", "OBJECT_DELETE", "OBJECT_ARCHIVE"], t)
      ])
    ]))
    error_message = "bucket_sensors event_types must be a non-empty list of OBJECT_FINALIZE, OBJECT_METADATA_UPDATE, OBJECT_DELETE or OBJECT_ARCHIVE."
  }
}

# --- Schedules fired by Cloud Scheduler ----------------------------------------

variable "schedules" {
  description = <<-EOT
    Dagster schedules fired by Cloud Scheduler, with no daemon. Do not write
    this by hand: the kit's export (python -m cloud_scheduler export, in
    kit/cloud_scheduler.py) generates it from the code location's definitions
    as schedules.auto.tfvars.json. Map key is the Dagster schedule's name
    (letters, digits and underscores). Per entry:
      - crons:         one or more five-field cron strings (Cloud Scheduler
                       syntax); each becomes one Cloud Scheduler job named
                       <name_prefix>-schedule-<name>-<8 hex of sha1(cron)>
      - time_zone:     tz database name, default "Etc/UTC"
      - code_location: the code_locations key the schedule lives in. Optional
                       when there is one location.
    Every job starts enabled; the first tick of a schedule that is off pauses
    its jobs, and the UI toggle pauses and resumes them afterwards. An older
    generated file's "paused" attribute is ignored.
    Each code location with schedules gets one tick Cloud Run Job (the kit's
    tick, on the code-server image, as the run worker's service account). The
    images' dagster.yaml must name the kit's CloudSchedulerScheduler, or the
    tick refuses to run. With ondemand_daemon = "none" the dagster.yaml must
    also use the default (non-queued) run coordinator: nothing would start a
    queued run, and the module cannot read dagster.yaml to check.
  EOT
  type = map(object({
    crons         = list(string)
    time_zone     = optional(string, "Etc/UTC")
    code_location = optional(string)
  }))
  default = {}

  validation {
    condition     = alltrue([for k in keys(var.schedules) : can(regex("^[A-Za-z0-9_]{1,400}$", k))])
    error_message = "schedules keys must be Dagster schedule names: 1-400 letters, digits or underscores."
  }

  validation {
    condition = alltrue([
      for s in values(var.schedules) : length(s.crons) > 0 && length(distinct(s.crons)) == length(s.crons) && alltrue([
        for c in s.crons : can(regex("^[^ ]+( [^ ]+){4}$", c))
      ])
    ])
    error_message = "Each schedules entry needs a non-empty list of distinct five-field cron strings separated by single spaces (e.g. \"0 6 * * *\"); macros such as @daily and a seconds field are not accepted. Re-run the kit's export, which writes them out."
  }
}

variable "schedule_tick_resources" {
  description = "CPU and memory of each schedule tick Cloud Run Job. The tick loads the code location's definitions in-process, so give it what the code server needs to import them."
  type = object({
    cpu    = optional(string, "1")
    memory = optional(string, "1Gi")
  })
  default = {}
}

variable "schedule_pause_role" {
  description = "With schedules, create a custom project role holding only cloudscheduler.jobs.get, list, pause and enable (resume), and grant it to the primary service account and to each code location's run-worker account (the tick's), so the UI's schedule toggle pauses and resumes the schedule's Cloud Scheduler jobs, and a tick that finds its schedule off pauses them. Set false where the deployer cannot create custom roles (iam.roles.create): the toggle then still works through the tick's own check, and a stopped schedule's jobs keep starting a tick that does nothing."
  type        = bool
  default     = true
}

variable "deploy_identity" {
  description = <<-EOT
    Off by default (null). Set, it creates what a GitHub Actions workflow needs to
    build and roll this instance's images with no key (README, "Deploy on merge"):
    a Workload Identity Federation pool and provider admitting only tokens from
    `repository` ("owner/name"), on `branches` (branch names), from the calling
    workflow file `workflow` (path in that repository, e.g.
    ".github/workflows/deploy.yml"), on a push or a manual dispatch; and a deploy
    service account those tokens may act as, with write on the Artifact Registry
    repository `image_repository` (its id in project_id and region, or its full
    name "projects/<p>/locations/<l>/repositories/<id>"), update on this
    instance's services, worker pool and Jobs, act-as on the accounts they run as,
    and one custom project role holding only run.jobs.list. `verify = true` with
    IAP on also gives it IAP access to the webserver, so the workflow can ask
    Dagster a read-only GraphQL question after a roll. It cannot apply Terraform,
    read or change a secret, change any setting but the images, or touch another
    instance. Almost always set with images_from = "live".
  EOT
  type = object({
    repository       = string
    branches         = list(string)
    workflow         = string
    image_repository = string
    verify           = optional(bool, false)
  })
  default = null

  validation {
    condition     = var.deploy_identity == null || can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", var.deploy_identity.repository))
    error_message = "deploy_identity.repository must be \"owner/name\"."
  }

  validation {
    condition = var.deploy_identity == null || (
      length(try(var.deploy_identity.branches, [])) > 0 &&
      alltrue([for b in try(var.deploy_identity.branches, []) : can(regex("^[A-Za-z0-9._/-]+$", b)) && !startswith(b, "refs/")])
    )
    error_message = "deploy_identity.branches must be a non-empty list of plain branch names (\"main\", not \"refs/heads/main\")."
  }

  validation {
    condition     = var.deploy_identity == null || can(regex("^\\.github/workflows/[A-Za-z0-9._-]+\\.ya?ml$", var.deploy_identity.workflow))
    error_message = "deploy_identity.workflow must be the calling workflow's path in its repository, e.g. \".github/workflows/deploy.yml\"."
  }

  validation {
    condition     = var.deploy_identity == null || can(regex("^([a-z][a-z0-9-]*|projects/[^/]+/locations/[^/]+/repositories/[a-z][a-z0-9-]*)$", var.deploy_identity.image_repository))
    error_message = "deploy_identity.image_repository must be an Artifact Registry repository id (in project_id and region) or its full name \"projects/<project>/locations/<location>/repositories/<id>\"."
  }
}
