---
status: planned
depends: [optional-cloud-sql]
specs:
  - specs/module-interface.md
  - specs/deployment-kit.md
awaits:
  - "Maintainer names the sandbox or origin on-demand deployment for the real apply"
issues: []
---

# Plan: Bucket event sensors (`bucket_sensors`)

## Scope

A Cloud Storage bucket wakes an `on-demand` instance and feeds a normal Dagster
sensor, so a file landing starts a run with nobody opening the UI and no timer.
The first of a possible family of declared, Google-native event sources; the
others (BigQuery through Eventarc, a generic topic) are out of scope here.

In scope:

- The kit's `bucket_sensor` decorator: the one place a sensor is declared.
- The kit's export command, which turns the definitions into a generated
  `bucket_sensors.auto.tfvars.json`. No hand-written map (maintainer decision,
  2026-12-11).
- The `bucket_sensors` variable that file fills, and its resources: topic, bucket
  notification, pull subscription, grants, code-server environment, and the push
  wake in `on-demand`.
- The `ondemand-no-sql` example gains one bucket sensor end to end, with the
  export step in its deploy walk-through.
- README: the feature, its trade-offs and its cost.

Out of scope:

- Other declared event sources (BigQuery through Eventarc, a generic topic).
- Schedules mirrored to Cloud Scheduler from definitions. The export is built so
  the same command can later emit `wake_schedules` too.
- A reconciler that creates cloud resources outside Terraform.
- Any change to Dagster's daemon.

## Implements

- [specs/module-interface.md](../specs/module-interface.md): "Bucket event sensors
  (`bucket_sensors`)".
- [specs/deployment-kit.md](../specs/deployment-kit.md): "Bucket sensor helper".

## Approach

1. **Prove the wake request first.** Pub/Sub push delivers a `POST`. Find a
   webserver route that answers a `POST` with a 2xx under every ingress posture and
   `path_prefix`, against a running webserver. If none does, a push that is never
   acknowledged is retried until the message expires, which keeps the instance up.
   Fallbacks, in order: shortest message retention with a dead-letter topic on the
   wake subscription only; then a different wake carrier. Record what was measured
   in Notes. Nothing else is built until this is settled.
2. `bucket_sensors.tf`: resources keyed by the map key, so adding or removing one
   entry leaves the others. Names from `name_prefix` and the key. The wake reuses
   the invoker service account from `wake.tf`, which is then created when either
   feature is on. No existing resource address changes.
3. Preconditions beside the existing ones: fail with `ondemand_daemon = "none"`;
   validate key shape (it becomes part of resource names and an env var name).
4. Inject `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<KEY>` into the code server in all
   three topologies, and grant the code location's service account subscriber on
   its subscriptions. In `split` with several code locations the entry names its
   `code_location`; in single-instance modes it defaults to the only one.
5. `kit/bucket_sensor.py`: the decorator, the export command and `kit/tests/`
   (pytest, Pub/Sub client faked). The export is tested for a stable, sorted file,
   for failing on definitions that do not load, and for duplicate names.
6. Example, offline `tofu test` cases (on-demand creates the wake, consolidated
   does not, daemon `none` fails, two entries are independent), README with the
   cost of Pub/Sub at this volume and of each wake in instance time.
7. Real apply against the deployment the maintainer names: drop a file, confirm a
   cold instance wakes, the sensor tick shows in the UI, one run launches, the
   instance returns to zero, and a redelivered event launches nothing.

## Validation

- [ ] The wake request is acknowledged (2xx) by a real webserver, or the chosen fallback is measured and recorded
- [ ] `tofu fmt -check -recursive`, `tofu validate` at root and in all examples, and `tofu test` pass
- [ ] Offline plan: `on-demand` with one entry adds topic, notification, two subscriptions and grants; `consolidated` adds the same without the push subscription
- [ ] Existing examples plan with no resource address changed
- [ ] `kit` unit tests pass without Google credentials
- [ ] Export from the example's definitions writes the map the example plans with; a second run writes an identical file
- [ ] Adding a second sensor in Python and re-running export then plan adds only that sensor's resources; removing it plans only their destruction
- [ ] Real apply: file lands, cold instance wakes, one run launches, instance scales back to zero
- [ ] Real apply: the same event delivered twice launches one run
- [ ] README states the feature's cost and its trade-offs

## Risks / unknowns

- **The wake `POST`** (step 1). The largest unknown and the reason it goes first.
- **Acknowledge before the run is submitted.** The helper acks after the sensor
  function returns, but the daemon submits the runs after that. If the instance
  dies in between, the events are gone and the tick is replayed without them.
  Measure it; if real, ack on the following tick from the cursor.
- **Cold start against Pub/Sub's push deadline.** A cold start can outlast the
  maximum push acknowledgement deadline; the retry then finds a warm instance.
  Confirm the retry does not double the wake cost.
- **Bucket in another project.** The notification needs rights on that bucket and
  the publisher grant goes to that project's Cloud Storage service agent.
- **Instance held awake by a busy bucket.** Every event resets the idle window.
  State the cost of a bucket that changes all day and recommend a prefix filter.
- **Loading definitions in the deploy pipeline.** The export imports the consumer's
  code. Definitions that need secrets or network at import time will fail there;
  document that the export runs from the built image with the same environment
  shape as the code server, and say what to stub.
- **A stale generated file.** Skipping the export applies the last file. That is
  the safe failure, but the README must say the file is generated and committed or
  cached by the pipeline, never edited.
