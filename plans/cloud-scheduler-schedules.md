---
status: in-progress
depends: [optional-cloud-sql]
specs:
  - specs/module-interface.md
  - specs/deployment-kit.md
awaits: []
issues: []
---

# Plan: Schedules fired by Cloud Scheduler (`schedules`)

## Scope

A Dagster schedule written in Python fires on time with no daemon and no instance
running, and still looks and behaves like a Dagster schedule: Cloud Scheduler is
the clock, a short tick process fires each tick through Dagster's own scheduler
function, and a `Scheduler` class in the kit keeps the UI toggle and daemon health
honest. One design, built whole (maintainer decision, 2026-12-12: no halfway
stage that only wakes the instance).

In scope:

- `kit/cloud_scheduler.py`: the `CloudSchedulerScheduler` class, the tick command
  and the export, with tests against a real local Dagster instance.
- The `schedules` variable the export fills, the tick Job per code location, the
  Cloud Scheduler jobs, the invoker, and the webserver's pause and resume right.
- The kit's `dagster.yaml` template gains the scheduler switch.
- The IAP fix for Cloud Scheduler wakes (`wake_schedules`, and the tick's wake
  for a queued coordinator): an access token in place of the OIDC token.
- The `ondemand-no-sql` example gains one schedule end to end, with the export
  step in its deploy walk-through.
- README: the feature, its cost, and the Dagster-upgrade rule.

Out of scope:

- Sensors. They have no plug point in Dagster; bucket sensors are
  [bucket-sensors](bucket-sensors.md).
- Removing `wake_schedules`.
- Starting queued runs without a daemon.

Stacked on [bucket-sensors](bucket-sensors.md) only because both edit the same
spec sections; neither needs the other to work.

## Implements

- [specs/module-interface.md](../specs/module-interface.md): "Schedules fired by
  Cloud Scheduler (`schedules`)" and "Wakes behind IAP".
- [specs/deployment-kit.md](../specs/deployment-kit.md): "Schedules on Cloud
  Scheduler".

## Approach

1. **Prove the tick locally, before anything else.** Against a real Dagster
   instance in a temporary directory, on the kit's pinned Dagster version, with a
   small definitions module holding two schedules:
   - the tick process loads the code location in-process and fires one named
     schedule through Dagster's own per-schedule launch function;
   - it writes a tick the instance returns as schedule tick history, and a run
     with the usual schedule tags and the cron time as its scheduled time;
   - a second tick for the same cron time launches nothing;
   - a schedule switched off launches nothing, and switching it on through the
     instance (the call the UI makes) makes the next tick fire;
   - with the scheduler class configured, Dagster's required daemons no longer
     include the scheduler daemon, and the toggle calls reach the class.
   Record in Notes which Dagster functions were used and what had to be worked
   around. If the tick cannot be made to write native ticks, stop and report: the
   design does not hold.
2. Finish `kit/cloud_scheduler.py` from the proof: the class with pause and
   resume (Cloud Scheduler client faked in tests, failure never fails the
   toggle), the tick's refusals and the queued-coordinator wake, the export.
3. `schedules.tf`: the tick Job per code location in every topology; Cloud
   Scheduler jobs keyed by schedule name and cron, `paused` ignored after
   creation; the invoker and its right to run the tick Job with an argument; the
   webserver's pause and resume right, as narrow as IAM allows. No existing
   resource address changes.
4. The IAP token switch in `wake.tf`, and correct the comment there that says the
   OIDC token works with every ingress posture.
5. Preconditions: unknown `code_location`; key and cron shape; queued coordinator
   with `ondemand_daemon = "none"`.
6. Example, offline `tofu test` cases, README.
7. Real apply against the deployment the maintainer names: a schedule declared
   only in Python fires on time with the instance at zero; the UI toggle stops
   and restarts it and pauses the Cloud Scheduler job; removing the schedule
   destroys its job.

## Validation

- [x] Step 1's proof passes as tests in `kit/tests/` and is recorded in Notes
- [x] `kit` unit tests pass without Google credentials
- [ ] `tofu fmt -check -recursive`, `tofu validate` at root and in all examples, and `tofu test` pass
- [ ] Existing examples plan with no resource address changed; a deployment using `wake_schedules` without IAP plans no change
- [ ] Export from the example's definitions writes the map the example plans with; a second run writes an identical file
- [ ] Changing a schedule's cron in Python and re-running export then plan replaces only that schedule's job
- [ ] Real apply: a schedule fires on time from zero, with a native tick and run in the UI
- [ ] Real apply: the UI toggle stops the schedule at once and pauses its job; switching it back resumes both
- [ ] Real apply behind IAP: a `wake_schedules` job gets a 200 with the access token
- [ ] README states the cost per tick and the Dagster-upgrade rule

## Risks / unknowns

- **Private Dagster APIs.** The whole of step 1. Dagster's docstring also says the
  toggle methods should not be overridden. The class calls the base method first
  and only adds a side effect, and the tests pin the behaviour per Dagster
  version.
- **Two writers.** A tick process and a daemon (still there for sensors) writing
  to the same storage, object storage in particular. The class is what keeps the
  daemon off schedules; prove it in step 1 and again in the real apply.
- **A tick that fails.** No later daemon pass recovers it. Cloud Scheduler's
  retries are the whole recovery, and Dagster launches only the latest missed
  tick, so a tick missed past the next cron time is gone. State it.
- **Cron dialects.** Dagster's cron parser and Cloud Scheduler's disagree at the
  edges (day-of-month combined with day-of-week, daylight-saving transitions).
  The tick asks Dagster which cron times are due, so a job that fires at a time
  Dagster does not recognise launches nothing, and a time Cloud Scheduler skips
  fires late at the next job. Test the combined-day case; document the rest.
