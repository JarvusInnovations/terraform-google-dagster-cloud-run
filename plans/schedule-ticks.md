---
status: blocked
depends: [schedule-wakes]
specs: []
awaits:
  - "Maintainer decides, after schedule-wakes has run on a real deployment, whether firing schedules without the daemon is worth carrying private Dagster APIs"
issues: []
---

# Plan: Schedules fired by Cloud Scheduler, with a `Scheduler` class

## Scope

Rungs two and three for schedules. [schedule-wakes](schedule-wakes.md) wakes the
whole instance and lets the daemon fire the tick. This plan fires the tick itself:
Cloud Scheduler starts a short process that evaluates one named schedule, and a
custom Dagster `Scheduler` class tells Dagster that no scheduler daemon is
expected.

Nothing here is specified yet. The spec text is this plan's first step, written
after the proofs below, so it describes something measured. Until the maintainer's
decision, this file is a design record, not a commitment.

What it would buy over schedule-wakes:

- A tick costs seconds of one process, not an idle window of the whole instance.
- A schedule fires on time, not one cold start late.
- Schedules work with `ondemand_daemon = "none"` on request-based billing, when
  nothing else needs the daemon.
- A schedule that is switched off costs one short no-op, and with the toggle
  wired through (rung three) costs nothing.
- The UI stops showing an unhealthy scheduler daemon.

What it would cost:

- It leans on Dagster APIs with no stability promise. Every Dagster upgrade
  becomes a thing to test here.
- Two ways for a schedule to fire, by mode. That strains
  [modes are rungs, not forks](../specs/principles.md#modes-are-rungs-not-forks)
  unless the tick path is used in every mode or is strictly opt-in.
- A deployment on the queued run coordinator still needs a daemon to start the
  run the tick enqueues, so it gains little until it changes coordinator.

## Implements

No spec yet (see Scope).

## Approach

### Rung two: the tick

1. **Proof, on a real deployment.** A process built from the code-server image
   loads the instance and the code location, checks the schedule is switched on
   in Dagster's storage, and calls Dagster's own
   `launch_scheduled_runs_for_schedule` for one schedule. Confirm it writes a
   tick the UI shows, launches a run with the usual schedule tags, does nothing
   when the schedule is off, and launches nothing the second time for the same
   cron time. Find out whether it can load the code location in-process, since in
   `on-demand` the code server is only reachable inside the instance.
2. Decide the carrier from what step 1 shows: a Cloud Run job per code location
   that Cloud Scheduler runs with the schedule name as an argument (no IAP in
   the path at all), or a route in the instance.
3. Because the tick reads the toggle from storage, the UI's on/off switch already
   works at this rung without any change to Dagster.

### Rung three: the `Scheduler` class

1. A `Scheduler` subclass in the kit, named in `dagster.yaml`. Its first job is
   only to exist: Dagster requires the scheduler daemon only for its own default
   class, so with any other class the daemon sidecar stops evaluating schedules
   and the tick process is the single thing that fires them. That is what makes
   rung two safe beside a sidecar that is still there for sensors. It overrides
   nothing at this step.
2. Optionally, the toggle wired through: its start and stop pause and resume the
   schedule's Cloud Scheduler job after recording state the normal way. Dagster's
   docstring says those methods should not be overridden, the webserver's service
   account would need rights on the jobs, and Terraform must then ignore the
   paused flag. Only worth it if no-op ticks turn out to matter.

## Validation

- [ ] The proof in step 1 is measured and recorded, on the Dagster version the kit's example pins
- [ ] The maintainer's decision is recorded here, with the spec sections it leads to

## Risks / unknowns

- **Private APIs**, as above. The only prior art is the crontab and Kubernetes
  schedulers Dagster removed after 0.10 in favour of the daemon.
- **Two writers.** A tick process and a daemon writing schedule state at once,
  on object-storage run storage in particular. Rung three's class is the guard;
  prove it holds.
- **Catch-up.** A tick process that fails has no next daemon pass to recover it.
  Cloud Scheduler's retries are the whole recovery story; say so.

## Notes

Source reading behind this design (Dagster 1.13.31): `scheduler:` in
`dagster.yaml` accepts any `Scheduler` subclass; the base class provides the
start, stop and reset methods the UI toggle calls; the scheduler daemon is
required only when the configured class is the default one; tick history and the
next-tick display come from schedule storage and the cron string, not from the
daemon. Sensors have no equivalent plug point.
