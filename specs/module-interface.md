# Module Interface

The contract consumers program against: deployment modes, the variable surface, and
outputs. Declarative — what must be true, not how resources implement it.

## Deployment modes

One `deployment_mode` variable selects the topology (`split`, `consolidated`,
`on-demand`). Shared infrastructure (run storage — Cloud SQL or a state bucket —
buckets, secrets, service accounts, run-worker Jobs) is identical across modes;
switching modes never touches it.

### `split` (default)

- Webserver: Service, scale 0→N, request-based billing (`cpu_idle = true`),
  `min_instance_count` configurable (default 0).
- Daemon: Worker Pool, exactly 1 instance.
- Code server: one internal gRPC Service per `code_locations` entry, scale 0→1,
  request-based billing.
- Any number of code locations.

### `consolidated`

- One always-on Service running three containers: webserver (ingress container,
  port 3000), code server (gRPC :3030, started first via container dependency +
  startup probe), daemon (no port).
- `max_instance_count = 1` — the daemon is a singleton; two instances would
  double-fire schedules.
- Instance-based billing (`cpu_idle = false`) on every container — under
  request-based billing the daemon sidecar is CPU-starved between UI requests and
  silently misses ticks.
- Startup probes must satisfy Cloud Run's constraint `timeout_seconds <= period_seconds`.
- Exactly one code location. More than one entry in `code_locations` fails at plan
  time via precondition ([modes are rungs, not forks](principles.md#modes-are-rungs-not-forks)).
- Webserver and daemon reach the code server at `localhost:3030`; no internal
  code-server Service and no invoker IAM for it exist in this mode.
- When Cloud SQL is used, the socket is provided by an explicit Cloud SQL Auth
  Proxy sidecar over a shared in-memory volume — Cloud Run's managed Cloud SQL volume does not
  function in multi-container services (empirically: the API silently keeps the
  mount on only one container and the socket never materializes), and the
  working v1 annotation path is not settable through the v2 API. Single-container
  split services keep the managed volume.

### `on-demand`

- The **same single-instance topology as `consolidated`** (same Service, same
  constraints: single code location enforced at plan time, instance-based billing,
  startup ordering, localhost gRPC) differing in exactly one thing:
  `min_instance_count = 0`. The instance scales to zero when idle and cold-starts
  on the next UI request.
- The daemon runs only while the instance is up (a UI session plus Cloud Run's
  ~15-minute idle window). Schedules and sensors do not fire unattended — the
  documented, accepted trade for demo and occasional-manual-run instances.
- `cpu_idle = false` is retained: Cloud Run scales down on absence of *requests*,
  not CPU, so while up the daemon has full CPU and reliably drains the run queue —
  even if the user closes the tab right after launching a run.
- Launched runs execute in their own Cloud Run Jobs and continue (writing status
  to run storage) after the UI instance scales to zero.
- ~$0/month Cloud Run cost at idle; Cloud SQL, when used, remains the only
  always-on cost. Without Cloud SQL (see [Run storage](#run-storage)) the
  instance costs nothing at rest beyond stored objects.

#### Daemon switch (`ondemand_daemon`)

- `"sidecar"` (default): the daemon runs as a container in the instance, as above.
- `"none"`: no daemon container runs. Schedules, sensors, backfills, run
  monitoring and the queued run coordinator do not work; the consumer's
  `dagster.yaml` must use the default (immediate) run coordinator so the webserver
  launches runs directly. With no background work left, every container switches
  to request-based billing (`cpu_idle = true`), which also lifts the
  always-allocated "instance total >= 1 vCPU" floor.
- Any value other than `"sidecar"` outside `on-demand` mode fails at plan time
  ([modes are rungs, not forks](principles.md#modes-are-rungs-not-forks)).

#### Waking for schedules (`wake_schedules`)

Schedules in `on-demand` fire only while the instance is up. The supported pattern
for a small number of predictable cron times is to wake the instance shortly before
each one: an optional `wake_schedules` list of cron strings creates one Cloud
Scheduler job per entry that, without IAP, `GET`s the webserver's `/server_info`
(under `path_prefix`) with an OIDC token from a dedicated invoker service
account, and behind IAP runs a wake Job that makes that request (below). The
consumer writes each wake cron already offset (e.g. `"55 5 * * *"` for a 6:00
schedule); the module does not derive offsets from Dagster schedules. Cloud Run
keeps an idle instance up for a window (about 15 minutes, not guaranteed), so the
daemon ticks through the cron time. `wake_schedules` is valid only in `on-demand`
mode with the daemon sidecar; otherwise it fails at plan time.

#### Schedules fired by Cloud Scheduler (`schedules`)

`wake_schedules` keeps the daemon in charge of schedules and only makes sure an
instance is up. `schedules` takes the daemon out of it: Cloud Scheduler is the
clock, a short process fires each tick, and Dagster still shows and controls the
schedule as its own.

**A schedule is declared once, in the consumer's Python, as an ordinary Dagster
schedule.** It needs no decorator and no annotation. At deploy time the kit's
export (see `deployment-kit.md`) loads the code location's definitions and writes
every schedule it finds to a `schedules.auto.tfvars.json` file, which the same
`tofu apply` that moves the images then reads. Nobody writes or edits that file:
adding a schedule to the code and deploying creates its Cloud Scheduler job,
changing its cron changes the job, and removing it destroys the job.

The module's input is the `schedules` variable that file fills: a map, keyed by
the Dagster schedule's name, of `{ crons (one or more five-field cron strings),
time_zone (default "Etc/UTC"), code_location (optional when there is exactly
one) }`. For each code location that has schedules the
module creates one **tick Job**: a Cloud Run Job on the code-server image, with
the run worker's service account, environment and storage access, whose command
is the kit's tick (see `deployment-kit.md`). For each cron of each entry it
creates one Cloud Scheduler job, keyed by the schedule name and the cron so
entries are independent, that runs the tick Job with the code location's key and
the schedule's name as its arguments, as a dedicated invoker service account that may run that Job and
nothing else. Because the tick process launches runs itself under the default
run coordinator, the run worker's service account may also start its own
run-worker Job. The request goes to the Cloud Run API, so it is the same in every
ingress posture and never meets IAP.

What stays Dagster's own:

- **The tick.** The tick process calls Dagster's scheduler function for that one
  schedule, so the tick record, the run, its tags and its scheduled time are
  written as the daemon writes them, and a tick that already fired is not fired
  again. Tick history and the next-tick time in the UI are unchanged.
- **The toggle.** Switching a schedule on or off in the UI records state in
  Dagster's storage as always. The tick process reads that state and does
  nothing for a schedule that is off, so the switch takes effect at once. The
  kit's scheduler class then also pauses or resumes the schedule's Cloud
  Scheduler jobs, so a schedule that is off costs nothing. Every job the module
  creates starts enabled, whatever the schedule's default status, because a job
  created for a new schedule or a changed cron cannot know the stored toggle;
  afterwards the module ignores the job's pause state, because the toggle owns
  it. A tick that finds its schedule off fires nothing and pauses the
  schedule's jobs itself, through the same call the toggle's stop makes, so the
  stored state is the truth again after at most one empty tick: a schedule that
  ships off pauses its job on its first tick, and a cron changed while the
  schedule is on keeps firing. The webserver's service account and the tick's
  (the run worker's) get the right to pause and resume jobs, and nothing more,
  for these purposes.
- **Daemon health.** The consumer's `dagster.yaml` names the kit's scheduler
  class. Dagster expects a scheduler daemon only for its own default class, so
  the daemon no longer evaluates schedules and the UI reports nothing missing.
  The tick process is then the only thing that fires a schedule.

`schedules` behaves the same in every mode
([modes are rungs, not forks](principles.md#modes-are-rungs-not-forks)): the tick
process loads the code location from its own image and talks to storage, never to
the code server or the webserver. In `on-demand` it means a schedule fires on time
from zero with no instance started, and with `ondemand_daemon = "none"` schedules
work at all. One exception: a deployment on the queued run coordinator needs a
daemon to start the run the tick enqueues. There, in `on-demand` with the daemon
sidecar, the tick process finishes by waking the instance with the same request a
`wake_schedules` job makes, but only when a run is waiting: one the tick just
submitted, or one of that schedule's runs still queued (a retry after a failed
wake). A tick that skipped, or whose cron time already fired with nothing left
queued, does not wake the instance; with `ondemand_daemon = "none"` and a queued
coordinator nothing could start the run, and the module cannot see which
coordinator `dagster.yaml` names, so it tells the tick process there is no
daemon and the tick refuses to fire, failing loudly and naming the setting.

A non-empty `schedules` with a `dagster.yaml` that still names the default
scheduler would fire every tick twice, once by the daemon and once by the tick
process, deduplicated only by a race. The tick process refuses to run unless the
instance's scheduler is the kit's class, and fails loudly naming the setting.

`wake_schedules` stays, for wakes that serve no Dagster schedule.

#### Wakes behind IAP

With `iap_allowed_domain` set, IAP checks a request before Cloud Run does, and
IAP accepts a service account's OIDC token only when its audience is an OAuth
client ID; with Google's managed IAP client there is none to use. A service
account passes instead with an OAuth 2.0 **access token** carrying the `openid`
and `userinfo.email` scopes. Cloud Scheduler, though, attaches an access token
only to a `*.googleapis.com` host (it refuses any other URL), so it cannot send
one to the service itself. So with `iap_allowed_domain` set:

- the wake a tick process makes sends that access token, minted in the tick Job
  for its own identity;
- a `wake_schedules` Cloud Scheduler job no longer calls the service. It runs a
  small **wake Job** through the Cloud Run Admin API (a Google API, with an
  access token, as the schedule tick Jobs are run), and that Job makes the
  request: a `GET` of `/server_info` with an access token of its own identity,
  the same invoker account, with the `openid` and `userinfo.email` scopes. The
  Job runs the webserver image with an inline command that uses only Python's
  standard library and the metadata server, so it needs nothing from the kit.
  A non-2xx answer fails the Job's task, and the Job's own retries try again.
  The invoker account gets `roles/run.invoker` on that one Job (to run it) and
  IAP access on the service (to pass IAP), nothing more. The wake Job and that
  grant exist only with IAP on and `wake_schedules` set.

The Cloud Scheduler job's address and name do not change; an existing
deployment behind IAP sees an in-place update of its target and token, and one
without IAP sees no change at all
([state addresses are the compatibility surface](principles.md#state-addresses-are-the-compatibility-surface)).

An idle daemon polls run storage continuously (run queue, schedule and sensor
ticks). With request-priced storage such as an object-storage backend, a
permanently-up daemon generates a steady request bill, so object-storage instances
should run `on-demand` and be allowed to scale to zero between wakes.

#### Bucket event sensors (`bucket_sensors`)

Sensors in `on-demand` are evaluated only while the instance is up, so a sensor
that polls a bucket sees nothing until the next wake. A bucket sensor makes a
Cloud Storage bucket announce its own changes.

**A bucket sensor is declared once, in the consumer's Python, and nowhere else.**
The kit's `bucket_sensor(bucket=..., prefix=..., job=...)` decorator defines it
(see `deployment-kit.md`). At deploy time the kit's export command loads the code
location's definitions and writes every bucket sensor it finds to a
`bucket_sensors.auto.tfvars.json` file, which the same `tofu apply` that moves the
images then reads. Nobody writes or edits that file: adding a sensor to the code
and deploying creates its cloud resources, and removing it destroys them.

The module's input is the `bucket_sensors` variable that file fills: a map, keyed
by the Dagster sensor's name, of `{ bucket, bucket_project (default
project_id), object_name_prefix (optional), event_types (default
["OBJECT_FINALIZE"]), code_location (optional when there is exactly one) }`.
The key becomes part of resource names and of an env var name, so it must be 1–63
characters: a lowercase letter, then lowercase letters, digits or underscores; a
`code_location` that is not a `code_locations` key fails at plan time. For each
entry, with every resource keyed by the sensor name so entries are independent,
the module creates:

- a Pub/Sub topic, and a Cloud Storage notification from the bucket to it (with the
  publisher grant the Cloud Storage service agent of `bucket_project` needs);
- a **pull subscription**, the durable queue the sensor reads. Events wait here
  while the instance is down (up to Pub/Sub's 7-day maximum retention; the
  subscription never expires for inactivity). The service account the code
  server runs as (the primary service account, in every mode) gets
  `roles/pubsub.subscriber` on it, and the code server gets its full path in
  `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<UPPERCASED_KEY>`;
- in `on-demand` mode with the daemon sidecar only, a **wake**: a second, push
  subscription on the same topic that calls the webserver with an OIDC token from
  the wake invoker service account (the one `wake_schedules` uses, created when
  either feature needs it). Its message is not read; the request only brings the
  instance up, and Cloud Run's idle window keeps the daemon ticking long enough
  to evaluate the sensor. The request is a `POST` to
  `<path_prefix>/graphql?query=%7B__typename%7D` with **payload unwrapping**
  (no wrapper, no metadata headers). A wrapped push carries
  `Content-Type: application/json`, which every webserver route either rejects
  (405 or 400) or turns into a write; an unwrapped push carries no
  `Content-Type`, so the GraphQL endpoint reads the read-only query from the URL
  and answers 200. The wake keeps its messages only 10 minutes (the minimum),
  so a wake that is never acknowledged stops retrying instead of holding the
  instance up.

**Behind IAP the wake is a relay, not a push.** Pub/Sub push can attach only an
OIDC token, which IAP refuses from a service account (see "Wakes behind IAP"), so
with `iap_allowed_domain` set the push subscription is not created: it could
never succeed, and its refused deliveries would retry for its whole retention.
In its place the module creates, in `on-demand` mode with the daemon sidecar:

- one **Workflows workflow** per instance. It asks IAM Credentials for a
  short-lived access token of the wake invoker, with the `openid` and
  `userinfo.email` scopes, and sends one `GET` of `<path_prefix>/server_info`
  with it. Workflows attaches its own credentials only to `*.googleapis.com`
  hosts, hence the explicit token. Transient failures are retried a few times;
  a 401 or 403 fails the execution and is not retried;
- one **Eventarc trigger** per bucket sensor, on the topic that sensor already
  has, starting that workflow. The event is not read;
- the grants that needs and no others: the wake invoker, which the trigger and
  the workflow both run as, may start the workflow and may mint its own access
  tokens. It already has IAP access on the service. Workflows has no
  per-workflow IAM, so the first grant is `roles/workflows.invoker` on the
  project: the invoker may start any workflow there.

The workflow, the triggers and their grants exist only with IAP on and at least
one bucket sensor that wakes. Without IAP nothing here changes, and every
existing address is unchanged. Turning IAP on for a deployment that has bucket
sensors plans the push subscriptions' destruction and the relay's creation in
one apply; events are not lost in between, because the pull subscription holds
them and the next wake of any kind delivers them. Eventarc and Workflows must be
enabled in the project; the module does not enable APIs.

The sensor itself is an ordinary Dagster sensor in the consumer's code location:
it pulls from the subscription named in its environment variable, yields run
requests, and acknowledges what it handled. It never refers to waking, so the same
definition runs unchanged in every mode
([modes are rungs, not forks](principles.md#modes-are-rungs-not-forks)): in `split`
and `consolidated` the topic, notification and pull subscription are created and
the wake is not. With `ondemand_daemon = "none"` a non-empty `bucket_sensors` fails
at plan time, because nothing would evaluate the sensor.

The bucket is the consumer's and may be in another project; the module manages the
notification on it, never the bucket. The module itself still reads no Dagster
definitions: the kit's export does, and the generated file is the whole interface
between them, so every resource stays in Terraform state and a deploy remains one
`tofu apply`
([Terraform is the image mover](principles.md#terraform-is-the-image-mover--never-ignore-image-changes)).
A deploy that skips the export leaves the previous file in place, so sensors never
vanish by omission; the export fails, and the deploy with it, when the definitions
do not load.

Delivery is at least once. A run request's `run_key` is derived from the object's
name and generation, so a redelivered event launches no second run. A failed
evaluation acknowledges nothing and the events are redelivered.

### Cost documentation

The README states each mode's always-on floor and the break-even points between
modes in dollars with assumptions
([cost transparency](principles.md#cost-transparency-over-cost-marketing)).
Consolidated-mode default sizing targets ~1 vCPU total (greenfield starter), not
parity with a loaded split deployment. On-demand shares that sizing; its floor is
the Cloud SQL instance alone, or stored objects alone without Cloud SQL.

## Ingress postures (webserver)

Exactly one of three, selectable in any deployment mode:

1. **IAP** — public ingress gated by Google-managed IAP for a Workspace domain;
   optional custom domain mapping.
2. **Public** — unauthenticated `allUsers` invoker. Only when explicitly enabled;
   never a default.
3. **Private + proxy** — internal ingress; access via `roles/run.invoker` granted to
   a consumer-side proxying service. Webserver supports a URL `path_prefix` so a
   reverse proxy can mount the UI under a subpath.

## Code locations

`code_locations` is a map keyed by location name. Each entry configures its code
server image/resources, its run-worker Job, and its service account. Per entry:

- **`secret_grants`** — Secret Manager secret IDs the location's service accounts
  (code server + run worker) may access.
- **`bucket_grants`** — GCS buckets with a role per bucket (read / read-write).
- **HMAC keys** — optionally issue per-service-account HMAC keys (for S3-compatible
  access, e.g. DuckDB httpfs), exposed as outputs/secrets.

No consumer-domain variables exist at the top level
([generic over project-named](principles.md#generic-over-project-named)).

## Workspace coupling rule

The module addresses each code server through an environment variable named
`CODE_SERVER_HOST_<UPPERCASED_LOCATION_KEY>` consumed by the `workspace.yaml` baked
into consumer images, with the gRPC port fixed at 3030. This coupling is part of the
contract: the kit templates (`specs/deployment-kit.md`) generate matching
`workspace.yaml` entries from the same location keys, and the module README states
the rule. A mismatch fails loudly in docs/examples rather than silently in gRPC.

## Instance naming

`name_prefix` (default `"dagster"`) prefixes every project-unique name the module
creates — Cloud Run services, Worker Pool and Jobs, service account IDs, Secret
Manager secret IDs, and bucket names — so two instances can share one project. The
default reproduces the pre-`name_prefix` names exactly (including the unprefixed
`dbt-gcs-hmac-*` secret IDs), so existing deployments see no rename. It must be
6–20 characters (it is itself the primary service account ID): a lowercase
letter, then lowercase letters, digits or hyphens, not ending in a hyphen.
Run-worker Job names (`<name_prefix>-run-worker-<key>`) appear in the consumer's
`dagster.yaml`, so a non-default prefix must be reflected there.

## Run storage

Dagster's run, event-log and schedule storage is chosen by the `dagster.yaml` the
consumer bakes into their images; the module only supplies the infrastructure that
storage needs. Two shapes are supported, and the consumer may use either alone:

### Cloud SQL (set `cloud_sql_connection_name`)

Whether Cloud SQL is wired is decided at plan time from
`cloud_sql_connection_name != null`. A connection name from an instance created in
the same apply is unknown at plan, so `use_cloud_sql` (default null = infer) lets
the consumer state it explicitly; `true` without a connection name, or `false` with
one, fails at plan time.

The module targets a Cloud SQL Postgres instance the consumer provides and supports
two database-provisioning modes:

- **Managed (default, `manage_database` unset or `true`)** — the module creates the
  database and a SQL user in the instance via the Admin API and generates the
  password.
- **External (`manage_database = false`)** — the database and user are
  provisioned outside the module (e.g. a multi-tenant shared instance whose
  root creates isolated tenant databases and SQL-native users; API-created
  users carry `cloudsqlsuperuser`, which would pierce tenant isolation). The
  consumer passes `db_password` (sensitive) and the module only composes the
  connection URL and its Secret Manager plumbing.

In both modes the module owns the `<name_prefix>-db-password` /
`<name_prefix>-postgres-url` secrets, injects `DAGSTER_POSTGRES_URL` into every
component and run worker, grants `roles/cloudsql.client`, and provides the socket
(managed volume in single-container resources, Auth Proxy sidecar in the
consolidated Service); the `database_name` output falls back to `var.db_name` in
external mode.

When the instance lives in a **different project** than the deployment (the
shared-instance pattern), `roles/cloudsql.client` on the *instance's* project is
required for the primary SA **and every per-location run-worker SA** — the module
grants it only in its own project and cannot reach across. Missing run-worker
grants fail late and opaquely: runs stick in STARTING while the worker Job dies
on "socket: No such file or directory" (the underlying 403 is only visible in
the job's proxy logs).

### No SQL database (`cloud_sql_connection_name = null`, the default)

For storage backends that need no SQL database (for example ones that keep state in
object storage), so the whole instance costs nothing at rest. With no connection
name the module creates **nothing** Cloud SQL-related: no database or user, no
password, no `*-db-password` / `*-postgres-url` secrets or their IAM, no
`cloudsql.client` grants, no Cloud SQL volumes, no proxy sidecar (and no container
dependency on it), and no `DAGSTER_POSTGRES_URL` anywhere. `manage_database = true`
or a `db_password` without a connection name fails at plan time. The consumer's
images must then carry the storage backend's package and a `dagster.yaml` that
configures it.

The backend the kit supports is
[`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/), a
separate, public, experimental package on PyPI that keeps run, event-log and
schedule state in one bucket (the [state bucket](#state-bucket-state_bucket)).
The kit ships a `dagster.yaml` template for it beside the Cloud SQL one
([deployment-kit.md](deployment-kit.md#dagsteryaml-templates)). The README
names the package version and the Dagster range each module release is tested
with (`dagster-gcs-storage` 0.1.0, Dagster 1.13.31 to 1.13.33, the range that
package admits), points to the package's own statement of its status and
limits, and compares the module's state-bucket grant with the bucket
permissions the package says it needs. Any other backend that keeps its state
in the state bucket works the same way; the module does not depend on the
package.

### State bucket (`state_bucket`)

Optional, usable with or without Cloud SQL. `state_bucket = { name, create,
prefix }`:

- `create = false` (default): `name` is an existing bucket the consumer owns.
- `create = true`: the module creates a private bucket (`name`, defaulting to
  `<name_prefix>-state-<project_id>`) with uniform bucket-level access, public
  access prevention enforced, `force_destroy = false`, and **no** lifecycle
  delete rule — it holds run history.

Either way the primary SA and every run-worker SA get `roles/storage.objectUser` on
it, and every container and the run-worker Job receive `DAGSTER_STATE_BUCKET`
(plus `DAGSTER_STATE_PREFIX` when `prefix` is set). The logs bucket is never reused
for state: it carries a 30-day delete rule. Both buckets the module can create
(logs and state) have uniform bucket-level access and public access prevention
enforced.

## Images

Image variables are ordinary, fully-managed inputs — no `lifecycle ignore_changes`
on image fields, because consumers deploy releases *through* Terraform with image
variables derived from the release tag
([Terraform is the image mover](principles.md#terraform-is-the-image-mover--never-ignore-image-changes)).
The README warns that any plan/apply must supply current image versions; stale local
pins would roll back deployed images.

Each image input is carried by more than one resource: `webserver_image` by the
webserver container (the consolidated service in single-instance modes) and, behind
IAP with `wake_schedules`, the wake Job; `daemon_image` by the daemon container;
each code location's image by its code server, its run-worker Job and, with
`schedules`, its schedule tick Job (which also sets `DAGSTER_CURRENT_IMAGE` to it).
A consumer that rolls images outside Terraform (a deploy workflow) must move every
one of them, or the next plan moves the rest. So every Cloud Run Job that runs an image
input carries labels a caller can select it by, with no list of names:
`dagster-deployment` (the instance's `name_prefix`, which is unique per instance in a
project, so two instances never select each other's jobs), `dagster-image`
(`webserver` or `code-server`) and, on code-server jobs, `dagster-code-location` (the
`code_locations` key). The same Jobs are also in an output, for per-job grants.

### Images a deploy workflow moves (`images_from = "live"`)

Some consumers move images with a deploy workflow instead of an apply. For them
`images_from` (default `"inputs"`, today's behaviour, unchanged) can be set to
`"live"`. Then any image input left `null` is read at plan time from what the
instance is running: the webserver, daemon and each code server from their
containers, and each Job from its own template. An image input that is given is
used as given, to bootstrap before anything runs or to pin by hand. So a plan
after a roll shows no image change, with no `ignore_changes` anywhere
([Terraform is the image mover](principles.md#terraform-is-the-image-mover--never-ignore-image-changes)
still holds: Terraform remains the only writer of everything but the image
references, and never ignores them; it reads them).

Two things fail at plan time rather than plan something wrong: a `null` image
with nothing running to read it from (the message says to give the images once,
to bootstrap), and resources that should carry the same image running different
ones (a deploy stopped halfway; the message names them). With `"inputs"`, a
`null` image fails validation as it does today.

## Deploy identity (`deploy_identity`)

Off by default (`null`). Set, it creates what a GitHub Actions workflow needs to
build and roll this instance's images with no key: `{ repository
("owner/name"), branches (list of branch names), workflow (path of the calling
workflow file), image_repository (an Artifact Registry repository id), verify
(default false) }`.

- A Workload Identity Federation pool and provider that admit only tokens from
  that repository, on those branches, running that workflow file. The condition
  is written against the claims GitHub puts in a token for a workflow that calls
  the reusable one in this repo.
- A deploy service account that those tokens, and nothing else, may act as.
- Its grants, each on one resource and never project-wide: write on the image
  repository; update on the instance's service or services and, in `split`,
  on the daemon's worker pool; update on each Job
  in `cloud_run_jobs_by_image`; act-as on the identities those run as, which
  Cloud Run requires to deploy a revision.
- One project-level custom role holding only `run.jobs.list`, so the workflow
  can find the Jobs by label. Listing is the one thing that cannot be granted
  per Job.
- With `verify = true` and IAP on, IAP access on the service, so the workflow
  can ask the new revision a read-only GraphQL question after the roll.

It holds no grant to apply Terraform, to read or change a secret, or on another
instance, and the workflow changes nothing but the image references. The role
that allows an image update (`roles/run.developer`, on each resource) allows
more on those resources than the workflow uses, and code it deploys runs as the
instance's own accounts; the README states both plainly. Outputs: the provider's full name
and the account's email, the two values the calling workflow needs.
`deploy_identity` implies nothing about `images_from`; a consumer that sets one
almost always sets the other, and the README says so.

## Outputs

- Webserver URL (whichever service carries ingress in the active mode)
- Cloud SQL instance connection name
- State bucket name (null when `state_bucket` is unset)
- Per-location service account emails
- Per-location run-worker Job names (for `dagster.yaml` run-launcher config)
- The Cloud Run Jobs that run each image input (`cloud_run_jobs_by_image`), for
  out-of-band image rolls
- The deploy identity's provider name and service account email (null when
  `deploy_identity` is unset)
- The images each resource is planned with and whether each was given or read
  live (`images`)
- HMAC key references where issued
- Bucket sensor topics and pull subscriptions, by sensor name

## Principles

**Inherited** — from [principles.md](principles.md), these bite hardest here:

- [State addresses are the compatibility surface](principles.md#state-addresses-are-the-compatibility-surface)
  — mode gating uses `count`/`for_each` such that origin deployments adopt without churn.
- [Modes are rungs, not forks](principles.md#modes-are-rungs-not-forks) — one
  interface; mode-incompatible input fails fast at plan time.
- [Cost transparency over cost marketing](principles.md#cost-transparency-over-cost-marketing)
  — defaults size for the starter; break-evens documented.
