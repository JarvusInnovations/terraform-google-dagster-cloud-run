---
status: planned
depends: [bucket-sensors]
specs:
  - specs/module-interface.md
  - specs/deployment-kit.md
awaits: []
issues: []
---

# Plan: Schedule wakes from the definitions (`schedule_wakes`)

## Scope

A Dagster schedule written in Python fires unattended in `on-demand` mode with
nothing else declared: the deploy reads the schedules out of the definitions and
creates one Cloud Scheduler wake per cron. The stock daemon still fires the tick,
so the UI toggle, tick history and run tags are untouched.

This is the first of three rungs for schedules. The other two are in
[schedule-ticks](schedule-ticks.md) and are not started by this plan.

In scope:

- `kit/schedule_wakes.py`: the export that turns the definitions into a generated
  `schedule_wakes.auto.tfvars.json`. No hand-written map (maintainer decision,
  2026-12-11, made for bucket sensors and applied here).
- The `schedule_wakes` variable that file fills, and its Cloud Scheduler jobs.
- The IAP fix for every Cloud Scheduler wake: an access token in place of the
  OIDC token when `iap_allowed_domain` is set.
- The `ondemand-no-sql` example gains one schedule end to end, with the export
  step in its deploy walk-through.
- README: the feature, how late a schedule fires, and what a wake costs.

Out of scope:

- Firing a schedule without the daemon, and a custom Dagster `Scheduler` class
  ([schedule-ticks](schedule-ticks.md)).
- Reading the on/off toggle from Dagster's storage to skip wakes for schedules
  that are switched off.
- Removing `wake_schedules`. It stays.
- Any change to bucket sensors' push wake behind IAP. That is the open decision
  in [bucket-sensors](bucket-sensors.md), Notes, step 7.

## Implements

- [specs/module-interface.md](../specs/module-interface.md): "Schedule wakes from
  the definitions (`schedule_wakes`)" and "Wakes behind IAP".
- [specs/deployment-kit.md](../specs/deployment-kit.md): "Schedule wakes".

## Approach

1. **Prove the two things the design rests on, before any code.** Both on a real
   `on-demand` deployment, with a throwaway schedule and a hand-made Cloud
   Scheduler job. Record what was measured in Notes.
   - **A wake at the cron time fires that tick.** With the instance at zero, wake
     it at the schedule's cron time. Confirm the daemon launches exactly one run
     whose scheduled time is the cron time, and note how many seconds late it
     starts. Repeat for a schedule the daemon has never seen before its first
     cron time (deployed, default status running, instance never woken since):
     a schedule with no stored state starts counting from when the daemon first
     sees it, so its first tick may be lost.
   - **Cloud Scheduler's access token passes IAP.** A job with `oauth_token`
     (scopes `openid` and `userinfo.email`) against the service URL behind IAP
     returns 200. Google documents the token form, and the same token minted
     another way has passed IAP on an adopting deployment, but Cloud Scheduler
     sending it to a URL that is not a Google API is unmeasured.
   If the first fails, fall back to waking a fixed lead before the cron time and
   accept that only crons whose lead can be computed are mirrored. If the second
   fails, the IAP wake goes through the same relay bucket sensors end up with.
2. `schedule_wakes.tf`: jobs keyed by schedule name and cron, so one entry changes
   alone. Names from `name_prefix`, the schedule name and a short hash of the
   cron. The invoker service account in `wake.tf` is created when any of the three
   wake features is on. No existing resource address changes.
3. The IAP token switch in `wake.tf`, shared by `wake_schedules` and
   `schedule_wakes`. Correct the comment there that says the OIDC token works
   with every ingress posture.
4. Preconditions: fail with `ondemand_daemon = "none"`; create nothing in `split`
   and `consolidated`; validate the key and the five-field shape of each cron.
5. `kit/schedule_wakes.py` and its tests: stable sorted output, macro expansion,
   several crons on one schedule, time zone default, the high-frequency warning,
   and a failed export for a seconds field, for a schedule with no cron string,
   and for definitions that do not load.
6. Example, offline `tofu test` cases (on-demand creates the jobs, consolidated
   creates none, daemon `none` fails, IAP switches the token on both kinds of
   wake, two entries are independent), README.
7. Real apply against the deployment the maintainer names: a schedule added in
   Python only fires unattended from a cold instance, and removing it destroys
   its job.

## Validation

- [ ] A wake at the cron time launches that tick, once, with the cron time as its scheduled time; lateness measured and recorded
- [ ] A schedule's first tick after its first deploy fires, or the README says what the consumer must do so that it does
- [ ] Cloud Scheduler's access token gets a 200 through IAP, or the fallback is measured and recorded
- [ ] `tofu fmt -check -recursive`, `tofu validate` at root and in all examples, and `tofu test` pass
- [ ] Existing examples plan with no resource address changed; a deployment using `wake_schedules` without IAP plans no change
- [ ] `kit` unit tests pass without Google credentials
- [ ] Export from the example's definitions writes the map the example plans with; a second run writes an identical file
- [ ] Changing a schedule's cron in Python and re-running export then plan replaces only that schedule's job
- [ ] Real apply: a schedule declared only in Python fires from a cold instance, and the instance returns to zero
- [ ] README states how late a schedule fires and what each wake costs

## Risks / unknowns

- **Both proofs in step 1.** The daemon's catch-up behaviour is read from Dagster
  1.13.31's source, not measured: after a gap it launches only the latest missed
  tick. That is exactly what this design wants, and exactly why a schedule that
  ticks several times between wakes would drop the earlier ones. Here each tick
  has its own wake, so at most one is ever pending.
- **A wake that fails.** If the wake request fails and Cloud Scheduler's retries
  run out, the tick waits for the next wake of any kind, and an earlier tick of
  the same schedule is then dropped for good. Set the job's retry count and
  state the behaviour.
- **Cron dialects.** Dagster's cron parser and Cloud Scheduler's disagree at the
  edges (day-of-month combined with day-of-week, daylight-saving transitions,
  names for months and days). A wake at a slightly different time than the tick
  is harmless when it is early by less than the idle window and costs lateness
  when it is late. Test the combined-day case and document what is unsupported.
- **Schedules that are switched off still wake the instance.** Accepted in this
  rung and stated in the README; rung 3 in [schedule-ticks](schedule-ticks.md) is
  what removes it.
- **Loading definitions in the deploy pipeline.** Same risk as the bucket sensor
  export, same answer.
- **Two exports, two generated files.** Each feature has its own file and its own
  command so neither depends on the other. If a third declared source arrives,
  fold them into one command then.
