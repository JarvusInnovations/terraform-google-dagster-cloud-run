# terraform-google-dagster-cloud-run

Deploy open-source [Dagster](https://dagster.io) on Google Cloud Run — fully
serverless, no GKE cluster, no VMs.

> **Status: pre-release.** Extracted from two production deployments; not yet
> published to the Terraform Registry. Interfaces may change until `v1.0.0`.

## What it deploys

| Component | Cloud Run shape |
| --- | --- |
| Dagster webserver (UI) | Service (IAP-gated, public, or private + proxy) |
| Dagster daemon | Worker Pool (singleton) |
| Code server(s) | Service per code location (internal gRPC, port 3030) |
| Run workers | Job per code location, launched per-run by [`dagster-contrib-gcp`](https://github.com/dagster-io/community-integrations/tree/main/libraries/dagster-contrib-gcp)'s `CloudRunRunLauncher` |
| Run/event storage | Either Cloud SQL Postgres or no SQL database at all (see [Running without Cloud SQL](#running-without-cloud-sql)). For Cloud SQL the *instance* is yours to provide (`cloud_sql_connection_name`); **by default the module provisions the database + user inside it**. Set `manage_database = false` + `db_password` when the database + user are provisioned externally too (e.g. a multi-tenant shared instance) |

The module also creates per-code-location service accounts with least-privilege
IAM, Secret Manager plumbing for the Postgres URL (with Cloud SQL), a
compute-logs bucket, and optionally a state bucket for object-storage run
storage, Cloud Scheduler wake-ups for `on-demand` mode, and per-run-worker GCS
HMAC keys for DuckDB/dbt-duckdb `gs://` writes.

## Usage

```hcl
module "dagster" {
  # Until the registry release, pin a git ref:
  # source = "github.com/JarvusInnovations/terraform-google-dagster-cloud-run?ref=<tag>"
  source = "JarvusInnovations/dagster-cloud-run/google"

  project_id                = var.project_id
  region                    = "us-central1"
  cloud_sql_connection_name = google_sql_database_instance.dagster.connection_name # or omit: see "Running without Cloud SQL"

  deployment_mode = "consolidated" # or "split"

  webserver_image = "…/dagster-webserver:1.2.3"
  daemon_image    = "…/dagster-daemon:1.2.3"

  code_locations = {
    pipeline = {
      image             = "…/dagster-code-server:1.2.3"
      module_name       = "my_pipeline.definitions"
      port              = 3030
      run_worker_cpu    = "1"
      run_worker_memory = "2Gi"
    }
  }

  iap_allowed_domain = "example.com" # or null — see "Ingress postures"
}
```

Start from [`examples/`](examples/): `consolidated-starter` (minimal, cheapest
with Cloud SQL), `ondemand-no-sql` (scale to zero, no SQL database: nothing
at rest), `split-production` (IAP, multi-location-ready), `private-proxy` (UI
behind your own reverse proxy).

## Deployment modes

One `deployment_mode` toggle moves a deployment between topologies; the
database, buckets, secrets, service accounts, and run workers are identical
across modes.

| Mode | Shape | Always-on floor* |
| --- | --- | --- |
| `split` (default) | Webserver Service (0→N) + daemon Worker Pool + code-server Service per location | ~$100/mo in practice: the always-on daemon (~$64) keeps the "scale-to-zero" code server permanently warm (~30s gRPC polls) |
| `consolidated` | Webserver + daemon + code server as three containers in **one** always-on Service; single code location only (enforced at plan time) | ~$65–70/mo at the default 1.25 vCPU / 2.25Gi sizing (incl. the Cloud SQL Auth Proxy sidecar) |
| `on-demand` | Same single-instance topology as `consolidated`, but `min = 0` — scales to zero when idle, cold-starts on the next UI visit; schedules/sensors only fire while awake (see [`wake_schedules`](#schedules-in-on-demand-mode)) | ~$0/mo Cloud Run at idle; Cloud SQL remains if used, otherwise only stored objects |

\* us-central1, instance-based billing, no committed-use discount. **Break-even:
consolidated only saves money at roughly ≤1.5 vCPU total.** Sized up to
2 vCPU / 2.5Gi it costs about the same as a loaded split deployment — at that
point it's a topology simplification, not a cost cut.

Consolidated-mode constraints (enforced/encoded by the module):
`max_instance_count = 1` (the daemon must be a singleton — note a revision
rollout can still briefly overlap old/new instances), instance-based billing on
every container (request-based billing starves the daemon sidecar between UI
requests), startup ordering via container dependencies + a gRPC startup probe,
and the code server reached over `localhost:3030`. Without Cloud SQL the
proxy sidecar is not created, so the default sizing totals 1 vCPU / 2Gi.

## Running without Cloud SQL

Leave `cloud_sql_connection_name` unset (it defaults to `null`) to run Dagster
on a storage backend that needs no SQL database, for example one that keeps
its run, event-log and schedule state in object storage. Paired with
`deployment_mode = "on-demand"`, the whole instance then costs nothing at rest
beyond the objects it stores. Start from
[`examples/ondemand-no-sql`](examples/ondemand-no-sql/).

Cloud SQL is wired when `cloud_sql_connection_name` is set. `count` and
`for_each` need that decision at plan time, so when the connection name comes
from an instance created (or replaced) in the same apply, and is therefore
unknown at plan, also set `use_cloud_sql = true`, as the examples do. Without
that, the plan fails with "Invalid count argument".

Without a connection name the module creates nothing Cloud SQL-related: no
database or user, no password, no `*-db-password` / `*-postgres-url` secrets
or their IAM, no `roles/cloudsql.client` grants, no socket volumes, no Auth
Proxy sidecar, and no `DAGSTER_POSTGRES_URL` in any container.
`manage_database = true` or a `db_password` without a connection name fails at
plan time.

### State bucket

`state_bucket` hands a GCS bucket to the storage backend:

```hcl
state_bucket = { create = true, prefix = "dagster" } # module-created, private
# or
state_bucket = { name = "my-existing-bucket" }       # yours
```

Either way the primary and every run-worker service account get
`roles/storage.objectUser` on it, and every container and the run-worker Job
receive `DAGSTER_STATE_BUCKET` (plus `DAGSTER_STATE_PREFIX` when `prefix` is
set). A created bucket is named `<name_prefix>-state-<project_id>` unless you
pass `name`, with uniform bucket-level access, public access prevention
enforced, `force_destroy = false` and **no lifecycle rule**: it holds run
history. Do not point the storage backend at the logs bucket, which deletes
objects after 30 days. `state_bucket` also works alongside Cloud SQL.

### What your images and `dagster.yaml` must provide

The module supplies infrastructure only; your images choose the storage:

- The storage backend's package installed in the webserver, daemon and
  code-server images (run workers use the code-server image).
- A `dagster.yaml` whose `storage:` block configures that backend, reading
  `DAGSTER_STATE_BUCKET` / `DAGSTER_STATE_PREFIX` with Dagster's `env:`
  indirection, in place of the `postgres:` block in
  [`kit/dagster.yaml.tmpl`](kit/dagster.yaml.tmpl). The run launcher and
  compute-log blocks stay as they are.
- With `ondemand_daemon = "none"` (below), the default run coordinator: drop
  the kit's `QueuedRunCoordinator` block.

### Schedules in on-demand mode

An `on-demand` instance runs its daemon sidecar only while it is up: during a
UI session and Cloud Run's idle window afterward (about 15 minutes, not
guaranteed). Schedules and sensors fire only then. To run a schedule
unattended, wake the instance a few minutes before its cron time:

```hcl
deployment_mode = "on-demand"
wake_schedules  = ["55 5 * * *", "55 17 * * *"] # for schedules at 6:00 and 18:00
wake_time_zone  = "America/New_York"
```

Each cron string becomes a Cloud Scheduler HTTP job that sends a `GET` to the
webserver's `/server_info` (under `path_prefix`) with an OIDC token for a
dedicated invoker service account (`wake_service_account_email` output). That
account holds only `roles/run.invoker` on the service, plus
`roles/iap.httpsResourceAccessor` when IAP is on, so waking works with every
ingress posture. Offsets are yours: the module does not read your Dagster
schedules. Enable `cloudscheduler.googleapis.com` first, and note that the
identity running `tofu apply` needs `iam.serviceAccounts.actAs` on the
invoker account. `wake_schedules` fails at plan time outside `on-demand` or
with the daemon off.

An idle daemon polls its storage continuously (the run queue, schedule and
sensor ticks). With request-priced storage such as object storage, an
instance that never scales to zero turns that polling into a steady bill, so
run object-storage instances `on-demand` and let them scale to zero between
wakes.

### Running without the daemon

`ondemand_daemon = "none"` (on-demand only; default `"sidecar"`) drops the
daemon container. Schedules, sensors, backfills, run monitoring and the queued
run coordinator then do not work at all, and your `dagster.yaml` must use the
default run coordinator so the webserver launches runs itself. With no
background work left, every container switches to request-based billing, so
the instance is billed only while it serves requests.

## Two instances in one project

`name_prefix` (default `"dagster"`) prefixes every project-unique name the
module creates: the Cloud Run services, Worker Pool and Jobs, service account
IDs, Secret Manager secret IDs and bucket names. The default reproduces the
names earlier releases created, so upgrading renames nothing. A second
instance sets, for example, `name_prefix = "dagster-demo"`. The prefix is also
the primary service account ID, so it must be 6–20 characters. Run-worker
Job names become `<name_prefix>-run-worker-<key>`; update the
`job_name_by_code_location` map in your `dagster.yaml` to match (see the
`run_worker_job_names` output).

## Ingress postures

1. **IAP** — set `iap_allowed_domain` and `project_number` (+ optional
   `custom_domain`): public ingress gated by Google-managed IAP.
   `project_number` is used only for IAP; leave it null otherwise. If you read
   it with a `google_project` data source (as `examples/split-production`
   does), enable the Cloud Resource Manager API
   (`cloudresourcemanager.googleapis.com`) first, or the read fails.
2. **Public** — `iap_allowed_domain = null`, `public_ingress = true`: an
   `allUsers` invoker binding. Unauthenticated; never make this the default
   posture for anything real.
3. **Private + proxy** — `iap_allowed_domain = null`, `public_ingress = false`:
   no invoker binding is created; grant `roles/run.invoker` to your proxying
   service's SA and set `path_prefix` (e.g. `"/dagster"`) so UI-generated URLs
   match the forwarded subpath.

## Consumer wiring (no forks)

The module has no project-specific variables. Express your pipeline's needs
through generic maps:

- `extra_env` — plain env vars injected into every component.
- `bucket_grants` — per-bucket IAM roles for the primary SA and/or run-worker SAs.
- `secret_grants` — Secret Manager accessor grants.
- `run_worker_secret_env` — env vars injected into run workers as secret
  references (kept off code servers deliberately: they introspect the asset
  graph and shouldn't hold materialization credentials).
- `enable_dbt_hmac_keys` + `hmac_env_names` — per-run-worker GCS HMAC keys for
  dbt-duckdb httpfs `gs://` writes.

## Workspace coupling rule

The module addresses each code server through an env var named
`CODE_SERVER_HOST_<UPPERCASED_LOCATION_KEY>`, and the gRPC port is fixed at
3030. The `workspace.yaml` baked into your images must use the same key
(`host: ${CODE_SERVER_HOST_<KEY>}`, `port: 3030`) — templates land in `kit/`.

## Images move with your deploys — don't apply with stale pins

Image variables are ordinary managed inputs: the proven pattern is a release CI
job that runs `tofu apply` with image values derived from the release tag. The
module deliberately has **no** `lifecycle ignore_changes` on images (it would
silently break Terraform-mediated deploys). The corollary: an apply with stale
image variables **rolls your deployment back** — always pass current image
versions, or keep tfvars pins in sync with your latest release.

## Upgrading: moved resources

Making Cloud SQL optional put `count` on seven Cloud SQL singletons (the
generated password, both secrets and their versions, the primary SA's secret
access, and its `cloudsql.client` grant). With `cloud_sql_connection_name`
set they are the same objects at index `[0]`, and [`moved.tf`](moved.tf)
records each move, so an upgrade plans as moves only, with no destroy or
create. If your configuration creates the Cloud SQL instance itself, add
`use_cloud_sql = true` so the plan never depends on its connection name
being known (see [Running without Cloud SQL](#running-without-cloud-sql)).

One change does show in an upgrade plan: the module-created logs bucket
(when `logs_bucket_name` is unset) now sets `public_access_prevention =
"enforced"`. Unless that was already enforced on the bucket or through an
organization policy, the plan shows an **in-place update** of
`google_storage_bucket.logs[0]`, not a replacement; objects are untouched.

## Cross-project shared instances

With `manage_database = false` against an instance in another project, grant
`roles/cloudsql.client` **on the instance's project** to the primary Dagster SA
*and every per-location run-worker SA* (see `run_worker_service_account_emails`
output). The module can only grant within its own project. A missing run-worker
grant surfaces as runs stuck in STARTING with "socket: No such file or directory"
in the worker logs — the 403 appears only in the job's Cloud SQL proxy logs.

## Provider requirements

`google` and `google-beta` ≥ 7.0 (several resources — IAP, Worker Pools, the
consolidated multi-container Service — use `google-beta`), OpenTofu/Terraform
≥ 1.6.

## Support scope

The [`examples/`](examples/) are the contract: configurations materially
matching an example are supported; bespoke topologies are yours to operate.
Issues and PRs welcome.

## Origin

Extracted from the Dagster deployments behind
[gtfs-realtime-archiver](https://github.com/JarvusInnovations/gtfs-realtime-archiver)
(gtfsrt.io) and a second production data platform, where this module runs in
production. Built and maintained by [Jarvus Innovations](https://jarv.us).

## License

[Apache-2.0](LICENSE)
