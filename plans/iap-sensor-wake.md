---
status: done
pr: 12
depends: [bucket-sensors]
specs:
  - specs/module-interface.md
awaits: []
issues: []
---

# Plan: Bucket sensor wake behind direct IAP

## Scope

With `iap_allowed_domain` set, a file landing in a watched bucket wakes an
`on-demand` instance with nothing added outside the module. Today the module's
push wake is refused by IAP (Pub/Sub push can attach only an OIDC token), the
refused deliveries retry until the wake subscription's retention drops them, and
a consumer has to add its own relay. See
[bucket-sensors](bucket-sensors.md), Notes, step 7, for the measurements and the
three options.

Decided (maintainer, 2026-12-13: build the relay in): with IAP on, the module replaces the push
wake with a relay of its own, shaped like the wake `wake_schedules` already uses
behind IAP: something Google-native receives the topic's event and makes the
request with an access token of the wake invoker. The consumer-built relay that
is proven today is an Eventarc trigger per sensor starting one Workflows
workflow per deployment. Without IAP nothing changes.

Out of scope: sensors on sources other than a bucket.

## Implements

[specs/module-interface.md](../specs/module-interface.md): "Bucket event
sensors", the paragraph "Behind IAP the wake is a relay, not a push".

## Approach

1. Spec change: done with this plan, in the pull request that added it.
2. Offline: with IAP on, the push wake subscription is not created and the
   relay is; with IAP off, every existing address is unchanged.
3. Real apply on a deployment behind IAP: remove the consumer's relay, apply,
   drop a file with the instance at zero.

## Validation

- [x] `tofu test`: IAP on creates the relay and no push wake subscription; IAP off plans no change for existing consumers
- [x] Real, behind IAP, from zero: one file wakes the instance and launches one run, with no relay outside the module
- [x] Real: no refused deliveries on any subscription afterwards
- [x] README: the feature's extra resources and cost behind IAP

## Risks / unknowns

- Eventarc and Workflows need their APIs enabled and their grants took minutes
  to take effect in the measured project; document the retry.
- Moving an applied consumer from its own relay to the module's must not drop
  events in between.

## Notes

### Steps 1 and 2 (offline, 2026-12-13)

- **What was built** (`bucket_sensors.tf`). With `iap_allowed_domain` set, in
  `on-demand` with the daemon sidecar and at least one bucket sensor:
  `google_pubsub_subscription.bucket_sensor_wake` is not planned, and the module
  plans `google_workflows_workflow.bucket_sensor_relay[0]` (`<name_prefix>-wake`),
  `google_eventarc_trigger.bucket_sensor_relay["<sensor>"]` per sensor
  (`<name_prefix>-wake-<sensor>`, underscores to hyphens; a name over 63
  characters, or from a key ending in `_`, is cut and suffixed with 8 hex of
  the key's SHA-1 so `abc_` cannot collide with `abc`),
  `google_project_iam_member.bucket_sensor_relay_invoker[0]`
  (`roles/workflows.invoker`) and
  `google_service_account_iam_member.bucket_sensor_relay_token[0]` (token
  creator of the invoker on itself). Two locals split the old condition:
  `bucket_sensor_push_wakes_enabled` and `bucket_sensor_relay_wakes_enabled`;
  `bucket_sensor_wakes_enabled` is unchanged, so the invoker account and its
  grants keep their `[0]` addresses whichever wake is in use.
- **Identity: the existing wake invoker, as the spec says.** The trigger and
  the workflow both run as it. The relay an adopting project runs uses a
  dedicated account; nothing the relay needs is something the invoker should
  not hold: it already has IAP access on the service, token creator on itself
  adds nothing it could not already do as itself, and a separate trigger
  account would need the same project-wide `roles/workflows.invoker`. No
  `roles/eventarc.eventReceiver` (needed only for audit-log triggers, per the
  provider docs; the adopting project's relay has none and works).
- **One breadth the spec did not state, now amended in it.** Workflows has no
  per-workflow IAM (the provider has no `google_workflows_workflow_iam_*`
  resource), so "may start the workflow" is `roles/workflows.invoker` on the
  project: the invoker may start any workflow there. An IAM condition on
  `resource.name` might narrow it; not tried, because an untested condition
  that is wrong would silently stop every wake.
- **Workflow.** Same shape as the adopting project's proven relay, with two
  changes: the token step is retried with `http.default_retry`, and the
  token's lifetime is 1800 s (theirs 300 s) so it outlives every wake attempt
  (4 x 320 s plus backoff); with 300 s a retry after a slow cold start would
  carry an expired token and fail as a 401. The wake step retries with
  `http.default_retry_predicate` (429, 502, 503, 504, connection errors,
  timeouts), 3 retries, backoff 10 s doubling to 60 s; a 401 or 403 is not in
  that predicate, so it fails the execution at once.
- **Provider arguments** were read from the provider schema, at the floor this
  repo allows (google 7.0.0) and at what `tofu init` resolves today (8.12.0):
  every argument used exists in both (`deletion_protection` on the workflow;
  `transport.pubsub.topic` and `destination.workflow` on the trigger).
  `retry_policy` on the trigger exists only in later versions and is not used.
- **No `moved` block, on purpose.** Turning IAP on, or upgrading a deployment
  already behind IAP, destroys each `bucket_sensor_wake` push subscription and
  creates the relay. `moved` can only rename the same object; the push
  subscription has no counterpart in the relay (Eventarc makes and owns its own
  subscription on the topic), and a cross-type move is not supported for these
  resources. The pull subscription holds every event across the apply, so
  nothing is lost; the next wake of any kind delivers them.
- **IAP off is unchanged**, checked two ways. `tofu test -verbose` plans of
  four scenarios (on-demand without IAP with two sensors and a wake cron;
  on-demand, split and consolidated with IAP) were captured before and after
  the change and diffed: the three that should not change are byte-identical,
  and the on-demand-with-IAP plan differs by exactly the push subscription
  (gone) and the four relay resources (new). The suite asserts the same
  (`no_iap_plans_no_relay`, and the existing push-wake assertions pass
  unchanged).
- **Tests.** Module `tofu test`: 58 passed (8 new in
  `tests/bucket_sensors.tftest.hcl`: relay with IAP, no relay without IAP, two
  sensors give two triggers and one workflow, split and consolidated behind IAP
  give no relay, IAP without sensors gives none, a long key and a trailing
  underscore give valid, distinct trigger IDs). Example tests and validates
  pass; CI's fake-token example plans pass; kit pytest: 85 passed.
- **Unverified offline.** Eventarc's exact trigger-ID rule (the module keeps
  to lowercase letters, digits and hyphens, at most 63, starting with a letter
  and not ending in a hyphen, the strictest plausible reading); the workflow
  source is checked only as text, not by the Workflows API.

### What a person must run to tick the open boxes

Both open boxes are one real apply behind IAP. On an adopting deployment that
runs its own relay today (one sensor, `on-demand`, daemon sidecar, direct IAP),
with `eventarc.googleapis.com` and `workflows.googleapis.com` already enabled:

1. Pin the module to this branch's head and `tofu plan -concise`. Expect,
   from the module only: destroy
   `module.<name>.google_pubsub_subscription.bucket_sensor_wake["<sensor>"]`;
   create `module.<name>.google_workflows_workflow.bucket_sensor_relay[0]`,
   `module.<name>.google_eventarc_trigger.bucket_sensor_relay["<sensor>"]`,
   `module.<name>.google_project_iam_member.bucket_sensor_relay_invoker[0]`,
   `module.<name>.google_service_account_iam_member.bucket_sensor_relay_token[0]`.
   Nothing else from the module. The module's names
   (`<name_prefix>-wake`, `<name_prefix>-wake-<sensor>`) were checked against
   the adopting project's relay and do not collide with it, so both can exist.
2. Apply **with the consumer's own relay still in place**. Both relays then
   wake on each file, which is harmless (one instance; the sensor dedups by
   run key). If the trigger is refused with a 403 naming Pub/Sub, or the
   first execution fails on the token step, wait a few minutes and re-apply.
3. Let the instance reach zero (15 minutes idle), drop one file, and check:
   an execution of `<name_prefix>-wake` succeeded with return 200, the
   instance started, the sensor launched one run and it succeeded. This
   alone does not tick box 2, because the consumer's relay also woke it.
4. Remove the consumer's own relay (its trigger, workflow, account and
   grants) and apply; the module's resources must be untouched. Events are
   not at risk at any point: they wait in the pull subscription, and both
   relays are present until step 4.
