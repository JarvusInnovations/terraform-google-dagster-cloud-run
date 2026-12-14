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
- The build context root is `/opt/dagster` in the image and is on every process's
  import path (`PYTHONPATH`), not only the working directory. The kit's
  `cloud_scheduler.py` and `bucket_sensor.py` sit there beside the consumer's
  package, and `dagster.yaml` names a class in one of them, so the console scripts
  (`dagster-webserver`, `dagster-daemon`, the run worker's `dagster api
  execute_run`), which do not add the working directory to the path, must import
  them too. CI builds the three targets with the scheduler switch on and loads the
  Dagster instance in each.
- `workspace.yaml` is in the working directory (`/opt/dagster`) as well as in
  `DAGSTER_HOME`: `dagster-webserver` and `dagster-daemon run` read it from the
  working directory, and the module starts them with no `-w`. CI starts each
  target with the module's container command and waits until it serves.
- The same image set works in every deployment mode — mode is a Terraform concern,
  never baked into the image.
- Image tagging/pushing is the consumer's CI's job. Deploys flow through
  `tofu apply` with release-derived image variables
  ([Terraform is the image mover](principles.md#terraform-is-the-image-mover--never-ignore-image-changes)),
  or through the repo's deploy workflow with `images_from = "live"`
  (`module-interface.md`, "Images a deploy workflow moves"), where a merge
  rolls the images and `tofu apply` is kept for everything else.

## `dagster.yaml` templates

Two instance config templates, identical but for the `storage:` block, with
env-placeholder wiring for:

- Storage: in `dagster.yaml.tmpl`, Postgres via the Cloud SQL Unix socket; in
  `dagster-bucket-state.yaml.tmpl`, bucket state through
  [`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/)'s
  `GCSDagsterStorage`, reading the bucket from `DAGSTER_STATE_BUCKET` and the
  key prefix from `DAGSTER_STATE_PREFIX` (so it needs `state_bucket.prefix`
  set, which the module turns into that variable; the template says so and
  says what to delete without one), and leaving every other backend setting
  at the package's default
- `dagster_contrib_gcp.cloud_run.run_launcher.CloudRunRunLauncher` with
  `job_name_by_code_location` populated from the module's run-worker Job name
  outputs
- GCS compute-log manager
- the commented `scheduler:` switch for
  [schedules on Cloud Scheduler](#schedules-on-cloud-scheduler)

The bucket-state template is the no-SQL setup's
([module-interface.md](module-interface.md#no-sql-database-cloud_sql_connection_name--null-the-default)).
The consumer installs the package from PyPI in their own project (`uv add`),
so their `uv.lock` pins its version and the Containerfile needs nothing
extra. The kit is tested with `dagster-gcs-storage` 0.1.0 on the Dagster range
that package admits (1.13.31 to 1.13.33). The kit's own `pyproject.toml` must
not ask for a Dagster newer than the bottom of that range, and the kit's tests
run in CI on the lock's Dagster and on the bottom of the range.

CI builds the three targets with the bucket-state template and the package
from PyPI (the scheduler switch on), starts each target as the module does
against a storage emulator ([fake-gcs-server](https://github.com/fsouza/fake-gcs-server),
the one the package's own CI uses), runs the tick once, and checks that the
instance's state landed in the emulated bucket under the prefix and that the
webserver reads it back.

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

## Schedules on Cloud Scheduler

One importable Python file, `kit/cloud_scheduler.py`, that the consumer copies
into (or vendors beside) their code location, with three parts. The consumer's
schedules stay plain Dagster schedules
([`schedules`](module-interface.md#schedules-fired-by-cloud-scheduler-schedules)).

**The scheduler class.** `CloudSchedulerScheduler`, named under `scheduler:` in
`dagster.yaml` (the kit's template does so behind one switch). Because it is not
Dagster's default class, Dagster expects no scheduler daemon. Its start, stop and
reset record state through the base class, unchanged, and then pause or resume
the schedule's Cloud Scheduler jobs, found by the name the module gives them. A
failure to reach Cloud Scheduler is logged and never fails the toggle: the stored
state is the truth and the tick process obeys it.

**The tick.** `python -m cloud_scheduler tick --module <definitions module>
--code-location <key> --schedule <name>` is what the tick Job runs. The code
location key is required because Dagster files tick history and schedule state
under the location's name, so the tick must use the name the webserver uses. It loads the instance and, from its
own image, the code location; refuses to run when the instance's scheduler is not
`CloudSchedulerScheduler`; when the schedule is off fires nothing, pauses the
schedule's Cloud Scheduler jobs through the class (the module creates every job
enabled; a failure to reach Cloud Scheduler is logged and never fails the tick),
and exits zero; and otherwise calls Dagster's own per-schedule launch function, which writes
the tick and submits the run. It exits non-zero when the evaluation fails, and
the tick Job's own task retries are the recovery (Cloud Scheduler only starts
the Job and never sees how the tick ended); the class sets Dagster's tick retry
count above its default of zero (5 unless configured), since with zero a retry
would not evaluate the failed tick again. A schedule that is on by default and
has never been toggled has no stored state yet; the tick creates that state
starting at the latest cron time, so the first tick after a deploy fires. When the instance's run coordinator is
the queued one (Dagster's default when `dagster.yaml` names none) and a wake URL is set in its environment, it ends by requesting
that URL so a daemon comes up to start the run, but only when a run is waiting
for one: a run this tick just submitted, or a run of this schedule (Dagster's
own `dagster/schedule_name` tag, in this code location) still `QUEUED`. The
second case is a retry whose first attempt queued the run and then failed at
the wake: the retry is deduplicated and submits nothing, yet the run still
needs a daemon. A tick that evaluated to a skip, or found its cron time already
fired with nothing left in the queue, wakes nothing. A failed wake request
fails the tick, so the tick Job's retry tries the wake again. The tick logs
at INFO, except the `alembic` logger, which it sets to WARNING: Dagster's
storage imports alembic, whose plugin setup otherwise prints several INFO
lines on every tick.

**The export.** `python -m cloud_scheduler export --module <definitions module>
--code-location <key> --out schedules.auto.tfvars.json` loads the definitions and
writes the module's `schedules` map as JSON, one entry per schedule, sorted, so an
unchanged set of schedules writes an identical file. For each schedule it writes:

- `crons`: the schedule's cron string, or each of them when it has several. A
  standard five-field expression passes through unchanged. The macros Dagster accepts
  (`@hourly`, `@daily`, `@midnight`, `@weekly`, `@monthly`, `@yearly`,
  `@annually`) are written out as five fields.
  Anything Cloud Scheduler cannot run as written (a seconds field, `L` or `#`,
  a schedule whose times come from a function rather than a cron string) fails the export,
  naming the schedule; nothing is silently skipped.
- `time_zone`: the schedule's `execution_timezone`, or `Etc/UTC` when unset.

It writes no starting state: every job starts enabled, and the tick pauses the
jobs of a schedule that is off.

Like the bucket sensor export it exits non-zero, leaving any previous file
untouched, when the definitions fail to import or load, and it runs in the deploy
pipeline from the code-server image just built, before `tofu apply`.

The class and the tick use Dagster APIs that carry no stability promise. The kit's
tests therefore run them against a real local Dagster instance, not a fake, on the
Dagster version the kit's lock file pins, and the README says an upgrade of Dagster
means running those tests first. They need no Google credentials or network; the
Cloud Scheduler client is faked.

## Validation posture

Kit templates are exercised by the examples: each example's README walks from
`docker build` through `tofu apply` to a loaded Dagster UI. A kit change that breaks
that walk-through is a bug even if the module still validates.
