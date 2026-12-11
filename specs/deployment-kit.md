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
job=...)` builds a normal Dagster sensor and records its bucket, prefix and event
types on the definition as metadata. This is the only place a bucket sensor is
declared ([`bucket_sensors`](module-interface.md#bucket-event-sensors-bucket_sensors)).
At evaluation it:

- reads the subscription path from
  `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<UPPERCASED_SENSOR_NAME>` and fails loudly,
  naming the variable, when it is unset. With the variable
  `DAGSTER_BUCKET_SENSOR_POLL=1` set instead (local development, no Pub/Sub) it
  lists the bucket and keeps a cursor;
- pulls a bounded batch, calls the decorated function once per object event with
  the bucket, object name, generation and event type, and passes through the run
  requests it yields, filling `run_key` from object name and generation when the
  function leaves it unset;
- acknowledges only after the function has handled the whole batch without error.

**The export.** `python -m bucket_sensor export --module <definitions module>
--code-location <key> --out bucket_sensors.auto.tfvars.json` loads the definitions,
collects every bucket sensor, and writes the module's `bucket_sensors` map as JSON,
sorted so an unchanged set of sensors writes an identical file. It exits non-zero
when the definitions fail to load or two sensors share a name. It runs in the
deploy pipeline from the code-server image just built, before `tofu apply`; the
kit README and each example's deploy walk-through show the two commands together.

Both depend on `dagster` and `google-cloud-pubsub` only (`google-cloud-storage` for
the polling fallback), and are covered by unit tests that run without Google
credentials.

## Validation posture

Kit templates are exercised by the examples: each example's README walks from
`docker build` through `tofu apply` to a loaded Dagster UI. A kit change that breaks
that walk-through is a bug even if the module still validates.
