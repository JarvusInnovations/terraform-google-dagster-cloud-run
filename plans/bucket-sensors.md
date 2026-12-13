---
status: done
pr: 9
depends: [optional-cloud-sql]
specs:
  - specs/module-interface.md
  - specs/deployment-kit.md
awaits: []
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
- Schedules mirrored to Cloud Scheduler from definitions
  ([cloud-scheduler-schedules](cloud-scheduler-schedules.md)).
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

- [x] The wake request is acknowledged (2xx) by a real webserver, or the chosen fallback is measured and recorded
- [x] `tofu fmt -check -recursive`, `tofu validate` at root and in all examples, and `tofu test` pass
- [x] Offline plan: `on-demand` with one entry adds topic, notification, two subscriptions and grants; `consolidated` adds the same without the push subscription
- [x] Existing examples plan with no resource address changed
- [x] `kit` unit tests pass without Google credentials
- [x] Export from the example's definitions writes the map the example plans with; a second run writes an identical file
- [x] Adding a second sensor in Python and re-running export then plan adds only that sensor's resources; removing it plans only their destruction
- [x] Real apply: file lands, cold instance wakes, one run launches, instance scales back to zero (behind direct IAP, with the consumer's relay as the wake: Notes, step 7)
- [x] Real apply without IAP: the module's own push wake brings up a cold instance (Notes, "Without IAP")
- [x] Real apply: the same event delivered twice launches one run
- [x] README states the feature's cost and its trade-offs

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

## Notes

### Step 1: the wake request (measured 2026-12-11)

Measured against `dagster-webserver` 1.13.33 (current stable; the kit pins no
Dagster version) run locally with `--empty-workspace`, once at the root and
once with `--path-prefix /dagster`. Every request was a `POST`. Results were
identical with and without the prefix (routes below are relative to it).

With a Pub/Sub-style wrapped body (`{"message": {...}, "subscription": ...}`,
`Content-Type: application/json`), which is what a default push subscription
sends:

| Route | Status |
| --- | --- |
| `/server_info` | 405 (GET-only route) |
| `/dagit_info` | 405 |
| `/` and any UI path (`/{path}`) | 405 |
| `/logs/...`, `/notebook`, `/download_debug/...` | 405 |
| `/graphql` | 400 "No GraphQL query found in the request" |
| `/graphql?query=%7B__typename%7D` | 400 (a JSON content type makes the endpoint read the body only) |
| `/report_asset_observation/<key>` | 200, **but it records a runless observation for `<key>`**: a GraphQL read afterwards listed a new asset. A write per wake, ruled out. |

So no route acknowledges a wrapped push without a side effect.

Pub/Sub's payload unwrapping (`no_wrapper`, metadata off) sends the message
data as the body and, per Google's documentation, sets **no** `Content-Type`.
Dagster's GraphQL endpoint then reads the query from the URL. Measured:

| `POST /graphql?query=%7B__typename%7D` | Status |
| --- | --- |
| no `Content-Type`, empty body | 200 `{"data":{"__typename":"Query"}}` |
| no `Content-Type`, a JSON object storage notification body | 200 |
| `Content-Type: text/plain` or `application/octet-stream`, either body | 200 |
| `Content-Type: application/json`, either body | 400 |

**Chosen:** the wake is an unwrapped push subscription (no metadata headers)
whose endpoint is `<webserver>/<path_prefix>/graphql?query=%7B__typename%7D`:
a read-only query that touches no storage. The fallbacks (short retention with
a dead-letter topic, another carrier) were not needed. Not verified offline:
that a real Pub/Sub unwrapped push omits `Content-Type` as documented, and that
it passes Cloud Run IAM and direct IAP with the wake invoker's OIDC token. The
real apply (step 7) confirms both. The wake subscription still keeps the
shortest retention (10 minutes) so a wake that never acks cannot hold the
instance up for long.

### Steps 2 to 6 (offline)

- **Wake invoker reuse.** `local.wakes_enabled` in `wake.tf` is now true for
  `wake_schedules` or an on-demand bucket sensor wake; the account and its
  grants keep their `[0]` addresses and the account's description is
  unchanged. Offline plans (fake token, no backend, as CI runs them) of
  `consolidated-starter` (consolidated and on-demand), `ondemand-no-sql` (with
  and without a wake cron, `bucket_sensors = {}`) and `private-proxy` list
  exactly the same resource addresses before and after this work.
  `split-production` reads `google_project` at plan, so it cannot be planned
  offline; its split shape is covered by the mocked `tofu test` suites.
- **Subscriber.** Sensors are evaluated in the code server, which runs as the
  primary service account in every mode, so that account gets
  `roles/pubsub.subscriber` (the spec said "the code location's service
  account"; amended).
- **Publisher grant.** Read from `google_storage_project_service_account` per
  distinct bucket project. That read needs real credentials at plan, so CI's
  fake-token plan of `ondemand-no-sql` passes `bucket_sensors = {}` and the
  example's own mocked `tofu test` plans it with the generated file.
- **Pull subscription** never expires for inactivity (the default deletes a
  subscription after 31 idle days) and keeps 7 days of events; ack deadline
  120 s. **Wake subscription**: ack deadline 600 s, retention 10 minutes,
  backoff 10 s to 600 s, unwrapped, no metadata.
- **Kit.** The sensor starts `RUNNING` by default (a stopped sensor would
  defeat the point); a failed batch is handed back at once (ack deadline 0);
  non-finalize events add their type to the default run key. 30 pytest cases,
  clients faked. The kit test suite also exports the example's definitions and
  checks the result is byte-identical to the committed
  `bucket_sensors.auto.tfvars.json`; the example's `tofu test` plans with that
  file.
- **Add/remove a second sensor** is verified only structurally: the export
  adds or drops one key (kit tests) and every resource is `for_each`-keyed by
  sensor name (`two_entries_are_independent`). A plan against existing state
  was not run offline, so that box stays open for the real apply.
- **Not verified offline**, for step 7: an unwrapped push omits
  `Content-Type` as documented; the push's OIDC token passes Cloud Run IAM
  and, with IAP on, direct IAP (same assumption as `wake_schedules`); older
  projects may need `roles/iam.serviceAccountTokenCreator` for the Pub/Sub
  service agent on the invoker (documented, not granted); the
  acknowledge-before-submit gap (risk above) is still unmeasured.

### Step 7: real apply (2026-12-11)

Applied in an adopting project: `on-demand`, direct IAP on the service, Dagster
1.13.31, one bucket sensor, pinned to this branch's head.

**What held.** Declared once in Python, exported to the generated file,
planned and applied: topic, notification, both subscriptions and grants, and
the subscription variable on the code server. Four file drops, one run each,
all succeeded.

Cold wake, times in UTC:

| Time | Event |
| --- | --- |
| 03:09:09 | instance shut down (idle window) |
| 03:09:39 | object finalized in the bucket |
| 03:09:40 | wake request sent |
| 03:10:15 | daemon up; the wake request answered 200 after 43 s |
| 03:10:16 | first sensor tick reads the event from the pull subscription |
| 03:10:20 | run launched |
| 03:11:01 | run worker finished, succeeded |

With a warm instance the sensor saw a drop within 14 s (its 30 s interval).
After the earlier drops the instance returned to zero 15 minutes after the
last request, as configured.

**What did not: the module's push wake cannot pass direct IAP.** Pub/Sub push
can only attach an OIDC token. IAP on a Cloud Run service with the managed
OAuth client rejects that token form for a service account, the same refusal
`wake_schedules` gets there. The cold wake above was made by a relay the
consumer added outside the module: an Eventarc trigger on the module's topic
starts a Workflows workflow, which fetches a short-lived access token for its
own service account from IAM Credentials (scopes `openid` and
`userinfo.email`) and sends a `GET /server_info` with it. That account holds
`roles/iap.httpsResourceAccessor` on the service and token creator on itself.
So the unwrapped-push wake of step 1 is still unproven on a real deployment
without IAP (box above).

Options for the module, for the maintainer:

1. Build the relay in when IAP is on, for both `wake_schedules` and bucket
   sensors. One workflow per deployment; a trigger per sensor.
2. Take an IAP OAuth client id as the OIDC audience and require that client
   allowlisted in IAP. Fewer resources, but it needs a custom OAuth client.
3. At least a switch that drops the push wake, so a consumer's relay is the
   only wake and no 401 retries run.

**Found on the way.**

- Workflows attaches its own OAuth2 token only to `googleapis.com` addresses
  ("invalid domain for OAuth2"). Hence the explicit token fetch.
- After first enabling the APIs, the Eventarc trigger was refused twice with a
  403 naming Pub/Sub and went in a few minutes later. The token creator grant
  also took about three minutes to take effect. Document both; a retry is
  enough.
- `-target` was needed to hold back unrelated pending changes. The module
  plans cleanly that way.
- Two "another SENSOR daemon is still sending heartbeats" errors while the old
  and new revisions overlapped at the roll. They cleared within 30 s.
- With IAP on, the module's push wake subscription is still created and its
  deliveries are refused until the 10-minute retention drops them. Harmless,
  but noise (option 3).

**Still open.** The same event delivered twice; the acknowledge-before-submit
gap; add and remove a second sensor against real state; the kit on Dagster
1.13.33 against a real Pub/Sub (it ran on 1.13.31).

### Checks against the same deployment (measured 2026-12-13)

Same consumer deployment behind direct IAP, pinned to aac6e3b (Dagster
1.13.31), one applied bucket sensor. Plans are read-only against the real state.

- **Same event twice, one run.** Uploaded one test object to the watched bucket
  (warm instance). The next sensor tick launched one run, run key
  `<object>#<generation>`, which succeeded. Then published to the sensor's
  topic a second message with the notification's attributes (`bucketId`,
  `objectId`, `objectGeneration`, `eventType`, `payloadFormat`,
  `notificationConfig`, `eventTime`) and the object resource as body. The next
  tick, 8 s later, was `SKIPPED` with that run key; the daemon logged
  `Skipping 1 run for sensor ... already completed with run keys: [...]`.
  Dagster's storage holds exactly one run with that key, and one run in all
  created in the window. This is the cross-tick case (a redelivery after the
  first tick acked). Two copies in one pull batch were not sent; in Dagster
  1.13.31 the daemon adds each submitted key to the tick's existing-run map
  before the next request (`_daemon/sensor.py`), read but not measured.
- **Adding a second sensor, plan only.** Added a second `bucket_sensor` on the
  same bucket with a prefix, re-ran the export from the deployed image, planned.
  Against the baseline plan the module adds exactly the six resources keyed by
  the new name (topic, publisher grant, notification, pull subscription,
  subscriber grant, wake subscription) and changes the service in place by
  one env var, `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<NEW NAME>`. The consumer's
  own relay added one trigger for it. Nothing keyed by the first sensor changed.
- **Removing, plan only, and only the nearest case.** Removing a second sensor
  needs it applied first, which was not done. Instead the applied (only)
  sensor was removed in Python, exported (empty map) and planned: the module
  destroys exactly the six resources keyed by its name, removes its env var
  from the service, and, because it was the last on-demand wake user and the
  consumer passes no `wake_schedules`, the shared wake invoker (account, its
  run invoker grant, its IAP grant). Everything else destroyed was the
  consumer's own (its bucket, relay, APIs). So per-key destruction is shown
  against real state; "only that sensor's" with another left in place is not,
  and the box stays open.
- **The module's push wake under IAP**, for the record: Pub/Sub reports 50
  push requests to the wake subscription since 2026-12-11, all
  `auth_required_401`. Unchanged from step 7.
- **Without IAP: not done.** No deployment without IAP was available.
  Cheapest honest way: the `ondemand-no-sql` example, or any on-demand
  deployment with `iap_allowed_domain = null`, one sensor, let the service
  reach zero, drop a file, and read the wake subscription's
  `push_request_count` (expect `success`) and the instance count.

### Events while a sensor is off (measured 2026-12-13)

Same deployment, Dagster 1.13.31, through GraphQL as the checks account. The
sensor was stopped (`stopSensor`) at 16:49:02 UTC; two test objects were
uploaded at 16:49:05. The pull subscription held 2 undelivered messages from
16:51 on and the sensor wrote no tick after 16:48:43. Started again
(`startSensor`) at 16:52:10: the first tick, at 16:52:15, launched both runs,
one per object, run keys `<object>#<generation>`, both succeeded, and the
subscription read 0 by 16:54. So a sensor switched back on runs the backlog it
missed, as read from the code: nothing pulls while it is stopped, the pull
subscription keeps unacknowledged events for 7 days (`message_retention_duration`
604800 s, no expiration), and each tick takes up to 100. Not measured: a
backlog older than the retention, which Pub/Sub drops.

### A second sensor added and removed with real applies (measured 2026-12-13)

Same deployment behind IAP, module at 4a02a1e. A second `bucket_sensor` on the
same bucket with a prefix was declared in Python, exported, planned and
applied: 7 created (the module's six resources keyed by the new name, and the
consumer's own relay trigger for it), the service changed in place by exactly
one env var (the new sensor's subscription), nothing keyed by the first sensor
touched; the rest of the plan was image-roll effects only (below). One object
under the new prefix started one run from the new sensor, as expected, and
also one from the first sensor, which watches the whole bucket; both runs
succeeded with the same run key, each tagged with its own sensor. Then the
sensor was removed in Python, exported (the file equal to the one before the
add) and applied: the same 7 destroyed, the one env var removed, nothing
shared destroyed (wake account, relay workflow, bucket, APIs stay), nothing
keyed by the first sensor touched. An object afterwards started exactly one
run, from the first sensor; the second sensor was gone from the definitions.

Plan noise worth knowing: after a roll by the consumer's deploy workflow,
every plan also showed `client`/`client_version` leaving the service and the
run-worker Job (set by `gcloud`), and the tick Job and the wake Job moving to
the rolled images, which that workflow did not move.

### Without IAP: the module's own wakes, real apply (measured 2026-12-13)

A temporary, self-contained deployment applied for this test and destroyed
after it: module pinned to 5d4676e, `on-demand` with the daemon sidecar,
`iap_allowed_domain = null`, `public_ingress = false` (only Cloud Run IAM
admits a caller), Dagster 1.13.31, one bucket sensor on its own new bucket, one
`wake_schedules` cron that could not fire during the test, its own state and
logs buckets, and no `schedules`. Its images were the adopting deployment's
images with one layer replacing `dagster.yaml`, so that runs launch only in
this deployment's run-worker Job (the instance config names that Job and the
scheduler's name prefix; reusing another deployment's images unchanged would
launch runs in that deployment's Job).

- **Unauthenticated request:** 403 from Cloud Run on `/server_info` and
  `/graphql`, GET and POST; nothing reached Dagster.
- **Bucket event from zero.** With the instance count at zero for more than
  five minutes, one object was written to the bucket. The wake subscription
  delivered exactly once, `push_request_count` `response_class = ack`,
  `response_code = ack_200`, no retries. The service logged the unwrapped
  `POST /graphql?query={__typename}` from Pub/Sub with status 200 and a latency
  of 26 s (the cold start), and an instance started in the same second as
  the upload. The code server was up about 11 s after the upload, the sensor
  ticked about 16 s after it and launched one run, and that run, the only
  execution of the deployment's run-worker Job, succeeded about 65 s after the
  upload, with run key `<object>#<generation>`. The pull subscription's
  backlog stayed at zero; the state was written only to the deployment's own
  state bucket.
- **The push's OIDC token needed no extra grant.** The service admits no
  caller without a valid token, yet the push was admitted. The wake account's
  own IAM policy was empty, and the Pub/Sub service agent held only
  `roles/pubsub.serviceAgent` at project level. So in a project created after
  April 2021 the documented token-creator grant was not needed.
- **`wake_schedules` from zero.** Running the Cloud Scheduler job by hand,
  again from zero: the attempt finished with HTTP 200 from `GET /server_info`
  (user agent Cloud Scheduler, OIDC as the wake account), latency 24 s, with
  an instance started at the request and the code server up about 10 s later.
  No run was launched.
- Only the one sensor ran: both schedules in the definitions ship off and the
  daemon ran no scheduler (`CloudSchedulerScheduler`), so nothing else fired.

## Follow-ups

- **Deferred, maintainer decision: the bucket sensor wake behind direct IAP.**
  The push wake works without IAP and is refused behind direct IAP, where a
  consumer must still add its own relay. The three options are in Notes,
  step 7. No issue is filed yet. The plan closes with this open because
  everything it set out to build is built and measured; the decision is new
  scope for a plan of its own.