- **Running a Job with an argument.** Cloud Scheduler must pass the schedule name
  as an override, which needs a wider permission than plain run. If that is too
  wide, use one environment-configured Job per schedule instead.
- **Pause rights.** Cloud Scheduler has no per-job IAM. The narrowest grant may be
  a custom role at project level; if a deployment cannot have that, the class
  skips the pause and the tick's own check still honours the toggle.
- **Cloud Scheduler's access token through IAP** is documented but unmeasured for
  a target that is not a Google API. If refused, wakes behind IAP use the relay
  bucket sensors end up with.
- **Loading definitions in the deploy pipeline.** Same risk as the bucket sensor
  export, same answer.

## Notes

Source reading behind this design (Dagster 1.13.31, not yet measured): `scheduler:`
in `dagster.yaml` accepts any `Scheduler` subclass; the base class provides the
start, stop and reset methods the UI toggle calls; the scheduler daemon is required
only when the configured class is the default one; tick history and the next-tick
display come from schedule storage and the cron string, not from the daemon;
`launch_scheduled_runs_for_schedule` is the per-schedule function the daemon
itself calls, and after a gap it launches only the latest missed tick with its
original scheduled time.

### Step 1: the tick (measured 2026-12-12)

Dagster 1.13.33 (what `kit/uv.lock` resolves), sqlite storage in a temporary
`DAGSTER_HOME`, `kit/tests/test_cloud_scheduler.py` against
`kit/tests/schedule_defs.py`. The test run launcher is Dagster's
`MockedRunLauncher` (records, executes nothing); the Cloud Scheduler client and
the wake's HTTP and token calls are faked. All five proofs pass:

1. **In-process load, one named schedule.** The tick builds an
   `InProcessCodeLocationOrigin` (module, `location_name` = the
   `code_locations` key) inside a `WorkspaceProcessContext` with
   `InProcessWorkspaceLoadTarget`: no code server, no gRPC subprocess. It finds
   the `RemoteSchedule` by name and calls
   `dagster._scheduler.scheduler.launch_scheduled_runs_for_schedule_iterator`
   (the daemon's own per-schedule function; the non-iterator wrapper hides
   errors). Only that schedule gets a tick.
2. **Native tick and run.** One `SUCCESS` tick at the cron timestamp, returned by
   `instance.get_ticks`; its `selector_id` equals
   `InstigatorSelector(location, "__repository__", name)`, so a webserver that
   loads the same location over gRPC reads it (tick storage keys on the
   selector, not on the origin type). The run carries `dagster/schedule_name`,
   `dagster/tick` and the scheduled time, and `remote_job_origin.location_name`
   is the location key. In this version the scheduled-time tag is the hidden
   `.dagster/scheduled_execution_time`, not `dagster/...`.
3. **Once per cron time.** A second call in the same minute writes no tick and
   launches nothing; a call hours late launches only the latest missed time.
4. **Toggle.** A schedule off launches nothing (exit 0, no tick).
   `instance.start_schedule` / `stop_schedule` / `reset_schedule`, the calls
   dagster-graphql's toggle mutations make (dagster-graphql is not in the kit's
   environment, so that link is from upstream source, not measured here), turn it
   on and off for the next tick. A `default_status=RUNNING` schedule with no
   stored state fires.
5. **Daemon and class.** With `scheduler:` set to `CloudSchedulerScheduler`,
   `instance.get_required_daemon_types()` and
   `dagster._daemon.controller.create_daemons_from_instance` drop `SCHEDULER`
   (`SENSOR` stays); with no `scheduler:` key it is there. The toggle calls reach
   the class, which pauses or resumes only the jobs whose id is
   `<name_prefix>-schedule-<schedule>-<8 hex>`, and a Cloud Scheduler error is
   logged while the toggle still succeeds.

Worked around:

- **First tick of a never-toggled default-running schedule.** The daemon
  records such a schedule as started at its first pass and fires from the next
  cron time. Cloud Scheduler calls at the cron time itself, so the tick creates
  the `DECLARED_IN_CODE` state with its start at the latest cron time at or
  before now; otherwise the first tick after every deploy would be lost.
- **Retries.** With Dagster's default `max_tick_retries = 0`, a failed tick is
  never evaluated again, so a Cloud Scheduler retry would do nothing. The class
  defaults `max_tick_retries` to 5 (config), and a test shows a failed tick
  re-evaluated to success by the next call.
- **`python -m cloud_scheduler`** runs the file as `__main__`, a second copy of
  the class; `__main__` hands over to the imported module so the tick's
  `isinstance` check sees the class the instance loaded.
- `dagster._scheduler.scheduler` is imported inside the tick: importing it at
  module top, before `dagster._daemon`, is a circular import in this version.

Spec gaps found: the tick needs `--code-location` (the workspace's
`location_name`) as well as `--module`, because tick history and state are keyed
by location name, and an in-process location is otherwise named
`<<in_process>>`. Dagster's default run coordinator in 1.13 is the queued one,
so a `dagster.yaml` that names no `run_coordinator` gets the wake behaviour too.

Still doubtful (for the real apply): a run created by the tick records an
in-process code location origin rather than the gRPC one; the run launcher reads
only the location name from it, and the run worker uses the job's Python origin
(module and working directory of the tick Job, the same image), but the UI's
handling of such a run is unmeasured. A Cloud Scheduler call that lands before
the cron time (clock skew) fires nothing for that time.

