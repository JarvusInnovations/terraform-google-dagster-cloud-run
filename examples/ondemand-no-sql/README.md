# ondemand-no-sql

`on-demand` topology with **no SQL database**: webserver, daemon and a single
code server share one Cloud Run Service that scales to zero, and Dagster's run,
event-log and schedule storage is
[`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/), an
experimental backend on PyPI that keeps its state in a GCS bucket. With no Cloud SQL instance, the deployment costs nothing at rest
beyond the objects it stores. See the root README's
["Running without Cloud SQL"](../../README.md#running-without-cloud-sql).

**To deploy it, follow the root README's
[quick start](../../README.md#quick-start-scale-to-zero-no-sql-database)**,
which is the walk-through for this directory from an empty project to a run
launched by a file landing in a bucket. This page explains what is in the
directory.

Everything it needs is public: this repository, PyPI and the container
images the kit's Containerfile builds on. It is tested with
`dagster-gcs-storage` 0.1.0 and Dagster 1.13.31 to 1.13.33; see the root
README's ["Running without Cloud SQL"](../../README.md#running-without-cloud-sql)
for what that backend does not support (its
[status and limits](https://github.com/JarvusInnovations/dagster-gcs-storage#status-and-limits))
and the bucket permissions it needs, which are what the module grants.

## How this differs from consolidated-starter

- **No `cloud_sql_connection_name`**: the module creates no database, user,
  password, Postgres secrets, `cloudsql.client` grants, socket volumes or
  proxy sidecar, and sets no `DAGSTER_POSTGRES_URL`.
- **`state_bucket = { create = true, prefix = "dagster" }`**: the module
  creates a private bucket (`dagster-state-<project>` by default) and grants
  the Dagster and run-worker service accounts `roles/storage.objectUser` on
  it. Every container and the run-worker Job receive `DAGSTER_STATE_BUCKET`
  and `DAGSTER_STATE_PREFIX`.
- **`deployment_mode = "on-demand"`**: scales to zero when idle. Leave it
  that way: an idle daemon polls its storage continuously, and with
  request-priced object storage an always-on instance turns that polling into
  a steady bill.

## What your images must provide

The module only supplies infrastructure; the images carry the storage
backend (the quick start's steps 3 and 4 do both):

1. Depend on the backend in your project, so `uv.lock` pins it and the kit's
   Containerfile installs it in the webserver, daemon and code-server images
   (the run worker uses the code-server image):
   `uv add "dagster-gcs-storage==0.1.0" dagster dagster-webserver dagster-gcp dagster-contrib-gcp google-cloud-pubsub google-cloud-scheduler`.
2. Use [`kit/dagster-bucket-state.yaml.tmpl`](../../kit/dagster-bucket-state.yaml.tmpl)
   as your `dagster.yaml`. Its `storage:` block reads the bucket and prefix
   from `DAGSTER_STATE_BUCKET` / `DAGSTER_STATE_PREFIX`, which `main.tf`'s
   `state_bucket` (with `prefix = "dagster"`) makes the module set. Turn on
   its `scheduler:` switch; keep the `CloudRunRunLauncher` and
   `GCSComputeLogManager` blocks as they are.
3. With `ondemand_daemon = "none"`, also remove the `run_coordinator:` block
   (or set Dagster's default run coordinator) so the webserver launches runs
   directly; the queued coordinator needs the daemon.

## Schedules

[`my_pipeline/definitions.py`](my_pipeline/definitions.py) declares one
ordinary Dagster schedule, `nightly_report`, at 6:00 New York time and on by
default. [`schedules.auto.tfvars.json`](schedules.auto.tfvars.json) is what the
kit's export writes from it, and `main.tf` passes it to the module as
`schedules`. Never edit that file; re-run the export.

From it the module creates a tick Job (`dagster-tick-pipeline`) and one Cloud
Scheduler job that runs it at the cron time, so the schedule fires with the
instance at zero and nobody opening the UI. Because this example keeps the
queued run coordinator and the daemon sidecar, the tick ends by waking the
instance so the daemon starts the run. The UI toggle switches the schedule off
at once and pauses its Cloud Scheduler job. See the root README's
["Schedules on Cloud Scheduler"](../../README.md#schedules-on-cloud-scheduler)
for the rights it grants and the cost. Enable
`cloudscheduler.googleapis.com` first.

`wake_schedules` is still there for wakes that serve no Dagster schedule:

```hcl
wake_schedules = ["55 5 * * *"]
wake_time_zone = "America/New_York"
```

## Bucket sensor

[`my_pipeline/definitions.py`](my_pipeline/definitions.py) declares one
bucket sensor, `landing_files`: an object landing under `incoming/` in
`my-landing-bucket` (replace it with yours; `main.tf` creates it) starts one
run of `ingest_file`.
That decorator is the only place the sensor is declared.
[`bucket_sensors.auto.tfvars.json`](bucket_sensors.auto.tfvars.json) is what
the kit's export writes from it, and `main.tf` passes it to the module as
`bucket_sensors`. Never edit that file; re-run the export.

From it the module creates a topic, the bucket's notification, a pull
subscription the sensor reads, and, because this is `on-demand` with the
daemon sidecar, a push subscription that wakes the instance when a file
lands. See the root README's
["Bucket sensors"](../../README.md#bucket-sensors) for the trade-offs and
cost. Enable `pubsub.googleapis.com` first.

## Inputs

Copy [`terraform.tfvars.example`](terraform.tfvars.example) to
`terraform.tfvars` (git-ignored) and set every value. The project, region,
images and `code_locations` have no default, so a missing one fails the plan
instead of deploying a placeholder. If you set `name_prefix` to anything but
`dagster`, change two lines of your `dagster.yaml` before you build: the run
launcher's `pipeline: <name_prefix>-run-worker-pipeline` and the scheduler's
`name_prefix: <name_prefix>`. The schedules and bucket sensors come from the
generated `*.auto.tfvars.json` files, which `tofu` loads on its own.

The sensor's bucket must exist before `tofu apply` (the module creates its
notification but never the bucket), so `main.tf` creates it: one
`google_storage_bucket.sensor` per bucket named in
`bucket_sensors.auto.tfvars.json`, private and in `region`, whose name it
passes on to the module through a `locals` map so the notification waits for
the bucket. The name is typed once, as `LANDING_BUCKET` in
`my_pipeline/definitions.py`; the plan fails while it is still the
placeholder `my-landing-bucket`. Only the apply needs the bucket; the plan
reads nothing from it. For a bucket that already exists, set
`create_sensor_buckets = false`. `labels` labels it and everything the module
creates that takes labels. See the root README's
["Bucket sensors"](../../README.md#bucket-sensors).

Once applied, the UI is private; reach it with
`gcloud run services proxy <name_prefix> --region=<region>` (the service is
named after `name_prefix`, `dagster` by default), or see the quick start's
["Open the UI"](../../README.md#8-open-the-ui) for other ways. To try it, copy
a file to `gs://<your bucket>/incoming/` with the instance scaled to zero: it
wakes, the `landing_files` tick shows in the UI, and one run launches.
