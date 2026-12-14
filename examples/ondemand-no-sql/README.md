# ondemand-no-sql

`on-demand` topology with **no SQL database**: webserver, daemon and a single
code server share one Cloud Run Service that scales to zero, and Dagster's run,
event-log and schedule storage is a backend that keeps its state in a GCS
bucket. With no Cloud SQL instance, the deployment costs nothing at rest
beyond the objects it stores. See the root README's
["Running without Cloud SQL"](../../README.md#running-without-cloud-sql).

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

The module only supplies infrastructure; the storage backend is yours:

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

## Walk-through

Image build and `tofu apply` follow
[`consolidated-starter`](../consolidated-starter/README.md); skip its Cloud
SQL steps and the `sqladmin.googleapis.com` API. Three additions:

1. Copy [`kit/bucket_sensor.py`](../../kit/bucket_sensor.py) and
   [`kit/cloud_scheduler.py`](../../kit/cloud_scheduler.py) to your build
   context root, beside `my_pipeline/`, and add their dependencies
   (`uv add google-cloud-pubsub google-cloud-scheduler`).
2. In your `deploy/dagster.yaml`, uncomment the `scheduler:` block of
   [`kit/dagster.yaml.tmpl`](../../kit/dagster.yaml.tmpl) (the switch), so the
   tick Job fires schedules and Dagster expects no scheduler daemon.
3. After building the code-server image and before `tofu apply`, export the
   bucket sensors and the schedules from that image into this directory:

   ```sh
   docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster "$CODE_SERVER_IMAGE" \
     python -m bucket_sensor export --module my_pipeline.definitions \
     --code-location pipeline --out /out/bucket_sensors.auto.tfvars.json
   docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster "$CODE_SERVER_IMAGE" \
     python -m cloud_scheduler export --module my_pipeline.definitions \
     --code-location pipeline --out /out/schedules.auto.tfvars.json
   tofu apply -var project_id=... -var webserver_image=... -var daemon_image=...
   ```

   `--code-location` is the `code_locations` key (`pipeline` here). Each
   export exits non-zero, leaving the previous file in place, when the
   definitions do not import, two sensors or schedules share a name, or a
   schedule's cron cannot run on Cloud Scheduler.

Reach the UI the same way (`gcloud run services proxy dagster
--region=<region>`). To try it, copy a file to
`gs://my-landing-bucket/incoming/` with the instance scaled to zero: it wakes,
the `landing_files` tick shows in the UI, and one run launches.