5. Let the instance reach zero again, drop one file: one execution of the
   module's workflow, one wake, one run, succeeded. **Ticks box 2.**
6. An hour or more later, in Cloud Monitoring read
   `pubsub.googleapis.com/subscription/push_request_count` by `response_class`
   for every subscription on the sensor's topic: the module's push wake no
   longer exists, and the one push subscription left (Eventarc's) shows only
   `ack` responses. The workflow shows no failed executions. **Ticks box 3.**

### Real apply (measured 2026-12-13)

An adopting deployment behind direct IAP, `on-demand`, one bucket sensor, pinned
to this branch at 287e4aa, which until then woke through its own relay outside
the module. Times in UTC.

- **Step one, both relays in place.** The plan was 4 to add (workflow, trigger,
  two grants) and 1 to destroy (the push wake subscription); applied at 22:30
  with no error and no new service revision. With the instance at zero for 16
  minutes, one object was written at 22:32:42. The module's workflow started
  1 s later, got its token, and its `GET /server_info` returned 200 on the
  first attempt after a 41 s cold start. One sensor tick, one run with run key
  `<object>#<generation>`, succeeded 77 s after the upload. The grants were two
  minutes old and showed no propagation error. Both relays fired, as expected.
- **Step two, the adopter's relay removed** (6 destroyed, 22:41). With the
  instance at zero again, one object at 23:20:12: exactly one workflow
  execution, SUCCEEDED with 200 in 42 s with one attempt; exactly one
  `GET /server_info` from Workflows; one tick, one run, succeeded 86 s after
  the upload; the next tick skipped with no new events.
- **No refused deliveries.** The topic then had two subscriptions, the pull
  subscription and the trigger's own. `push_request_count` showed only
  `ack_200` on the trigger's subscription and no 401 or 403 anywhere. No
  execution of the workflow failed.
- The Workflows API accepted the workflow source as written. Eventarc and
  Workflows were already enabled in that project, so the first-enable delays
  noted above were not seen again.

## Follow-ups

- **Dropped: narrowing `roles/workflows.invoker` with an IAM condition.** It is
  project-wide because Workflows has no per-workflow IAM. A condition on the
  resource name might narrow it; a wrong one would silently stop every wake.
  Not worth the risk without a reason.
