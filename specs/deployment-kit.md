# Deployment Kit

The non-Terraform half of a working deployment: container image build and Dagster
instance/workspace configuration. Lives in `kit/` and is referenced by the examples.
The Terraform module is consumable without the kit, but the kit is what prevents
adopters from stalling between "infrastructure exists" and "Dagster runs".

## Container image

A multi-target `Containerfile` template producing, from one build context:

- `webserver` — runs `dagster-webserver`
- `daemon` — runs `dagster-daemon run`
- `code-server` — runs `dagster api grpc` on port 3030
- run-worker execution uses the code-server target (the run launcher overrides the
  command)

Requirements:

- Dependencies installed with `uv` from the consumer's `pyproject.toml`/`uv.lock`.
- The same image set works in every deployment mode — mode is a Terraform concern,
  never baked into the image.
- Image tagging/pushing is the consumer's CI's job; deploys flow through
  `tofu apply` with release-derived image variables
  ([Terraform is the image mover](principles.md#terraform-is-the-image-mover--never-ignore-image-changes)).

## `dagster.yaml` template

Instance config template with env-placeholder wiring for:

- Postgres storage via the Cloud SQL Unix socket
- `dagster_contrib_gcp.cloud_run.run_launcher.CloudRunRunLauncher` with
  `job_name_by_code_location` populated from the module's run-worker Job name
  outputs
- GCS compute-log manager

## `workspace.yaml` template

One gRPC entry per code location, generated from the same location keys the module
uses: host `${CODE_SERVER_HOST_<UPPERCASED_KEY>}`, port 3030. This is the consumer
side of the [workspace coupling rule](module-interface.md#workspace-coupling-rule) —
the kit and the module derive from one key so they cannot drift apart silently.

## Bucket sensors

One importable Python file, `kit/bucket_sensor.py`, that the consumer copies into
(or vendors beside) their code location, with two parts.

**The decorator.** `bucket_sensor(bucket=..., prefix=None, event_types=None,
bucket_project=None, job=...)` builds a normal Dagster sensor and records its
bucket, prefix, event types and (when the bucket is in another project) bucket
project on the definition as metadata. This is the only place a bucket sensor is
declared ([`bucket_sensors`](module-interface.md#bucket-event-sensors-bucket_sensors)).
It rejects at definition time a sensor name the module would reject (1–63
characters: a lowercase letter, then lowercase letters, digits or underscores)
and unknown event types. The sensor's default status is `RUNNING`, so deploying
it is enough to turn it on; the consumer may pass another. At evaluation it:

- reads the subscription path from
  `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<UPPERCASED_SENSOR_NAME>` and fails loudly,
  naming the variable, when it is unset. With the variable
  `DAGSTER_BUCKET_SENSOR_POLL=1` set instead (local development, no Pub/Sub) it
  lists the bucket under the prefix and keeps a cursor of the newest update time
  seen; polling only sees new and rewritten objects, never deletions;
- pulls a bounded batch, calls the decorated function once per object event with
  the bucket, object name, generation and event type, and passes through the run
  requests it yields, filling `run_key` from object name and generation when the
  function leaves it unset;
- acknowledges only after the function has handled the whole batch without error;
  on error it hands the batch back at once (ack deadline 0) and fails the tick.
  Messages that are not object events, or of a type the sensor does not handle,
  are acknowledged and dropped. Events other than `OBJECT_FINALIZE` add their
  type to the default `run_key`, so a deletion does not collide with the
  creation of the same generation.

**The export.** `python -m bucket_sensor export --module <definitions module>
--code-location <key> --out bucket_sensors.auto.tfvars.json` loads the definitions,
collects every bucket sensor (recognised by its metadata, so the file may be
copied under any module path), and writes the module's `bucket_sensors` map as
JSON, sorted and with unset fields omitted, so an unchanged set of sensors writes
an identical file. The definitions module must hold exactly one module-level
`Definitions` object. It exits non-zero, leaving any previous file untouched,
when the definitions fail to import or load or two sensors share a name. It runs in the
deploy pipeline from the code-server image just built, before `tofu apply`; the
kit README and each example's deploy walk-through show the two commands together.

Both depend on `dagster` and `google-cloud-pubsub` only (`google-cloud-storage` for
the polling fallback), and are covered by unit tests (`kit/tests/`, run with
`uv run pytest` from `kit/`) that fake both clients and run without Google
credentials or network.

## Schedule wakes

One importable Python file, `kit/schedule_wakes.py`, holding only an export. There
is no decorator: the consumer's schedules are plain Dagster schedules
([`schedule_wakes`](module-interface.md#schedule-wakes-from-the-definitions-schedule_wakes)).

`python -m schedule_wakes export --module <definitions module> --out
schedule_wakes.auto.tfvars.json` loads the definitions and writes the module's
`schedule_wakes` map as JSON, one entry per schedule, sorted, so an unchanged set
of schedules writes an identical file. For each schedule it writes:

- `crons`: the schedule's cron string, or each of them when it has several. A
  standard five-field expression passes through unchanged. The macros `@hourly`,
  `@daily`, `@weekly`, `@monthly` and `@yearly` are written out as five fields.
  Anything Cloud Scheduler cannot run as written (a seconds field, a schedule
  whose times come from a function rather than a cron string) fails the export,
  naming the schedule; nothing is silently skipped.
- `time_zone`: the schedule's `execution_timezone`, or `Etc/UTC` when unset.

It prints a warning for each schedule that fires more often than every 15
minutes, since such a schedule keeps an `on-demand` instance up all day. Like the
bucket sensor export it exits non-zero, leaving any previous file untouched, when
the definitions fail to import or load, and it runs in the deploy pipeline from
the code-server image just built, before `tofu apply`.

It depends on `dagster` only and is covered by unit tests in `kit/tests/` that run
without Google credentials or network.

## Validation posture

Kit templates are exercised by the examples: each example's README walks from
`docker build` through `tofu apply` to a loaded Dagster UI. A kit change that breaks
that walk-through is a bug even if the module still validates.
