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
- [x] `tofu fmt -check -recursive`, `tofu validate` at root and in all examples, and `tofu test` pass
- [x] Existing examples plan with no resource address changed; a deployment using `wake_schedules` without IAP plans no change
- [x] Export from the example's definitions writes the map the example plans with; a second run writes an identical file
- [x] Changing a schedule's cron in Python and re-running export then plan replaces only that schedule's job
- [x] Real apply: a schedule fires on time from zero, with a native tick and run in the UI
- [x] Real apply: the UI toggle stops the schedule at once and pauses its job; switching it back resumes both
- [x] Real apply behind IAP: a `wake_schedules` job gets a 200 with the access token
- [x] README states the cost per tick and the Dagster-upgrade rule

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

### Steps 3 to 6: module, IAP switch, preconditions, example (2026-12-12)

Built offline; nothing applied. `schedules.tf` follows `bucket_sensors.tf`.

Decisions:

- **Definitions module.** The tick takes `--module` from the existing
  `code_locations[*].module_name` (what the code server already runs); no new
  field. The tick Job's command is `python -m cloud_scheduler tick --module
  <module_name>`; Cloud Scheduler adds `--code-location <key> --schedule <name>`
  as container argument overrides, so the code location and schedule both
  travel as arguments, as the spec says.
- **Overrides are workable**, so one Job per location, not per schedule. Cloud
  Scheduler `POST`s `run.googleapis.com/v2/.../jobs/<tick>:run` with an OAuth
  token (`cloud-platform`) as a new `<name_prefix>-sched` account holding
  `roles/run.jobsExecutorWithOverrides` (run.jobs.run, run.jobs.runWithOverrides,
  run.executions.cancel) on the tick Job only. `roles/run.invoker` lacks
  runWithOverrides; Google's "Execute jobs" page still says `run.developer`,
  the IAM roles reference lists the narrower role.
- **Retries.** The Admin API acknowledges once the execution exists, so Cloud
  Scheduler's retry cannot see a failed tick. The tick Job's `max_retries = 3`
  is the recovery (the kit's `max_tick_retries` 5 covers it); Cloud Scheduler
  keeps `retry_count = 3` for starting the execution. This differs from the
  spec's "Cloud Scheduler's retry is the recovery".
- **Run launch with the default coordinator.** The tick runs as the run worker,
  which held no Cloud Run rights; with the default run coordinator
  `CloudRunRunLauncher` runs the run-worker Job with overrides from the tick.
  Each run-worker account with schedules gets `roles/run.jobsExecutorWithOverrides`
  on its own run-worker Job. Not in the spec.
- **Pause right.** Custom role `<name_prefix>_schedule_toggle` (jobs get, list,
  pause, resume) for the primary account, project-wide since Cloud Scheduler
  has no per-job IAM; `schedule_pause_role = false` turns it off.
- **Tick wake.** On-demand with the sidecar only: `DAGSTER_SCHEDULE_TICK_WAKE_URL`
  = webserver URI + `path_prefix` + `/server_info`, `_AUTH` = `access_token`
  behind IAP else `id_token`; the run-worker account gets `run.invoker` on the
  service and IAP access when IAP is on. The tick requests it only when a run
  waits for a daemon (see below).
- **`ondemand_daemon = "none"` with a queued coordinator** cannot fail the plan:
  the module cannot read `dagster.yaml`, and a variable restating it would be a
  second declaration that can disagree. Instead the module sets
  `DAGSTER_SCHEDULE_TICK_NO_DAEMON=1` on the tick Job and the tick refuses (fires
  nothing, exits non-zero) on the queued coordinator; documented in the
  variable and README. This differs from the spec's plan-time failure.
- **Preconditions/validations.** Keys `^[A-Za-z0-9_]{1,400}$` (Dagster names;
  Cloud Scheduler ids allow 500); crons non-empty, distinct, five
  single-space-separated fields; unknown or missing `code_location` fails on
  `google_service_account.dagster`.
- **Wake IAP switch.** `wake.tf` uses dynamic `oidc_token`/`oauth_token`
  blocks; without IAP the block is the same as before.

Verified: `tofu fmt -check -recursive`; `tofu validate` at root and in all four
examples; `tofu test` 49 passed at root (15 new in `tests/schedules.tftest.hcl`),
2 in the example; `uv run pytest` in `kit/` 77 passed. Offline plans (fake
token, `-concise`) of consolidated-starter (consolidated and on-demand),
ondemand-no-sql with `wake_schedules` and no bucket sensors, and private-proxy
compared before and after as JSON: identical resource sets and values before
the example gained a schedule; after it, only the eight new schedule resources
are added. split-production and the IAP case of ondemand-no-sql do not plan
offline (they read the project / need `project_number`), before or after.

A kit test clock bug from step 2 was fixed: the toggle-failure test stored the
start with the real clock, so it failed after 11:00 UTC on the day it was
written.

Doubts only a real apply can settle:

- Whether `roles/run.jobsExecutorWithOverrides` can be granted on a single Job
  (the roles page does not list its lowest grantable resource).
- Whether `CloudRunRunLauncher` needs more than run-with-overrides on the
  run-worker Job (execution reads, `actAs` on its own account) when the tick
  launches directly.
- Whether Cloud Scheduler's `oauth_token.scope` accepts two space-separated
  scopes, and whether IAP accepts that token (the open IAP doubt above).
- The Cloud Scheduler service agent minting tokens for the new invoker account.
- Whether the custom role's four permissions suffice for the class's list call.
- The ~60 s per tick behind the README's cost figures.
- Changing a cron and re-planning against real state (the validation box left
  open): offline tests only show the job key and name derive from the cron.

### Wake only when a run is waiting (2026-12-12)

Wiring an adopting deployment showed the tick woke the instance on every call
where the schedule was on, including ticks that evaluated to a skip and
retries of a cron time that had already fired. The tick now wakes only when it
submitted a run, or when a run of this schedule is still `QUEUED`, found with
`RunsFilter(statuses=[QUEUED], tags={dagster/schedule_name, dagster/code_location})`
and `limit=1` (the tick writes both tags on every run it submits). The second
case covers a retry after a failed wake: the retry submits nothing but must
still bring a daemon up. Tests: a skipping schedule does not wake, a firing one
wakes once, a deduplicated retry with the run still queued wakes, and one whose
run the daemon already started does not, nor does another schedule's queued
run count. `uv run pytest` in `kit/`: 81 passed.

### Checks against a consumer's deployment behind IAP (measured 2026-12-13)

An `on-demand` deployment with direct IAP on the service, pinned to aac6e3b,
running an hourly test schedule switched on and one monthly schedule switched
off. Nothing applied; plans are read-only against the real state.

- **Cron change, plan only.** Changed the test schedule's cron in Python,
  re-ran the export from the deployed code-server image (the edited file
  mounted over the image's copy), planned with `-concise`. Against the
  baseline plan (changes unrelated to this feature) the only difference was
  that schedule's job: destroy `schedule["<name>-<sha1 of old cron>"]`, create
  `schedule["<name>-<sha1 of new cron>"]`. No other schedule, tick Job,
  invoker or grant changed. Edit and generated file reverted.
- **Defect found by that plan, fixed 2026-12-13.** The replacement job was
  created with `paused = true`, because `paused` came from the definition's
  `default_status` (this schedule ships off) and not from the stored toggle,
  and `ignore_changes = [paused]` only protects the old job. A schedule
  switched on in the UI whose cron changed got a paused job and stopped firing,
  silently, until toggled off and on; the reverse case (default on, switched
  off) got an enabled job that ticked and fired nothing. Fix (maintainer
  decision): every job the module creates starts enabled (`paused = false`;
  `ignore_changes` stays), and `paused` is gone from the `schedules` map and the
  export (an older generated file's attribute is discarded). A tick that finds
  its schedule off fires nothing and calls the class's
  `sync_jobs(name, running=False)`, which pauses that schedule's enabled jobs
  and logs, never raises, when Cloud Scheduler cannot be reached. So the stored
  toggle is the truth again after at most one empty tick, in both directions,
  and a schedule that ships off pauses its own job on its first tick. Each
  run-worker account with schedules (the tick's identity) gets the existing
  `<name_prefix>_schedule_toggle` custom role, under `schedule_pause_role`.
  Tests: kit `uv run pytest` 85 passed (four new: off tick pauses only this
  schedule's enabled jobs and is idempotent, cron change while on keeps firing,
  cron change while off pauses the new job, a pause failure is logged and the
  tick still succeeds; the CLI off path logs `could not pause` without
  credentials and exits 0); `tofu test` 49 passed at root (the consolidated case
  passes an old `paused = true` and gets an enabled job; the tick's grant is
  asserted in on-demand and split and absent with the role off), 2 in the
  example; `tofu fmt -check -recursive` and `tofu validate` at root and in all
  four examples pass.
- **Fires on time from zero.** Read from Dagster's own storage (the GraphQL
  endpoint was not reachable from the checking machine, below): 35 schedule
  ticks, all `SUCCESS`, one per hour, each with one run id; the last three runs
  `SUCCESS`, tagged with the schedule name and the cron time as scheduled time.
  For the 15:00 UTC tick Cloud Run reported no instance in the 30 minutes before;
  the tick Job logged `Completed scheduled launch of run ...` at +39 s and
  `woke .../server_info: HTTP 200` at +78 s, the run started at +103 s and
  succeeded at +110 s. The UI showing these is from the earlier observation,
  not re-checked.
- **Toggle through GraphQL: not done.** A user's own credentials do not pass
  this IAP: a user OAuth access token (with `openid` and `email` scopes) got
  401 "Error code 900", a user ID token got 401 "Invalid JWT audience" (its
  audience is the gcloud client, not an IAP client). Only service-account
  access tokens pass. The box stays open; doing it needs the UI, or a
  service-account token with IAP access.
- **`wake_schedules` behind IAP: not done.** The deployment's existing wake job
  predates 3502178: it still sends an OIDC token, and its last attempt (a forced
  run on 2026-12-09) got 401 `UNAUTHENTICATED` from IAP (Cloud Scheduler shows
  status code 2). With the consumer passing `wake_schedules` to the module
  again, a plan changes only that job in place, `oidc_token` removed and
  `oauth_token` (scopes `openid` and `userinfo.email`) added, plus nothing else
  from this feature: one apply and one forced run would settle the box. Closest
  evidence so far: the tick's own wake, the same token form minted by the run
  identity, gets HTTP 200 through this IAP every hour.

### Live checks after the fix (measured 2026-12-13)

The same consumer deployment behind IAP, now on 3d90553 (the tick Job on the
image carrying the fixed kit). GraphQL through IAP as a dedicated, keyless
checks service account impersonated by the operator (a person's own token is
refused); times UTC.

- **Toggle through GraphQL** (`stopRunningSchedule` / `startSchedule`, the
  mutations the UI calls, Dagster 1.13.31). At 16:47:14 the schedule was
  RUNNING and its job ENABLED; after the stop (16:47:22) STOPPED and PAUSED;
  after the start (16:47:32) RUNNING and ENABLED. Each change was there on the
  read straight after the mutation: the class pauses or resumes in the same
  request.
- **The fix, live.** Stopped the schedule (job PAUSED), resumed its Cloud
  Scheduler job by hand through the Cloud Scheduler API (ENABLED with the
  schedule off: the state a replacement job is now created in), and forced
  one run of that job at 16:47:54. The tick logged `schedule ... is off;
  firing nothing and pausing its jobs` and `jobs paused: [<the job>]`, exited
  0, and wrote no tick or run; the job read PAUSED at 16:48:34. Starting the
  schedule again: RUNNING and ENABLED.
- **On the new tick image** the 17:00 cron time fired: one SUCCESS tick, one
  run, which succeeded (17:01:13 to 17:01:20); the tick logged the launch and
  `woke .../server_info: HTTP 200`.
- **`wake_schedules` behind IAP: the 3502178 design cannot work.** Applying it
  to that deployment's existing wake job failed: Cloud Scheduler answered
  `400 Invalid url for HttpRequest.oauth_token. The hostname in the url must
  end with ".googleapis.com"`. Cloud Scheduler attaches an access token only to
  a Google API host, so it can never send one to a `run.app` URL. The rest of
  that apply succeeded; the wake job kept its OIDC token (and IAP's 401).
  Fix (maintainer decision, ee3ef30 and 66ccd3b): behind IAP the job runs a
  small wake Cloud Run Job, `<name_prefix>-wake`, through the Cloud Run Admin
  API with an access token (as the tick Jobs are run). That Job runs the
  webserver image with an inline, standard-library-only `python3` command:
  access token from the metadata server with the `openid` and
  `userinfo.email` scopes (what the tick's wake gets through google-auth, and
  which IAP admits), `GET /server_info`, exit non-zero on a non-2xx, three
  task retries. It runs as the existing wake account; the only new grant is
  `roles/run.invoker` on that one Job for the same account. The scheduler job
  keeps its address and name. Without IAP nothing changes: offline plans of
  `ondemand-no-sql` with `wake_schedules` before and after are identical (26
  resource changes, same values). `tofu test` 50 passed at root (the IAP case
  asserts the Job, the grant and the Admin API target; the no-IAP case asserts
  the unchanged GET, the OIDC token and no Job), 2 in the example; `tofu
  validate` at root and in all four examples; kit `uv run pytest` 85 passed.
  The script was run in a kit webserver image to check that it parses and
  fails non-zero without a metadata server; the live 200 is still to be
  measured, so the box stays open.

### The wake Job behind IAP, live (measured 2026-12-13)

Applied at 4a02a1e to the same deployment: the wake Job and its runner grant
created, the existing `wake_schedules` job changed in place (POST to the
Admin API, `oauth_token` with the cloud-platform scope; no rename). One
forced run of that Cloud Scheduler job at 17:11:25 UTC: attempt recorded with
an empty (OK) status; one wake Job execution, created 17:11:26, succeeded at
17:11:37 with no retry; its log line `wake .../server_info: HTTP 200`; the
service's request log has `GET /server_info 200` at 17:11:34. That instance
was already up. Cold, the same day: the instance-count metric read 0 at 18:18
and 18:19 UTC (no request since the 18:00 tick's wake ended); the
`wake_schedules` job was forced at 18:20:03. Cloud Scheduler recorded the
attempt with an OK status; wake Job execution created 18:20:04, succeeded at
18:20:57, no retry; its log line `wake .../server_info: HTTP 200` at 18:20:54;
the service logged `Starting new instance` at 18:20:13 and the request as
`GET /server_info 200` with a latency of 40.6 s (the code server's startup
probe passed at 18:20:39, the webserver's at 18:20:54); the instance count
read 1 from 18:21. The box asks for a 200 with the access token, which holds; the
access token is now minted by the wake Job, since Cloud Scheduler cannot send
one to the service.

Image rolls outside Terraform: each later plan after a deploy workflow's roll
showed the tick Job and the wake Job moving to the rolled digests, because
the workflow moved only the service and the run-worker Job. The README now
lists which resources carry each image, and the `cloud_run_jobs_by_image`
output names the Jobs a roll must also move.

### An out-of-band roll moves every job (measured 2026-12-13)

The same deployment's deploy workflow now finds the jobs to roll by the labels
the module puts on them (`dagster-deployment`, `dagster-image`,
`dagster-code-location`), with no list of job names: it lists the region's
jobs before changing anything (its identity holds a custom role with only
`run.jobs.list`) and updates each match, with per-job update grants made from
`cloud_run_jobs_by_image`. Applying the labels changed the three existing jobs
in place. A dispatched roll found exactly the run-worker Job, the tick Job and
the wake Job, rolled and verified all three with the service, and an
untargeted plan afterwards showed no image or `DAGSTER_CURRENT_IMAGE` change on
any job; it showed only the `client` and `client_version` attributes `gcloud`
sets, going back to null on the service and the three jobs.
