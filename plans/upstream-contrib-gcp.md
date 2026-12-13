---
status: planned
depends: [bucket-sensors, cloud-scheduler-schedules]
specs:
  - specs/deployment-kit.md
awaits:
  - "Maintainer previews each compare link and pull request body before it is opened on dagster-io/community-integrations (opening approved 2026-12-13, a change from the 2026-07-07 decision of docs only)"
issues: []
---

# Plan: Scheduler and bucket sensor into `dagster-contrib-gcp` (cross-repo)

## Scope

`kit/cloud_scheduler.py` (the `CloudSchedulerScheduler` class and its tick) and
`kit/bucket_sensor.py` (the `bucket_sensor` decorator) are useful on any Dagster
deployment on Google Cloud, with or without this module, and today adopters copy
them by hand. Offer both to `dagster-contrib-gcp`, the library that already
holds the Cloud Run run launcher, as two separate subpackages in two pull
requests, the sensor first. The two share no code.

**Cross-repo**, human-attended. The export commands, which write the maps this
module's variables expect, stay here.

Until a pull request is merged and released upstream, the copies in `kit/` stay
the supported path. No interim package of our own.

## Implements

After upstream releases: "Bucket sensors" and "Schedules on Cloud Scheduler" in
[specs/deployment-kit.md](../specs/deployment-kit.md) change from files to copy
to a dependency to install; the spec change rides the pull request that removes
the copies.

## Approach

1. Sensor pull request: the decorator, its tests, docs. Small and with no
   Dagster internals.
2. Scheduler pull request: the class, the tick command, tests, and a plain
   statement of which Dagster internals it uses and the upgrade rule.
3. After each release: the kit installs it, the copy is deleted, the export
   command imports from the library.

## Validation

- [ ] Sensor pull request opened, with tests passing in their CI
- [ ] Scheduler pull request opened, with tests passing in their CI
- [ ] After release: the kit installs the library and `kit/` holds no copy; the examples still plan and the kit tests pass

## Risks / unknowns

- **Review latency and release cadence** upstream. The copies in `kit/` mean
  nothing here waits on it.
- **The scheduler uses Dagster internals** with no stability promise. Upstream
  may decline it, or accept it and expect us to keep it working. Say so in the
  pull request.

## Notes

(Populated during the work.)

## Follow-ups

(Populated at closeout.)
