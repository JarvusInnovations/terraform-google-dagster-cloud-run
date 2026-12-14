# ondemand-no-sql

`on-demand` topology with **no SQL database**: webserver, daemon and a single
code server share one Cloud Run Service that scales to zero, and Dagster's run,
event-log and schedule storage is a backend that keeps its state in a GCS
bucket. With no Cloud SQL instance, the deployment costs nothing at rest
beyond the objects it stores. See the root README's
["Running without Cloud SQL"](../../README.md#running-without-cloud-sql).

**To deploy it, follow the root README's
[quick start](../../README.md#start-here-scale-to-zero-no-sql-database)**,
which is the walk-through for this directory from an empty project to a run
launched by a file landing in a bucket. This page explains what is in the
directory.

> **The bucket-state backend package is not published yet.** The storage
> backend this example needs is a separate Python package that is not public
> yet, so the example cannot yet be reproduced from this repository alone:
> the plan and apply succeed, but without the backend Dagster falls back to
> SQLite on each container's own disk and the schedule and sensor do not
> work. When the backend package is published, the kit will install it and
> ship a `dagster.yaml` template for it, and this page will name it.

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
backend:

1. Install the storage backend's Python package in the webserver, daemon and
   code-server images (the run worker uses the code-server image).
2. Replace the `storage:` block of [`kit/dagster.yaml.tmpl`](../../kit/dagster.yaml.tmpl)
   with the backend's configuration, reading the bucket and prefix from
   `DAGSTER_STATE_BUCKET` / `DAGSTER_STATE_PREFIX` through Dagster's `env:`
   indirection. Keep the `CloudRunRunLauncher` and `GCSComputeLogManager`
   blocks as they are.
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
`my-landing-bucket` (replace it with yours) starts one run of `ingest_file`.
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

The sensor's bucket (`my-landing-bucket` in the example's definitions) must
exist before `tofu apply`: the module creates its notification but never the
bucket. See the root README's
["Bucket sensors"](../../README.md#bucket-sensors) for creating it in this
root module.

Once applied, the UI is private; reach it with
`gcloud run services proxy <name_prefix> --region=<region>` (the service is
named after `name_prefix`, `dagster` by default), or see the quick start's
["Open the UI"](../../README.md#8-open-the-ui) for other ways. To try it, copy
a file to `gs://<your bucket>/incoming/` with the instance scaled to zero: it
wakes, the `landing_files` tick shows in the UI, and one run launches.
