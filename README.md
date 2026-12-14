# terraform-google-dagster-cloud-run

A Terraform/OpenTofu module that deploys open-source
[Dagster](https://dagster.io) on Google Cloud Run: no GKE cluster, no VMs.
In its `on-demand` mode with no SQL database, nothing runs between uses. A
visit to the UI, a schedule's time or a file landing in a bucket starts it,
and it scales back to zero about 15 minutes later. Each run executes in its
own Cloud Run Job.

**What it costs at rest: storage only, usually under $1 a month** for that
setup. There is no instance, database or load balancer to pay for. What
remains is Dagster's state and logs in two buckets (a few megabytes), your
images in Artifact Registry (about $0.10 per GB a month beyond the first
0.5 GB) and Cloud Scheduler jobs beyond the three free per billing account
($0.10 each a month). A wake of the default instance costs about $0.022.
These are list prices before any free tier; the always-on modes and Cloud SQL
cost more ([Deployment modes](#deployment-modes),
[Bucket sensors](#bucket-sensors) for the arithmetic).

## Start here

**[`examples/complete`](examples/complete/)** **(unreleased)** is a whole
repository to copy: scale to zero, state in a bucket with no database,
Google sign-in (IAP) on your own hostname, one schedule fired by Cloud
Scheduler, one bucket sensor, and deploy on merge through this repository's
workflow. Its README walks from an empty project to a run launched by a file
you drop in a bucket. It is on `main`, not in `v0.6.0`, the release its
module source and workflows pin.

For the same instance without sign-in or deploy on merge, the
[quick start](#quick-start-scale-to-zero-no-sql-database) below is shorter,
and newcomers have followed it to a working deployment.
[Tearing it down](#tearing-it-down) removes either.

### How the cost at rest stays this low, and what it costs you

Four things keep nothing running between uses:

- **Scale to zero.** `on-demand` puts the webserver, daemon and code server
  in one Cloud Run service with no minimum instance. Each run executes in its
  own Cloud Run Job and keeps going after the service scales down.
- **No database.** Dagster's runs, event log and schedule state live in a
  bucket through `dagster-gcs-storage`, so there is no Cloud SQL instance to
  pay for by the hour.
- **Schedule automation.** Schedules stay fully Dagster-native: you declare
  an ordinary Dagster schedule, and its history, next tick and UI toggle work
  as usual. Each one is synced to a GCP-native Cloud Scheduler job, which
  fires it through a short tick Job with the instance at zero and wakes the
  instance only when the tick queues a run.
- **Sensor automation.** A Dagster-native sensor is evaluated by the Dagster
  daemon, and with no full-time daemon it runs only while the instance happens
  to be up. So the kit provides GCP-native bucket sensors instead: the bucket
  announces each file through Pub/Sub, and that wakes the instance (behind
  IAP, through an Eventarc trigger and a small workflow). The wake brings up
  the daemon sidecar for Cloud Run's idle window, and the daemon evaluates the
  sensor, which pulls the file's event from its subscription and launches the
  run. The daemon has to be part of the instance, but it never has to run
  around the clock.

The tradeoffs:

- **Dagster-native sensors need an always-on daemon.** A Dagster-native
  sensor (a custom `@sensor`, asset, multi-asset, run status or run failure
  sensors, automation conditions), and backfills, advance only while someone
  has the UI open or a wake keeps the instance up (Cloud Run's idle window,
  about 15 minutes). For them to work as designed, run an always-on mode
  ([Deployment modes](#deployment-modes)). A queued run waits for the next
  wake.
- **Cold start.** A woken instance takes a minute or two before it serves
  or starts a run. In the walk-throughs, a dropped file's run finished about
  50 seconds after the upload.
- **A busy bucket defeats it.** Every event restarts the idle window, so a
  bucket written to more often than about every 15 minutes keeps the
  instance up all day. That costs about what an always-on instance does.
- **The storage backend is experimental.** It suits hundreds to a few
  thousand runs. It has no concurrency pools and no dynamic partitions, and
  a hard kill can lose a couple of seconds of log events
  ([Running without Cloud SQL](#running-without-cloud-sql)).
- **A missed schedule tick is gone.** A tick that fails past the schedule's
  next cron time is not run late. Dagster fires only the latest missed time.

**Automation types in `on-demand`.** All of these assume the daemon sidecar
(`ondemand_daemon = "sidecar"`, the default). With `ondemand_daemon = "none"`
nothing evaluates a sensor, and a plan with bucket sensors fails; schedules
still fire, with Dagster's default run coordinator.

| Type | Fires with the instance at zero? | Status |
| --- | --- | --- |
| GCP-native bucket sensor (the kit's `bucket_sensor`), `OBJECT_FINALIZE` (new or overwritten object, the default) | Yes: the bucket's notification wakes the instance | Proven on real deployments, without IAP and behind IAP |
| GCP-native bucket sensor, `OBJECT_METADATA_UPDATE`, `OBJECT_DELETE`, `OBJECT_ARCHIVE` | Yes, by the same notification | Covered by the kit's unit tests and the module's mocked tests; not tested on a real deployment |
| Dagster-native schedule, fired through Cloud Scheduler | Yes | Proven on real deployments |
| Dagster-native sensors: a custom `@sensor`, asset and multi-asset sensors, run status and run failure sensors, automation conditions | No: evaluated only while the instance is up | Not tested with this module or the bucket storage backend |
| Sensors that add dynamic partitions | n/a | Not supported by the bucket storage backend |

**Pieces without this module:** the no-database storage backend is its own
package on PyPI,
[`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/). The
Cloud Scheduler schedules and the bucket sensor are two files in
[`kit/`](kit/) (`cloud_scheduler.py`, `bucket_sensor.py`), not yet offered as
packages of their own.

> **Status: pre-1.0.** Extracted from two production deployments. Interfaces
> may change between minor versions until `v1.0.0`.
>
> **Which version this README describes.** The README is versioned with the
> module: the copy at a
> [release tag](https://github.com/JarvusInnovations/terraform-google-dagster-cloud-run/tags)
> describes that release, and the copy on `main` or another branch may
> describe changes released after it, marked **(unreleased)**. Read the README
> at the tag you pin:
> `https://github.com/JarvusInnovations/terraform-google-dagster-cloud-run/blob/<tag>/README.md`.
> The examples below pin `v0.6.0`. How to pin a version, with Terraform or
> OpenTofu: [Module source and versions](#module-source-and-versions).

Below: what the module deploys, the quick start, then the reference for its
inputs and for running, deploying and removing it.

## What it deploys

| Component | Cloud Run shape |
| --- | --- |
| Dagster webserver (UI) | Service (IAP-gated, public, or private + proxy) |
| Dagster daemon | Worker Pool (singleton) |
| Code server(s) | Service per code location (internal gRPC, port 3030) |
| Run workers | Job per code location, launched per-run by [`dagster-contrib-gcp`](https://github.com/dagster-io/community-integrations/tree/main/libraries/dagster-contrib-gcp)'s `CloudRunRunLauncher` |
| Run/event storage | Either Cloud SQL Postgres or no SQL database at all (see [Running without Cloud SQL](#running-without-cloud-sql)). For Cloud SQL the *instance* is yours to provide (`cloud_sql_connection_name`); **by default the module provisions the database + user inside it**. Set `manage_database = false` + `db_password` when the database + user are provisioned externally too (e.g. a multi-tenant shared instance) |

The module also creates per-code-location service accounts, granted per
resource where Google Cloud allows it (the grants it has to make on the whole
project are listed in [Project-wide grants](#project-wide-grants)), Secret
Manager plumbing for the Postgres URL (with Cloud SQL), a compute-logs bucket,
and optionally a state bucket for object-storage run storage, Cloud Scheduler
wake-ups for `on-demand` mode, and per-run-worker GCS HMAC keys for
DuckDB/dbt-duckdb `gs://` writes.

## Quick start: scale to zero, no SQL database

The `on-demand` topology (one Cloud Run service that scales to zero), no SQL
database, one Dagster schedule fired by Cloud Scheduler and one bucket
sensor, with the UI private (no sign-in) and images moved by `tofu apply`. The files come from
[`examples/ondemand-no-sql/`](examples/ondemand-no-sql/); this section is the
whole walk-through. For Google sign-in, your own hostname and deploy on
merge, follow [`examples/complete`](examples/complete/) instead.

With no SQL database, Dagster keeps its run, event-log and schedule state in
the state bucket through
[`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/), a
separate, public and **experimental** storage backend. It suits low-volume
pipelines; read its
[status and limits](https://github.com/JarvusInnovations/dagster-gcs-storage#status-and-limits)
before you rely on it, and see [Running without Cloud SQL](#running-without-cloud-sql)
for the versions this module is tested with. For a database-backed
deployment that also scales to zero, use
[`examples/consolidated-starter`](examples/consolidated-starter/) with
`-var deployment_mode=on-demand` (the Cloud SQL instance still costs money
at rest).

### 1. Prerequisites

- A Google Cloud project with billing enabled.
- An identity to run `tofu apply` that may create service accounts, IAM
  grants (some on the project, see [Project-wide grants](#project-wide-grants)),
  a custom role (`iam.roles.create`), Cloud Run services and Jobs, buckets,
  Pub/Sub topics and subscriptions, Cloud Scheduler jobs and the sensor
  bucket's notification, and act as the service accounts it creates
  (`iam.serviceAccounts.actAs`). Owner of a sandbox project covers all of it.
- `gcloud`, logged in as that identity (`gcloud auth login`, and
  `gcloud auth application-default login` for the Google provider), or
  without a user login, as below.
- `docker`, [`uv`](https://docs.astral.sh/uv/), `git`, and OpenTofu or
  Terraform ≥ 1.6.
- An Artifact Registry Docker repository in your region (below).

**No `gcloud` user login?** Every `gcloud` command that calls a Google Cloud
API in this walk-through and in [Tearing it down](#tearing-it-down) also runs
with an access token read from a file: the global flag
`--access-token-file=<file>`, or the environment variable
`CLOUDSDK_AUTH_ACCESS_TOKEN_FILE` (the `auth/access_token_file` property),
either of which replaces the active account's credentials. Make the file from
your Application Default Credentials (any identity that may do the steps),
and delete it when you are done:

```sh
export CLOUDSDK_AUTH_ACCESS_TOKEN_FILE=$(mktemp)   # a new file only you can read
gcloud auth application-default print-access-token > "$CLOUDSDK_AUTH_ACCESS_TOKEN_FILE"
# ... the steps ...
rm "$CLOUDSDK_AUTH_ACCESS_TOKEN_FILE" && unset CLOUDSDK_AUTH_ACCESS_TOKEN_FILE
```

The token expires after about an hour: write the file again when commands
start failing to authenticate. It must be a real file: a process
substitution (`<(...)`) is a pipe that can be read only once, and gcloud
has been seen to fail with one. Docker's push (step 5) and the UI (step 8)
have their own ways without a user login.

Then set these once, in the shell you run every later step in (`AR_REPO` is
any name you choose), and create the repository:

```sh
export PROJECT=<project> REGION=<region> AR_REPO=dagster
gcloud artifacts repositories create "$AR_REPO" --repository-format=docker \
  --location="$REGION" --project="$PROJECT"
gcloud auth configure-docker "$REGION-docker.pkg.dev"   # with a gcloud user login only
```

`gcloud auth configure-docker` makes Docker ask `gcloud` for credentials,
which works only with a `gcloud` user login. Without one, skip it and log
Docker in with a token at the push (step 5).

The sensor's bucket is not a prerequisite: the example's `main.tf` creates it
(step 7).

### 2. Enable the APIs

The module enables no APIs. For this setup, exactly these:

| API | Needed for |
| --- | --- |
| `run.googleapis.com` | the service, the run-worker Job and the tick Job |
| `iam.googleapis.com` | the service accounts and the schedule-toggle custom role |
| `cloudresourcemanager.googleapis.com` | the project-level grants (Terraform reads and edits the project's IAM policy through it) |
| `artifactregistry.googleapis.com` | your images |
| `storage.googleapis.com` | the logs and state buckets, and the sensor bucket's notification |
| `cloudscheduler.googleapis.com` | the schedule's Cloud Scheduler job |
| `pubsub.googleapis.com` | the sensor's topic and subscriptions |

```sh
gcloud services enable run.googleapis.com iam.googleapis.com \
  cloudresourcemanager.googleapis.com artifactregistry.googleapis.com \
  storage.googleapis.com cloudscheduler.googleapis.com pubsub.googleapis.com \
  --project "$PROJECT"
```

Not needed here: `sqladmin` (no Cloud SQL); `secretmanager` (only with Cloud
SQL, `secret_grants`, `run_worker_secret_env` or `enable_dbt_hmac_keys`);
`eventarc` and `workflows` (only behind IAP with bucket sensors); `sts` (only
with `deploy_identity`). `iamcredentials.googleapis.com` is needed behind IAP
with bucket sensors, with `deploy_identity`, and for one option of step 8:
an ID token minted by impersonating a service account
(`--impersonate-service-account`), which also needs
`roles/iam.serviceAccountTokenCreator` on that account (Owner does not
include it). The checks in step 9 also read Cloud Logging and Cloud
Monitoring (`logging.googleapis.com`, `monitoring.googleapis.com`), which a
new project has enabled by default.

### 3. Lay out your project

```sh
git clone --depth 1 --branch v0.6.0 \
  https://github.com/JarvusInnovations/terraform-google-dagster-cloud-run.git
REPO=$PWD/terraform-google-dagster-cloud-run   # the kit and the example, at the tag you pin
uv init --bare --python 3.12 my-pipeline && cd my-pipeline   # or your own project
uv add "dagster-gcs-storage==0.1.0" dagster dagster-webserver dagster-gcp \
  dagster-contrib-gcp google-cloud-pubsub google-cloud-scheduler

cp -r "$REPO/examples/ondemand-no-sql/my_pipeline" .   # or your own package
cp "$REPO/kit/Containerfile" "$REPO/kit/cloud_scheduler.py" "$REPO/kit/bucket_sensor.py" .
mkdir -p deploy tf
cp "$REPO/kit/dagster-bucket-state.yaml.tmpl" deploy/dagster.yaml
cp "$REPO/kit/workspace.yaml.tmpl" deploy/workspace.yaml
cp "$REPO/examples/ondemand-no-sql/"{main.tf,variables.tf,terraform.tfvars.example} tf/
printf '.venv/\n.git/\ntf/\n' > .dockerignore
```

Each package is needed: `dagster-gcs-storage` keeps Dagster's state in the
state bucket (the kit's bucket-state `dagster.yaml` names it), and it
limits Dagster to the releases it supports (1.13.31 to 1.13.33 for 0.1.0),
so `uv` picks a Dagster in that range; `dagster` and `dagster-webserver` run
the instance; `dagster-gcp` provides the compute-log manager the kit's
`dagster.yaml` names; **`dagster-contrib-gcp` is required even though your
code never imports it**, because the kit's `dagster.yaml` names its
`CloudRunRunLauncher`, and every process that loads the instance fails
without it; `google-cloud-pubsub` is for `bucket_sensor.py` and
`google-cloud-scheduler` for `cloud_scheduler.py`. The backend is pinned to
the version this README was tested with; `uv.lock` then pins it in your
images too. `--python 3.12` matches the kit's base image (and the backend's
supported Python); a project that requires a newer Python fails the image
build's `uv sync`.

Then:

- In `tf/main.tf`, replace `source = "../.."` with the module source
  ([Module source and versions](#module-source-and-versions)): for OpenTofu
  `source = "github.com/JarvusInnovations/terraform-google-dagster-cloud-run?ref=v0.6.0"`,
  for Terraform `source = "JarvusInnovations/dagster-cloud-run/google"` with
  `version = "~> 0.6"`.
- In `my_pipeline/definitions.py`, set `LANDING_BUCKET` to the bucket the
  sensor watches: a new, globally unique name (`tf/main.tf` creates it), or a
  bucket that exists (then set `create_sensor_buckets = false` in step 7).
  The name is typed only here; the plan fails while it is still the
  placeholder `my-landing-bucket`.

### 4. Edit `deploy/dagster.yaml`

1. **Storage: nothing to edit.** The `storage:` block names
   `dagster-gcs-storage` and reads the bucket and prefix from
   `DAGSTER_STATE_BUCKET` and `DAGSTER_STATE_PREFIX`, which the module sets
   from `state_bucket` (the example sets `prefix = "dagster"`; without a
   prefix, delete the template's two `prefix` lines, see the template's
   comment).
2. **The scheduler switch.** Uncomment the `scheduler:` block, so the tick
   Job fires schedules and Dagster expects no scheduler daemon.
3. **If `name_prefix` is not `dagster`**, change two lines to match it:
   the run launcher's `pipeline: dagster-run-worker-pipeline` becomes
   `pipeline: <name_prefix>-run-worker-pipeline`, and the scheduler's
   `name_prefix: dagster` becomes `name_prefix: <name_prefix>`.

Keep the run launcher, the queued run coordinator and the compute-log blocks.
`deploy/workspace.yaml` needs no edit for the location key `pipeline`.

### 5. Build and push the images

```sh
export REGISTRY=$REGION-docker.pkg.dev/$PROJECT/$AR_REPO
export TAG=$(date +%Y%m%d-%H%M%S)   # new on every build

docker build -f Containerfile --target webserver   -t "$REGISTRY/dagster-webserver:$TAG" .
docker build -f Containerfile --target daemon      -t "$REGISTRY/dagster-daemon:$TAG" .
docker build -f Containerfile --target code-server -t "$REGISTRY/dagster-code-server:$TAG" \
  --build-arg DAGSTER_MODULE_NAME=my_pipeline.definitions .
```

Give every build a new tag. With a tag that never changes, a rebuilt image is
pushed under the old tag, `terraform.tfvars` still names the same string, and
`tofu apply` sees no change: Cloud Run keeps running the image it resolved
before. A commit hash works as well if `my-pipeline` is its own git repository
and you commit before each build, but `git rev-parse` in a directory that is
not (`uv init --bare` creates no repository) silently returns the commit of
any repository around it, which does not change when your code does.

**Check the images before you push them.** A Cloud Run revision that fails
at start costs a slow failed apply; the same failure shows locally in
seconds. These are the checks this repository's CI runs on the kit. The
state bucket is a local storage emulator,
[fake-gcs-server](https://github.com/fsouza/fake-gcs-server) (the one
`dagster-gcs-storage`'s own tests use), because the code server reads its
storage at start and gives up after two minutes without it. Your
Application Default Credentials only let the other Google clients be built;
nothing reaches Google Cloud:

```sh
docker network create dagster-check
docker run -d --name check-gcs --network dagster-check -p 127.0.0.1:4443:4443 \
  fsouza/fake-gcs-server:1.56.1 -scheme http -backend memory -port 4443 -public-host check-gcs:4443
sleep 3
curl -s -X POST -H 'Content-Type: application/json' "http://127.0.0.1:4443/storage/v1/b?project=check" -d '{"name":"check"}'

check_env=(-v "$HOME/.config/gcloud/application_default_credentials.json:/adc.json:ro"
  -e GOOGLE_APPLICATION_CREDENTIALS=/adc.json -e STORAGE_EMULATOR_HOST=http://check-gcs:4443
  -e GCP_PROJECT_ID=$PROJECT -e GCP_REGION=$REGION -e DAGSTER_LOGS_BUCKET=check
  -e DAGSTER_STATE_BUCKET=check -e DAGSTER_STATE_PREFIX=dagster -e CODE_SERVER_HOST_PIPELINE=localhost)

# 1. Every target loads the instance (catches a class dagster.yaml names that the image cannot import).
for image in webserver daemon code-server; do
  docker run --rm --network dagster-check "${check_env[@]}" "$REGISTRY/dagster-$image:$TAG" \
    dagster instance info >/dev/null && echo "$image: ok"
done

# 2. Each target starts with the command the module gives it (catches a workspace.yaml it cannot find).
docker run -d --name check-code-server --network dagster-check "${check_env[@]}" "$REGISTRY/dagster-code-server:$TAG" \
  dagster api grpc --host 0.0.0.0 --port 3030 --module-name my_pipeline.definitions
docker run -d --name check-webserver --network container:check-code-server "${check_env[@]}" \
  "$REGISTRY/dagster-webserver:$TAG" dagster-webserver --host 0.0.0.0 --port 3000
docker run -d --name check-daemon --network container:check-code-server "${check_env[@]}" \
  "$REGISTRY/dagster-daemon:$TAG" dagster-daemon run
sleep 30
docker exec check-code-server dagster api grpc-health-check --port 3030
docker exec check-webserver python -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:3000/server_info').read())"
docker ps --filter name=check-daemon --format '{{.Names}} {{.Status}}'   # still Up
docker logs check-daemon 2>&1 | tail -20
curl -s "http://127.0.0.1:4443/storage/v1/b/check/o?prefix=dagster/" | grep -o '"name":"[^"]*"'   # Dagster's state, in the bucket
docker rm -f check-code-server check-webserver check-daemon check-gcs && docker network rm dagster-check
```

The bucket sensor's tick logs an error here (no Pub/Sub subscription is
set outside Cloud Run); that is expected.

Without a `gcloud` user login (you skipped `configure-docker` in step 1),
first log Docker in with an access token (any identity that may write to the
repository; this one is from your Application Default Credentials):

```sh
gcloud auth application-default print-access-token \
  | docker login -u oauth2accesstoken --password-stdin "https://$REGION-docker.pkg.dev"
```

If `configure-docker` was run on this machine before, it left a `credHelpers`
entry for that host in `~/.docker/config.json`, Docker keeps using the helper,
and the push fails with "error getting credentials"; remove the entry, or run
the login and push with a separate `DOCKER_CONFIG` directory. Then push:

```sh
for image in webserver daemon code-server; do docker push "$REGISTRY/dagster-$image:$TAG"; done
```

### 6. Export the schedule and the sensor

From the code-server image you just built, into `tf/`:

```sh
cd tf
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster \
  "$REGISTRY/dagster-code-server:$TAG" \
  python -m bucket_sensor export --module my_pipeline.definitions \
  --code-location pipeline --out /out/bucket_sensors.auto.tfvars.json
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster \
  "$REGISTRY/dagster-code-server:$TAG" \
  python -m cloud_scheduler export --module my_pipeline.definitions \
  --code-location pipeline --out /out/schedules.auto.tfvars.json
```

This writes `bucket_sensors.auto.tfvars.json` and `schedules.auto.tfvars.json`,
which `tofu` loads on its own. They are generated: re-run the export after
changing a sensor or schedule, never edit them.

### 7. Apply

```sh
cp terraform.tfvars.example terraform.tfvars   # then set every value in it
tofu init
tofu plan -concise -out=tfplan
tofu apply tfplan
```

`terraform.tfvars` takes the project, region, `name_prefix` (default
`dagster`) and the three images (`$REGISTRY/dagster-<target>:$TAG`). The
project, region and images have no default, so one you forget fails the plan
instead of deploying a placeholder. Optional: `create_sensor_buckets = false`
when the sensor's bucket exists already, and `labels` for every resource that
takes them.

The plan should end `Plan: 32 to add, 0 to change, 0 to destroy.` for the
example as shipped (one schedule, one sensor and its bucket): 31 with
`create_sensor_buckets = false`, and more for each further sensor, schedule
cron or `wake_schedules` entry. Only the apply needs the sensor's bucket to
exist; the plan reads nothing from it. The apply creates the sensor's bucket,
one Cloud Run service named `<name_prefix>`, the run-worker Job
`<name_prefix>-run-worker-pipeline`, the tick Job `<name_prefix>-tick-pipeline`
and its Cloud Scheduler job, the sensor's topic, notification and
subscriptions, the logs and state buckets, the service accounts and their
grants.

### 8. Open the UI

The service is private: no IAP, no public access. With `gcloud` logged in as
an identity that may invoke it, proxy it to `http://127.0.0.1:8080` and open
that in a browser. The service's name is your `name_prefix` (`dagster` by
default). Owner may invoke it; any other identity needs `roles/run.invoker`
on the service, which an Owner grants with the first command:

```sh
gcloud run services add-iam-policy-binding <name_prefix> --region="$REGION" --project="$PROJECT" \
  --member=user:<you@example.com> --role=roles/run.invoker
gcloud run services proxy <name_prefix> --region="$REGION" --project="$PROJECT"
```

Without a `gcloud` user login on your machine, a **browser** reaches the UI
only two ways: through Cloud Shell, or by turning on IAP. The ID-token route
in between is for scripts (`curl`, a health check), not for a browser:

- Run the same proxy command in [Cloud Shell](https://shell.cloud.google.com),
  which is already logged in as you, and open port 8080 with its Web Preview.
- Or talk to the service directly, without the proxy, with an **ID token**
  (not an access token) of any identity that holds `roles/run.invoker` on the
  service (`run.routes.invoke`; Owner has it), sent as
  `Authorization: Bearer <ID token>` (a service account's with the service
  URL as its audience).
  `/server_info` answers with the Dagster version once the instance is up (the
  first request wakes it, so allow a cold start), and `/graphql` is Dagster's
  GraphQL API, which is what the UI uses:

  ```sh
  URL=$(tofu output -raw webserver_url)
  TOKEN=$(gcloud auth print-identity-token)   # a user login; for a service account add
                                              # --impersonate-service-account=<email> --audiences="$URL"
                                              # (needs iamcredentials.googleapis.com, and
                                              # roles/iam.serviceAccountTokenCreator on it)
  curl -H "Authorization: Bearer $TOKEN" "$URL/server_info"
  curl -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$URL/graphql" \
    -d '{"query":"{ workspaceOrError { ... on Workspace { locationEntries { name loadStatus } } } }"}'
  ```

  On Google Cloud compute (a VM, Cloud Run, Cloud Build) the metadata server
  issues the ID token for the attached service account:
  `curl -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience=$URL"`.
  With no `gcloud` user login but Application Default Credentials of a user
  (`gcloud auth application-default login`), refreshing them returns an ID
  token as well (its audience is the ADC's OAuth client, not the service
  URL). Cloud Run accepted such a token in a walk-through of this quick
  start, but we found no Google documentation that promises it; prefer the
  options above where you can:
  `TOKEN=$(uv run --quiet --no-project --with 'google-auth[requests]' python -c 'import google.auth, google.auth.transport.requests as r; c, _ = google.auth.default(); c.refresh(r.Request()); print(c.id_token)')`.
  With a `path_prefix`, put it before `/server_info` and `/graphql`. Every
  such request wakes an `on-demand` instance and restarts its idle window
  (about 15 minutes), so a script that polls it keeps the instance up.
- Or set `iap_allowed_domain` (and `project_number`) and sign in with a
  Google account in the browser; see [Ingress postures](#ingress-postures).

### 9. Try it

Copy a file under `incoming/` in the sensor's bucket with the instance scaled
to zero (`gcloud storage cp <file> gs://<bucket>/incoming/`). The bucket's
notification wakes the instance, the `landing_files` tick shows in the UI and
one run of `ingest_file` launches. `nightly_report` fires at 6:00 New York
time without waking anything until it queues its run. To fire it now, run its
Cloud Scheduler job by hand
(`gcloud scheduler jobs run <job> --location="$REGION" --project="$PROJECT"`;
`tofu output schedule_scheduler_job_names` names it). A schedule that has
never ticked starts at its latest due cron time, so on a fresh deployment the
first forced run launches one run, for the most recent 6:00. Forced between
midnight and 6:00 New York time, that is the previous day's 6:00, so the UI
shows a tick dated yesterday. A second forced run before the next 6:00
launches nothing, which is not a failure (see
[Schedules on Cloud Scheduler](#schedules-on-cloud-scheduler)).

> **Check it without the UI.** Each of these reads with an access token, so
> they work without a user login (step 1); `<name_prefix>` is `dagster` by
> default.
>
> - **Wait for zero.** Cloud Run starts an instance of each new revision
>   before it sends traffic to it, so an apply that changes the service
>   leaves an instance up, and it keeps an idle instance for up to 15 minutes
>   after its last request. That window is Cloud Run's own: neither Cloud Run
>   nor the module has a setting for it (the module sets only the minimum of
>   0 instances in `on-demand`). Any request restarts it: a UI page, a
>   GraphQL or `/server_info` call, a wake. So wait about 15 minutes after
>   your last request, and do not poll the service meanwhile.
> - **Is it at zero?** When Cloud Run stops the instance, the daemon logs
>   `Received interrupt, shutting down daemon threads...` and the code
>   server `Code server was interrupted`. The instance is at zero when that
>   line is newer than your last request; in a walk-through of this quick
>   start it came 15 minutes after the last request, each time.
> - **Did the file or the schedule do its work?** The tick Job has an
>   execution (schedules only), the service logged the wake request, the
>   run-worker Job has an execution, and the run logged its line
>   (`ingesting gs://…` for the file, `nightly report` for the schedule).
>
> ```sh
> # At zero: the daemon's shutdown line, and the service's last requests
> gcloud logging read --project="$PROJECT" --freshness=1h --limit=1 --format='value(timestamp)' \
>   'resource.type="cloud_run_revision" AND resource.labels.service_name="<name_prefix>" AND "Received interrupt, shutting down daemon threads"'
> gcloud logging read --project="$PROJECT" --freshness=1h --limit=5 \
>   --format='value(timestamp,httpRequest.requestMethod,httpRequest.requestUrl,httpRequest.status)' \
>   'resource.type="cloud_run_revision" AND resource.labels.service_name="<name_prefix>" AND log_id("run.googleapis.com/requests")'
> # The shutdown line through the REST API
> TOKEN=$(gcloud auth application-default print-access-token)
> curl -s -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
>   https://logging.googleapis.com/v2/entries:list -d '{"resourceNames":["projects/'"$PROJECT"'"],
>   "orderBy":"timestamp desc","pageSize":1,"filter":"resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"<name_prefix>\" AND \"Received interrupt, shutting down daemon threads\""}'
>
> # Executions of the run-worker Job, then of the tick Job
> gcloud run jobs executions list --job=<name_prefix>-run-worker-pipeline --region="$REGION" --project="$PROJECT"
> gcloud run jobs executions list --job=<name_prefix>-tick-pipeline --region="$REGION" --project="$PROJECT"
> # The same through the REST API (<name_prefix>-tick-pipeline for the tick Job)
> curl -s -H "Authorization: Bearer $TOKEN" \
>   "https://run.googleapis.com/v2/projects/$PROJECT/locations/$REGION/jobs/<name_prefix>-run-worker-pipeline/executions"
>
> # The run's log line ("nightly report" for the schedule's run)
> gcloud logging read --project="$PROJECT" --freshness=1h --limit=5 --format='value(timestamp,textPayload)' \
>   'resource.type="cloud_run_job" AND resource.labels.job_name="<name_prefix>-run-worker-pipeline" AND "ingesting gs://"'
> ```
>
> The metric `run.googleapis.com/container/instance_count` is no good for
> this: in the walk-through it lagged several minutes, read 0 through a whole
> two-minute wake even afterwards, and reported the idle instance as
> `active` (instance-based billing) until it stopped.

### 10. Tear it down

See [Tearing it down](#tearing-it-down): the logs, state and sensor buckets
must be emptied first (emptying the state bucket deletes Dagster's run
history; the sensor's bucket is destroyed with the rest unless
`create_sensor_buckets = false`), and some names stay reserved for weeks
after deletion.

## Module source and versions

The module is published on the
[Terraform Registry](https://registry.terraform.io/modules/JarvusInnovations/dagster-cloud-run/google)
as `JarvusInnovations/dagster-cloud-run/google`; each release is a `vX.Y.Z`
tag on this repository, and the registry lists the same versions.

**Terraform** resolves the short name from the Terraform Registry. Pin a
version range:

```hcl
module "dagster" {
  source  = "JarvusInnovations/dagster-cloud-run/google"
  version = "~> 0.6" # any 0.x from 0.6 on; pre-1.0 minors may change inputs, so read the release notes
  # ...
}
```

**OpenTofu** resolves short names from its own registry,
`registry.opentofu.org`, where this module is not listed: with the short
name, `tofu init` fails with "cannot be found in the module registry at
registry.opentofu.org". Use the Git source with a tag instead (a Git source
takes no `version` argument; the tag is the version):

```hcl
module "dagster" {
  source = "github.com/JarvusInnovations/terraform-google-dagster-cloud-run?ref=v0.6.0" # the tag you pin
  # ...
}
```

The Git form works with Terraform too. Pin the tag whose README you read
(see the note at the top), clone the kit at the same tag, and move both
deliberately.

## Usage: Cloud SQL, consolidated, IAP

A fuller example than the [quick start](#quick-start-scale-to-zero-no-sql-database):
Cloud SQL for storage, the always-on `consolidated` topology, and the UI
behind IAP.

```hcl
module "dagster" {
  source  = "JarvusInnovations/dagster-cloud-run/google" # or the Git source, above
  version = "~> 0.6"

  project_id                = var.project_id
  region                    = "us-central1"
  cloud_sql_connection_name = google_sql_database_instance.dagster.connection_name # or omit: see "Running without Cloud SQL"

  deployment_mode = "consolidated" # or "split"

  webserver_image = "…/dagster-webserver:1.2.3"
  daemon_image    = "…/dagster-daemon:1.2.3"

  code_locations = {
    pipeline = {
      image             = "…/dagster-code-server:1.2.3"
      module_name       = "my_pipeline.definitions"
      port              = 3030
      run_worker_cpu    = "1"
      run_worker_memory = "2Gi"
    }
  }

  iap_allowed_domain = "example.com" # or null — see "Ingress postures"
}
```

Start from [`examples/`](examples/): `complete` **(unreleased)** (scale to zero, no SQL
database, IAP on a hostname, a schedule, a bucket sensor and deploy on merge;
the one to start from), `consolidated-starter` (minimal, cheapest with Cloud
SQL), `ondemand-no-sql` (scale to zero, no SQL database: nothing at rest),
`split-production` (IAP, multi-location-ready), `private-proxy` (UI behind
your own reverse proxy).

## Deployment modes

One `deployment_mode` toggle moves a deployment between topologies; the
database, buckets, secrets, service accounts, and run workers are identical
across modes.

| Mode | Shape | Always-on floor* |
| --- | --- | --- |
| `split` (default) | Webserver Service (0→N) + daemon Worker Pool + code-server Service per location | ~$100/mo in practice: the always-on daemon (~$64) keeps the "scale-to-zero" code server permanently warm (~30s gRPC polls) |
| `consolidated` | Webserver + daemon + code server as three containers in **one** always-on Service; single code location only (enforced at plan time) | ~$65–70/mo at the default 1.25 vCPU / 2.25Gi sizing (incl. the Cloud SQL Auth Proxy sidecar) |
| `on-demand` | Same single-instance topology as `consolidated`, but `min = 0` — scales to zero when idle, cold-starts on the next UI visit; schedules/sensors only fire while awake (see [`wake_schedules`](#schedules-in-on-demand-mode)) | ~$0/mo Cloud Run at idle; Cloud SQL remains if used, otherwise only stored objects |

\* us-central1, instance-based billing, no committed-use discount. **Break-even:
consolidated only saves money at roughly ≤1.5 vCPU total.** Sized up to
2 vCPU / 2.5Gi it costs about the same as a loaded split deployment — at that
point it's a topology simplification, not a cost cut.

Consolidated-mode constraints (enforced/encoded by the module):
`max_instance_count = 1` (the daemon must be a singleton — note a revision
rollout can still briefly overlap old/new instances), instance-based billing on
every container (request-based billing starves the daemon sidecar between UI
requests), startup ordering via container dependencies + a gRPC startup probe,
and the code server reached over `localhost:3030`. Without Cloud SQL the
proxy sidecar is not created, so the default sizing totals 1 vCPU / 2Gi.

## Running without Cloud SQL

Leave `cloud_sql_connection_name` unset (it defaults to `null`) to run Dagster
on a storage backend that needs no SQL database, for example one that keeps
its run, event-log and schedule state in object storage. Paired with
`deployment_mode = "on-demand"`, the whole instance then costs nothing at rest
beyond the objects it stores. Start from
[`examples/ondemand-no-sql`](examples/ondemand-no-sql/) and the
[quick start](#quick-start-scale-to-zero-no-sql-database).

**The backend.** The kit supports
[`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/)
([source](https://github.com/JarvusInnovations/dagster-gcs-storage),
Apache-2.0), which keeps all of that state in the
[state bucket](#state-bucket), and ships a `dagster.yaml` template for it,
[`kit/dagster-bucket-state.yaml.tmpl`](kit/dagster-bucket-state.yaml.tmpl).
The module does not depend on it: any backend that keeps its state in the
state bucket works the same way.

- **Tested versions.** This README and the kit are tested with
  `dagster-gcs-storage` 0.1.0 and Dagster 1.13.31 to 1.13.33 (dagster-gcp
  0.29.31 to 0.29.33), the range that release admits: the package uses
  Dagster's private storage internals, so it allows only releases it has
  tested, and a project that needs a Dagster outside that range cannot install
  it. This repository's CI builds the kit's images with 0.1.0 from PyPI and
  starts them against a storage emulator, and runs the kit's own tests on
  each Dagster release in the range.
- **Status.** The package is **experimental**: use it where losing or
  rebuilding Dagster's run history would be an inconvenience, not an outage.
  It does not support concurrency pools, dynamic partitions, or high run
  volumes (hundreds or a few thousand runs are fine), and a hard kill can
  lose a couple of seconds of log events. Its README's
  [Status and limits](https://github.com/JarvusInnovations/dagster-gcs-storage#status-and-limits)
  is the full statement; read it before you rely on it.
- **Permissions.** The package needs object read, list, create and delete
  on the bucket (it overwrites objects, which on Cloud Storage also needs
  delete) and no bucket-level permission, and names
  `roles/storage.objectUser` on the bucket as the role that covers it. That
  is exactly what the module grants on the state bucket to the primary
  service account (webserver, daemon, code server) and to every run-worker
  service account (run workers and tick Jobs), so nothing more is needed. A
  retention policy or object holds on the bucket would block its overwrites
  and deletes; the bucket the module creates has neither.
- **Compaction.** Each finished run leaves many small objects until it is
  compacted, and every read that lists them pays for them. The package's
  README, "Compaction", describes a one-pass command to run on a schedule
  and an opt-in setting; the kit's template leaves compaction off, as the
  package does by default.

Cloud SQL is wired when `cloud_sql_connection_name` is set. `count` and
`for_each` need that decision at plan time, so when the connection name comes
from an instance created (or replaced) in the same apply, and is therefore
unknown at plan, also set `use_cloud_sql = true`, as the examples do. Without
that, the plan fails with "Invalid count argument".

Without a connection name the module creates nothing Cloud SQL-related: no
database or user, no password, no `*-db-password` / `*-postgres-url` secrets
or their IAM, no `roles/cloudsql.client` grants, no socket volumes, no Auth
Proxy sidecar, and no `DAGSTER_POSTGRES_URL` in any container.
`manage_database = true` or a `db_password` without a connection name fails at
plan time.

### State bucket

`state_bucket` hands a GCS bucket to the storage backend:

```hcl
state_bucket = { create = true, prefix = "dagster" } # module-created, private
# or
state_bucket = { name = "my-existing-bucket" }       # yours
```

Either way the primary and every run-worker service account get
`roles/storage.objectUser` on it, and every container and the run-worker Job
receive `DAGSTER_STATE_BUCKET` (plus `DAGSTER_STATE_PREFIX` when `prefix` is
set). A created bucket is named `<name_prefix>-state-<project_id>` unless you
pass `name`, with uniform bucket-level access, public access prevention
enforced, `force_destroy = false` and **no lifecycle rule**: it holds run
history. Do not point the storage backend at the logs bucket, which deletes
objects after 30 days. `state_bucket` also works alongside Cloud SQL.

### What your images and `dagster.yaml` must provide

The module supplies infrastructure only; your images choose the storage:

- The storage backend's package installed in the webserver, daemon and
  code-server images (run workers use the code-server image): with the kit,
  `uv add "dagster-gcs-storage==0.1.0"` in your project, so your `uv.lock`
  pins it and the kit's Containerfile installs it.
- A `dagster.yaml` whose `storage:` block configures that backend, reading
  `DAGSTER_STATE_BUCKET` / `DAGSTER_STATE_PREFIX` with Dagster's `env:`
  indirection: copy
  [`kit/dagster-bucket-state.yaml.tmpl`](kit/dagster-bucket-state.yaml.tmpl),
  which does so. It reads `DAGSTER_STATE_PREFIX`, which the module sets only
  when `state_bucket.prefix` is set: with no prefix, delete its two `prefix`
  lines.
- With `ondemand_daemon = "none"` (below), the default run coordinator: drop
  the kit's `QueuedRunCoordinator` block.

### Schedules in on-demand mode

An `on-demand` instance runs its daemon sidecar only while it is up: during a
UI session and Cloud Run's idle window afterward (about 15 minutes, not
guaranteed). Schedules and sensors fire only then. To run a schedule
unattended, wake the instance a few minutes before its cron time:

```hcl
deployment_mode = "on-demand"
wake_schedules  = ["55 5 * * *", "55 17 * * *"] # for schedules at 6:00 and 18:00
wake_time_zone  = "America/New_York"
```

Each cron string becomes a Cloud Scheduler job, run as a dedicated invoker
service account (`wake_service_account_email` output). That account holds only
`roles/run.invoker` on the service, plus `roles/iap.httpsResourceAccessor`
when IAP is on. Without IAP the job sends a `GET` to the webserver's
`/server_info` (under `path_prefix`) with an OIDC token. With
`iap_allowed_domain` set that cannot work: IAP accepts a service account's OIDC
token only when its audience is an OAuth client ID, which Google's managed IAP
client does not provide, and Cloud Scheduler attaches an access token only to a
`*.googleapis.com` URL. So behind IAP the job runs a small wake Cloud Run Job,
`<name_prefix>-wake`, through the Cloud Run Admin API, and that Job makes the
`GET` with an access token of the same account (scopes `openid` and
`userinfo.email`). The Job runs your webserver image with an inline Python
command (standard library only; the image needs `python3` on its `PATH`, as any
Dagster image has) and retries a failed wake up to three times; the account
also gets `roles/run.invoker` on that one Job. Offsets are yours: the module does not read your Dagster
schedules. Enable `cloudscheduler.googleapis.com` first, and note that the
identity running `tofu apply` needs `iam.serviceAccounts.actAs` on the
invoker account. `wake_schedules` fails at plan time outside `on-demand` or
with the daemon off.

To fire Dagster schedules with no instance up at all, use `schedules`
(below) instead; `wake_schedules` stays for wakes that serve no Dagster
schedule.

An idle daemon polls its storage continuously (the run queue, schedule and
sensor ticks). With request-priced storage such as object storage, an
instance that never scales to zero turns that polling into a steady bill, so
run object-storage instances `on-demand` and let them scale to zero between
wakes.

### Schedules on Cloud Scheduler

A Dagster-native schedule can fire from GCP-native Cloud Scheduler with no
daemon and, in `on-demand`, with the instance at zero. It stays an ordinary
Dagster schedule: the tick and the run are written as the daemon writes them,
the UI shows its history and next tick, and the UI toggle switches it on and
off. It works the same in every mode.

**Declare it once, in Python**, as any Dagster schedule. **Export it at deploy
time** from the code-server image you just built, with the kit's
[`kit/cloud_scheduler.py`](kit/cloud_scheduler.py) copied to your build
context root:

```sh
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster <code-server-image> \
  python -m cloud_scheduler export --module my_pipeline.definitions \
  --code-location pipeline --out /out/schedules.auto.tfvars.json
tofu apply ...
```

and pass it through your root module (`schedules = var.schedules`), as
[`examples/ondemand-no-sql`](examples/ondemand-no-sql/) does. The file is
generated, like `bucket_sensors.auto.tfvars.json`: never edit it. Adding a
schedule and deploying creates its jobs, changing its cron replaces only that
cron's job, removing it destroys them. Macros such as `@daily` are written out
as five fields; a cron Cloud Scheduler cannot run fails the export.

**Turn on the switch in `dagster.yaml`**: uncomment the `scheduler:` block of
[`kit/dagster.yaml.tmpl`](kit/dagster.yaml.tmpl) or
[`kit/dagster-bucket-state.yaml.tmpl`](kit/dagster-bucket-state.yaml.tmpl) (the kit's
`CloudSchedulerScheduler`, with your `name_prefix`). Dagster then expects no
scheduler daemon. Without it the tick refuses to run, because the daemon would
fire every tick a second time.

**What the module creates.** Per code location with schedules, a **tick Job**
`<name_prefix>-tick-<location>`: a Cloud Run Job on the code-server image,
running as that location's run-worker service account with the run worker's
environment and storage access, whose command is
`python -m cloud_scheduler tick --module <module_name>`. Per cron of each
schedule, keyed by name and cron, a Cloud Scheduler job
`<name_prefix>-schedule-<schedule>-<8 hex of sha1(cron)>` that `POST`s the
Cloud Run Admin API's `jobs/<tick Job>:run` with
`--code-location <location> --schedule <name>` as argument overrides. Since
the call goes to a Google API, it is the same in every ingress posture and
never meets IAP. The tick loads the definitions from its own image, fires
that one schedule through Dagster's own per-schedule function, and exits.
Every job starts enabled, whatever the schedule's default status: a tick that
finds its schedule off fires nothing and pauses the schedule's jobs, so a
schedule that ships off costs one empty tick, and a cron changed while it is
switched on keeps firing. Afterwards the UI toggle pauses and resumes them.

**Rights**, each as narrow as IAM allows:

- A dedicated invoker account (`schedule_invoker_service_account_email`) holds
  `roles/run.jobsExecutorWithOverrides` on the tick Jobs only. Plain
  `roles/run.invoker` cannot pass argument overrides
  (`run.jobs.runWithOverrides`); this role adds only that and cancelling an
  execution.
- The primary service account (the webserver's) and each run-worker account
  with schedules (the tick's) get a custom project role,
  `<name_prefix>_schedule_toggle`, with only `cloudscheduler.jobs.get`,
  `list`, `pause` and `enable` (resume), so the UI toggle, and a tick that
  finds its schedule off, pause a stopped schedule's jobs. Cloud Scheduler has
  no per-job IAM, so this is project-wide. Creating it needs
  `iam.roles.create`; where that is not allowed, set
  `schedule_pause_role = false`: the toggle still works, since the tick reads
  it, but a stopped schedule's jobs keep starting ticks that do nothing.
- Each run-worker account with schedules gets
  `roles/run.jobsExecutorWithOverrides` on its own run-worker Job, so that
  with Dagster's default run coordinator the tick can launch the run itself.
- In `on-demand` with the daemon sidecar, the run-worker account may invoke
  the webserver (and pass IAP when it is on): with the queued run coordinator
  the tick ends by waking the instance (an ID token, or an access token behind
  IAP) so its daemon starts the queued run.

With `ondemand_daemon = "none"`, `dagster.yaml` must use Dagster's default run
coordinator: nothing would start a queued run. The module cannot read
`dagster.yaml` to fail the plan, so it tells the tick Job, and the tick
refuses to fire on the queued coordinator, failing every execution loudly.

**Retries.** The Admin API answers as soon as the execution is created, so
Cloud Scheduler's retries (3) only cover starting it. A tick that fails is
retried by the Job (3 task retries); the kit's `max_tick_retries` (default 5)
lets Dagster re-evaluate the failed tick on each. A tick missed past the
schedule's next cron time is gone: Dagster fires only the latest missed time.
To test a schedule without waiting, run its Cloud Scheduler job by hand
(`gcloud scheduler jobs run <job> --location=<region>`): the tick fires the
latest past cron time not yet fired, not "now", so a second forced run before
the next cron time launches nothing, which is not a failure.

**Upgrading Dagster.** The scheduler class and the tick use Dagster APIs with
no stability promise. Before upgrading Dagster, run the kit's tests on the new
version (`uv run pytest` in `kit/`); they run a real local Dagster instance.

Before the first apply: enable `cloudscheduler.googleapis.com`; the identity
running `tofu apply` needs `iam.serviceAccounts.actAs` on the invoker account
and, unless `schedule_pause_role = false`, `iam.roles.create`.

**Cost per tick** (estimates: us-central1, Cloud Run jobs at $0.000018 per
vCPU-second and $0.000002 per GiB-second as above, before any free tier;
Cloud Scheduler assumed at $0.10 per job a month with 3 free per billing
account, not re-read for this release). Assumed: the default tick size
(`schedule_tick_resources`, 1 vCPU / 1 GiB) and about 60 billed seconds per
tick (container start, importing Dagster and the definitions, the tick).
Measure yours in the tick Job's execution history.

| What | Estimate |
| --- | --- |
| One tick | about $0.0012 (60 s × ($0.000018 + $0.000002)) |
| A daily schedule (30 ticks a month) | about $0.04 a month, plus its Cloud Scheduler job |
| An hourly schedule (730 ticks a month) | about $0.88 a month, plus its Cloud Scheduler job |
| A run the tick launches | the run worker's own cost, unchanged |
| The instance | nothing: a tick never starts it, except the wake on the queued coordinator in `on-demand` when the tick queued a run (one wake, about $0.022, see below); a tick that skips wakes nothing |

### Bucket sensors

A GCP-native bucket sensor starts a run when a file lands in a Cloud Storage
bucket, with nobody opening the UI and no timer. It works in every mode; in
`on-demand` the bucket's own notification wakes the instance, and the daemon
sidecar the wake brings up evaluates the sensor. A Dagster-native sensor
would see nothing until something else woke the instance.

**Declare it once, in Python**, with the kit's decorator
([`kit/bucket_sensor.py`](kit/bucket_sensor.py), copied to your build context
root beside your package):

```python
from bucket_sensor import BucketEvent, bucket_sensor

@bucket_sensor(bucket="my-landing-bucket", prefix="incoming/", job=ingest_file)
def landing_files(context, event: BucketEvent):
    return dg.RunRequest(run_config=...)  # run_key defaults to "<name>#<generation>"
```

**Export it at deploy time**, from the code-server image you just built, into
the directory you run `tofu apply` in:

```sh
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster <code-server-image> \
  python -m bucket_sensor export --module my_pipeline.definitions \
  --code-location pipeline --out /out/bucket_sensors.auto.tfvars.json
tofu apply ...
```

and pass it through your root module (`bucket_sensors = var.bucket_sensors`),
as [`examples/ondemand-no-sql`](examples/ondemand-no-sql/) does.
`bucket_sensors.auto.tfvars.json` is **generated**: commit it or have the
pipeline produce it, but never edit it. Adding a sensor in Python and
deploying creates its resources; removing it destroys them. A deploy that
skips the export applies the previous file, so sensors never vanish by
omission, and the export fails (and the deploy with it) when the definitions
do not import. The export imports your code: definitions that need secrets or
network at import time fail there, so read those lazily (in resources or at
run time), or run the export with the same environment shape as the code
server.

**What the module creates per sensor**, keyed by its name so entries are
independent: a Pub/Sub topic `<name_prefix>-bs-<name>`; a notification from
the bucket to it, with `roles/pubsub.publisher` for the Cloud Storage service
agent of the bucket's project (`bucket_project` in the decorator, default
`project_id`); a pull subscription that keeps events up to 7 days while the
instance is down, consumable by the primary service account the code server
runs as, its path in `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<NAME>` on the code
server; and, in `on-demand` with the daemon sidecar only, a push subscription
that wakes the instance (behind IAP, a relay instead; below). The wake is an
unwrapped push (no `Content-Type`) of
`POST <path_prefix>/graphql?query={__typename}`, a read-only query, with an
OIDC token from the same invoker account `wake_schedules` uses
(`wake_service_account_email`). With `ondemand_daemon = "none"` the plan fails:
nothing would evaluate the sensor.

**Behind IAP the wake is a relay.** With `iap_allowed_domain` set, IAP refuses
the push's OIDC token (see [Schedules in on-demand mode](#schedules-in-on-demand-mode)),
so the push subscription is not created. In `on-demand` with the daemon
sidecar the module instead creates one Workflows workflow,
`<name_prefix>-wake`, and per sensor one Eventarc trigger,
`<name_prefix>-wake-<name>` (underscores become hyphens; a name too long for
Eventarc's 63 characters is cut and ends in a hash), on the sensor's topic.
Both run as the invoker account. The workflow asks IAM Credentials for a
short-lived access token of that account (scopes `openid` and
`userinfo.email`) and sends `GET <path_prefix>/server_info` with it; it retries
429, 502, 503, 504, timeouts and connection errors up to three times, and a 401
or 403 fails the execution at once (look in the workflow's executions). The
invoker gets two more grants: `roles/workflows.invoker` on the **project**
(Workflows has no per-workflow IAM, so it may start any workflow there) and
`roles/iam.serviceAccountTokenCreator` on itself. Enable
`eventarc.googleapis.com` and `workflows.googleapis.com` first (the module
enables no APIs). On a real deployment, right after the APIs were enabled the
trigger was refused with a 403 naming Pub/Sub for a few minutes, and the token
grant took about three minutes to take effect: if the first apply fails there,
apply again, and the first wake may fail until the grant lands (the event waits
in the pull subscription for the next wake). The identity running `tofu apply`
needs `iam.serviceAccounts.actAs` on the invoker account for the trigger and
the workflow too. In projects created before April 2021 Pub/Sub's service agent
may need `roles/iam.serviceAccountTokenCreator` on the invoker for Eventarc's
delivery, as for the push.

Before the first apply: enable `pubsub.googleapis.com`; the identity running
`tofu apply` needs `iam.serviceAccounts.actAs` on the invoker account and
permission to manage notifications on the bucket (it may be in another
project; the module manages the notification, never the bucket). In projects
created before April 2021, Pub/Sub's service agent may also need
`roles/iam.serviceAccountTokenCreator` to mint the push's OIDC token; a newer
project needed no grant beyond what the module makes (measured without IAP,
`plans/bucket-sensors.md`). Grant
the run worker access to the bucket with `bucket_grants` as usual.

**The bucket must exist before the apply, and the module never creates it.**
The module creates a notification on the bucket, and creating a notification
on a bucket that does not exist fails the apply (the plan reads nothing from
the bucket, so it passes either way). Create it outside Terraform first
(`gcloud storage buckets create gs://<bucket> --location=<region>`), or in the
same root module, as
[`examples/ondemand-no-sql/main.tf`](examples/ondemand-no-sql/main.tf) does.
In the same root module, Terraform must know the notification waits for the
bucket, but the bucket's name reaches the module only as a string from the
exported JSON, so nothing links the two. The example creates one bucket per
name in the export, so the name is typed only in the decorator, and routes
each name through the bucket resource, which gives every module resource that
reads `bucket_sensors` a dependency on it:

```hcl
resource "google_storage_bucket" "sensor" {
  for_each = var.create_sensor_buckets ? {
    for s in values(var.bucket_sensors) : s.bucket => coalesce(s.bucket_project, var.project_id)...
  } : {}

  name                        = each.key
  project                     = each.value[0]
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
}

locals {
  bucket_sensors = {
    for name, sensor in var.bucket_sensors : name => merge(sensor, {
      bucket = try(google_storage_bucket.sensor[sensor.bucket].name, sensor.bucket)
    })
  }
}

module "dagster" {
  # ...
  bucket_sensors = local.bucket_sensors
}
```

Prefer this to `depends_on = [google_storage_bucket.sensor]` on the module
block: that makes every resource and data source in the module wait for the
bucket, defers the module's plan-time reads while the bucket has a pending
change, and does not work with `images_from = "live"` (see
[What `images_from = "live"` does](#what-images_from--live-does)). A bucket
created this way is destroyed with the rest; like the module's own buckets
(`force_destroy` defaults to `false`), it must be empty first (see
[Tearing it down](#tearing-it-down)).

**Delivery is at least once.** A redelivered event yields the same `run_key`,
so Dagster launches no second run. The sensor acknowledges a batch only after
your function handled all of it; on an error nothing is acknowledged and the
events come back. For local development set `DAGSTER_BUCKET_SENSOR_POLL=1`
and the sensor lists the bucket instead of reading Pub/Sub.

**Trade-offs.**

- *A busy bucket keeps the instance up.* Every event is a request that
  restarts Cloud Run's idle window. A bucket written to more often than about
  every 15 minutes holds an `on-demand` instance up all day, which costs about
  what `consolidated` does (below) plus the daemon's storage polling. Narrow
  the sensor with `prefix`, and write intermediate files elsewhere.
- *Acknowledged before the runs are submitted.* The sensor acknowledges when
  its tick returns; the daemon submits the runs just after. If the instance
  dies in that gap the events are gone. Rare, but not covered yet.
- *A cold start can outlast the first push.* The wake allows 600 seconds for
  a response and retries with backoff for up to 10 minutes; a retry lands on
  the same single instance, so it does not add a second wake.

**Cost** (estimates: us-central1, Cloud Run instance-based billing at $0.000018
per vCPU-second and $0.000002 per GiB-second, Pub/Sub at $40 per TiB after the
first 10 GiB a month, 1 KB minimum per request; [Cloud Run
pricing](https://cloud.google.com/run/pricing) and [Pub/Sub
pricing](https://cloud.google.com/pubsub/pricing), read 2026-12-11; before any
free tier):

| What | Estimate |
| --- | --- |
| Pub/Sub, per event (publish, push and pull, ~3 KB billed) | about 10 GiB free covers roughly 3 million events a month; after that about $0.0001 per 1,000 events |
| One wake of the default no-SQL on-demand instance (1 vCPU / 2 GiB, ~2 min cold start + ~15 min idle window ≈ 1,020 s) | about $0.022 |
| A file a few times a day (say 4 separate wakes a day, 120 a month) | about $2.70 a month, inside Cloud Run's free tier (240,000 vCPU-seconds, 450,000 GiB-seconds) if nothing else uses it |
| A bucket busy all day (instance never idles 15 minutes) | about $58 a month (730 h × $0.079/h), the same as running that sizing always on |
| Behind IAP, the relay per wake (an Eventarc delivery through its own subscription on the topic, and a Workflows execution of 3 internal steps) | one more Pub/Sub delivery per event; Workflows gives 5,000 internal steps a month free, then $0.01 per 1,000 ([Workflows pricing](https://cloud.google.com/workflows/pricing), read 2026-12-13), so about 1,600 wakes a month cost nothing |
| `split` or `consolidated` | no wake; Pub/Sub only |

Events that arrive while the instance is already up add nothing but Pub/Sub.

### Running without the daemon

`ondemand_daemon = "none"` (on-demand only; default `"sidecar"`) drops the
daemon container. Schedules, sensors, backfills, run monitoring and the queued
run coordinator then do not work at all, and your `dagster.yaml` must use the
default run coordinator so the webserver launches runs itself. With no
background work left, every container switches to request-based billing, so
the instance is billed only while it serves requests.

## Two instances in one project

`name_prefix` (default `"dagster"`) prefixes every project-unique name the
module creates: the Cloud Run services, Worker Pool and Jobs, service account
IDs, Secret Manager secret IDs and bucket names. The default reproduces the
names earlier releases created, so upgrading renames nothing. A second
instance sets, for example, `name_prefix = "dagster-demo"`. The prefix is also
the primary service account ID, so it must be 6–20 characters. Run-worker
Job names become `<name_prefix>-run-worker-<key>`; update the
`job_name_by_code_location` map in your `dagster.yaml` to match (see the
`run_worker_job_names` output). With the kit's scheduler switch on, also set
the scheduler's `name_prefix` in `dagster.yaml`.

Names keep two instances apart; grants do not entirely. Some of what the
module grants applies to the whole project, so one instance's accounts can
reach the other's resources. Read [Project-wide grants](#project-wide-grants)
before sharing a project, and use one project per instance where that
matters.

## Project-wide grants

Most of the module's grants are made on one resource: a bucket, a secret, a
service, a Job, a service account. These are the ones made on the **whole
project**, because the permission cannot be granted on anything narrower or
because the module does not narrow it yet. Each applies to every resource of
its kind in the project, including another Dagster instance's and resources
that have nothing to do with Dagster.

| Grant | To | When | What it lets that account do across the project |
| --- | --- | --- | --- |
| `roles/run.developer` | the primary account (`<name_prefix>@…`, which the webserver, daemon and code server run as) | always | What it is for: launching and cancelling run-worker Jobs. What it also allows, on **every** Cloud Run service, Job and worker pool in the project: read their configuration (images, plain environment values), delete them, run any Job with argument and environment overrides, cancel executions, and open a shell in running instances. It cannot change who has access, and deploying a new revision also needs `iam.serviceAccounts.actAs` on the resource's account, which the module grants only on its own run-worker accounts |
| `roles/cloudsql.client` | the primary account and every run-worker account | with Cloud SQL | Connect to any Cloud SQL instance in the project (logging in still needs that database's credentials) |
| custom role `<name_prefix>_schedule_toggle` (`cloudscheduler.jobs.get`, `list`, `pause`, `enable`) | the primary account, and each run-worker account of a location with schedules | with `schedules`, unless `schedule_pause_role = false` | See, pause and resume any Cloud Scheduler job in the project. It cannot create, change or delete one. Cloud Scheduler has no per-job IAM |
| `roles/workflows.invoker` | the wake invoker account (`wake_service_account_email`) | `on-demand` with the daemon sidecar, IAP and bucket sensors | Start any Workflows workflow in the project (it runs as the workflow's own account). Workflows has no per-workflow IAM |
| custom role `<name_prefix>_deploy_list_jobs` (`run.jobs.list`) | the deploy account | with `deploy_identity` | List every Cloud Run Job in the project. It changes nothing |

**Two instances in one project.** Instance A's primary account can delete
instance B's service, Jobs and worker pool, run B's run-worker Jobs with
overridden arguments (the Job sets no command and the kit's images no
entrypoint, so that is any command), and open a shell in B's running
instance. Running a Job
or opening a shell runs code as **B's** accounts, so it reaches whatever they
are granted: B's state bucket, B's secrets, B's data. Any code that runs as
A's primary account can do this, which means A's code locations (the code
server runs as that account) and anyone who can change A's images. The same
holds for unrelated Cloud Run workloads in the project. A's accounts can also
pause B's schedules (with schedules on). Until `roles/run.developer` is
narrowed (tracked in [`plans/narrow-run-developer.md`](plans/narrow-run-developer.md)),
give instances that must not reach each other separate projects.

## Ingress postures

1. **IAP** — set `iap_allowed_domain` and `project_number` (+ optional
   `custom_domain`): public ingress gated by Google-managed IAP.
   `project_number` is used only for IAP; leave it null otherwise. If you read
   it with a `google_project` data source (as `examples/split-production`
   does), enable the Cloud Resource Manager API
   (`cloudresourcemanager.googleapis.com`) first, or the read fails.
2. **Public** — `iap_allowed_domain = null`, `public_ingress = true`: an
   `allUsers` invoker binding. Unauthenticated; never make this the default
   posture for anything real.
3. **Private + proxy** — `iap_allowed_domain = null`, `public_ingress = false`:
   no invoker binding is created; grant `roles/run.invoker` to your proxying
   service's SA and set `path_prefix` (e.g. `"/dagster"`) so UI-generated URLs
   match the forwarded subpath.

## Consumer wiring (no forks)

The module has no project-specific variables. Express your pipeline's needs
through generic maps:

- `extra_env` — plain env vars injected into every component.
- `bucket_grants` — per-bucket IAM roles for the primary SA and/or run-worker SAs.
- `secret_grants` — Secret Manager accessor grants.
- `run_worker_secret_env` — env vars injected into run workers as secret
  references (kept off code servers deliberately: they introspect the asset
  graph and shouldn't hold materialization credentials).
- `enable_dbt_hmac_keys` + `hmac_env_names` — per-run-worker GCS HMAC keys for
  dbt-duckdb httpfs `gs://` writes.
- `labels` — labels on every resource the module creates that takes them
  (buckets, Cloud Run services, Jobs and the worker pool, Pub/Sub topics and
  subscriptions, secrets), beside the module's own `managed-by` and
  `component` labels, which win on a clash. Service accounts, custom roles,
  IAM grants and Cloud Scheduler jobs take none.

## Workspace coupling rule

The module addresses each code server through an env var named
`CODE_SERVER_HOST_<UPPERCASED_LOCATION_KEY>`, and the gRPC port is fixed at
3030. The `workspace.yaml` baked into your images must use the same key
(`host: ${CODE_SERVER_HOST_<KEY>}`, `port: 3030`) — templates land in `kit/`.

## Environment variables the module sets

Your `dagster.yaml` reads these with Dagster's `env:` indirection. Dagster
fails to load the instance when a variable it reads is unset, so read only
those your configuration always gets.

| Variable | Set on | When | Value |
| --- | --- | --- | --- |
| `GCP_PROJECT_ID` | every Dagster container, the run-worker Jobs, the tick Jobs | always | `project_id` |
| `GCP_REGION` | the same | always | `region` |
| `DAGSTER_HOME` | the same | always | `/opt/dagster/dagster_home` (where the kit puts `dagster.yaml`) |
| `DAGSTER_LOGS_BUCKET` | the same | always | `logs_bucket_name`, or the bucket the module creates |
| `DAGSTER_STATE_BUCKET` | the same | with `state_bucket` | the state bucket's name |
| `DAGSTER_STATE_PREFIX` | the same | only when `state_bucket.prefix` is set | `state_bucket.prefix`. **Absent otherwise**: a `dagster.yaml` that reads it with `env:` then fails to load, so set a `prefix` or do not read it (the kit's bucket-state template reads it) |
| `DAGSTER_POSTGRES_URL` | the same | with Cloud SQL | a Secret Manager reference to the Postgres URL |
| your `extra_env` | the same | when given | as given (it may not override any variable above) |
| `CODE_SERVER_HOST_<KEY>` | the webserver and the daemon | always, one per code location | the code server's host (`localhost` in `consolidated` and `on-demand`) |
| `DAGSTER_CURRENT_IMAGE` | each code server, run-worker Job and tick Job | always | that location's code-server image |
| `DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<NAME>` | the code server of the sensor's location | per bucket sensor | the sensor's pull subscription |
| `run_worker_secret_env`, and the `hmac_env_names` pair | run-worker and tick Jobs | when given / with `enable_dbt_hmac_keys` | Secret Manager references |
| `DAGSTER_SCHEDULE_TICK_WAKE_URL`, `DAGSTER_SCHEDULE_TICK_WAKE_AUTH` | tick Jobs | `on-demand` with the daemon sidecar | the webserver's `/server_info` URL and `id_token` or `access_token` (behind IAP) |
| `DAGSTER_SCHEDULE_TICK_NO_DAEMON` | tick Jobs | `on-demand` with `ondemand_daemon = "none"` | `1` |
| `DAGSTER_WAKE_URL` | the wake Job `<name_prefix>-wake` (its only variable) | behind IAP with `wake_schedules` | the webserver's `/server_info` URL |

"Every Dagster container" is the webserver, daemon and code server(s), in
whichever services the mode puts them.

## Images move with your deploys — don't apply with stale pins

Image variables are ordinary managed inputs: the proven pattern is a release CI
job that runs `tofu apply` with image values derived from the release tag. The
module deliberately has **no** `lifecycle ignore_changes` on images (it would
silently break Terraform-mediated deploys). The corollary: an apply with stale
image variables **rolls your deployment back** — always pass current image
versions, or keep tfvars pins in sync with your latest release.

If something other than `tofu apply` rolls images (a deploy workflow calling
`gcloud run services update` and `gcloud run jobs update`), it must move every
resource that carries each image, or the next plan moves the rest:

| Image input | Carried by |
| --- | --- |
| `webserver_image` | the webserver container (the single service in `consolidated` / `on-demand`); behind IAP with `wake_schedules`, the wake Job `<name_prefix>-wake` |
| `daemon_image` | the daemon container |
| `code_locations[<key>].image` | that location's code server; its run-worker Job; with `schedules`, its tick Job `<name_prefix>-tick-<key>`. Both Jobs also set `DAGSTER_CURRENT_IMAGE` to it |

Every one of those Jobs is labelled, so a workflow finds them with a label filter
instead of a list of names: `dagster-deployment=<name_prefix>`,
`dagster-image=webserver` or `code-server`, and on code-server Jobs
`dagster-code-location=<key>`. For example, the Jobs to move to a new image of
location `pipeline`:

```sh
gcloud run jobs list --region "$REGION" --project "$PROJECT" --format='value(name)' \
  --filter='metadata.labels.dagster-deployment=<name_prefix> AND metadata.labels.dagster-image=code-server AND metadata.labels.dagster-code-location=pipeline'
```

The output `cloud_run_jobs_by_image` lists the same Jobs by image input, for
grants made per Job. If a workflow moves your images, read the next section:
this repo ships one, and `images_from = "live"` keeps plans from rolling its
work back.

## Deploy on merge

A consumer can deploy each merge without applying Terraform: a workflow in its
own repository calls [`.github/workflows/deploy.yml`](.github/workflows/deploy.yml)
in this one, which builds the images, rolls every resource that carries them,
verifies and comments on the merged pull request. The module supplies the
other half: a keyless identity for that workflow (`deploy_identity`) and plans
that read the images the workflow rolled instead of rolling them back
(`images_from = "live"`). Set both; neither implies the other.
[`examples/complete`](examples/complete/) **(unreleased)** sets both and ships
its calling workflow.

### Inputs and outputs

| Input | Default | What it does |
| --- | --- | --- |
| `images_from` | `"inputs"` | `"inputs"`: every image input is required and is what runs (Terraform moves images, as above). `"live"`: an image input left `null` is read at plan time from what the instance runs now; a given one is used as given |
| `webserver_image`, `daemon_image` | `null` | Required with `"inputs"` (the daemon image is not needed in `on-demand` with `ondemand_daemon = "none"`). With `"live"`, give them only to bootstrap or to pin |
| `code_locations[<key>].image` | `null` | The same, per code location |
| `deploy_identity` | `null` | `{ repository = "owner/name", branches = ["main"], workflow = ".github/workflows/deploy-dagster.yml", image_repository = "<Artifact Registry repository id or full name>", verify = false }`. Creates the deploy identity below |

| Output | What it is |
| --- | --- |
| `images` | Per image input: the image it is planned with, `source` (`"given"` or `"live"`) and the resources that carry it. `tofu output images` after a plan shows where each image came from |
| `deploy_workload_identity_provider` | The Workload Identity Federation provider's full name: the workflow's `workload_identity_provider` input. Null without `deploy_identity` |
| `deploy_service_account_email` | The deploy account's email: the workflow's `service_account` input. Null without `deploy_identity` |

### What `images_from = "live"` does

With `images_from = "live"`, each image input left `null` is read at plan time
from every resource that carries it: the webserver, daemon and code-server
containers of the service (or of the split services and the daemon worker
pool), and each Job's own template. A plan after a roll therefore shows no
image change, and an unrelated apply never rolls one back. Nothing uses
`ignore_changes`: Terraform still writes everything but the image references,
and it reads those. Two things stop the plan instead of planning something
wrong:

- **Nothing running to read from.** On a new instance, or for a resource the
  plan is about to create (a new code location, schedules or `wake_schedules`
  just turned on), the provider fails the read with
  `projects/…/services/<name> not found` (or `…/jobs/<name>`). If the resource
  exists but lacks the container (the daemon sidecar just switched on), the
  module fails with a message naming the input. Either way, give that image
  input once, to bootstrap, apply, and leave it `null` again.
- **A deploy stopped halfway.** A Job that runs another image than its service
  fails the plan, naming both. Run the workflow again (for the last good
  commit, to roll back), or pin the image by hand.

The first plan after a roll can still show in-place updates that `gcloud`
leaves behind on the services and Jobs it touched, such as `client = "gcloud"`
and `client_version`, which the module does not set. They change no image;
applying them makes one new revision of the same images.

Do not put `depends_on` on the module block with `"live"`: a pending change
in what it depends on defers the reads to apply time, and the plan shows the
images as unknown.

### The deploy identity

`deploy_identity` creates its own Workload Identity Federation pool
(`<name_prefix>-deploy`) and a GitHub provider in it whose condition admits a
token only when all of these hold: `repository` is the given repository,
`ref` is one of `refs/heads/<branch>` for the given branches, `workflow_ref` is
`<repository>/<workflow>@refs/heads/<branch>` (the calling repository's own
workflow file; when that file calls this repo's reusable workflow, GitHub
still puts the caller's file there and names the reusable one in
`job_workflow_ref`), and the event is `push` or `workflow_dispatch`. Only
tokens through that pool, from that repository, may act as the deploy
service account (`<name_prefix>-deploy@…`), which has no key.

**What the deploy account can do**, each grant on one resource:

- push and read images in the one Artifact Registry repository
  (`roles/artifactregistry.writer`);
- update the instance's services (the single service, or the split webserver
  and each code server), the split daemon worker pool and each Job in
  `cloud_run_jobs_by_image` (`roles/run.developer` on each);
- deploy them as the accounts they already run as
  (`roles/iam.serviceAccountUser` on the primary account, each run-worker
  account and, with the wake Job, the wake account), which Cloud Run requires
  to create a revision;
- list Cloud Run Jobs in the project, through a custom role
  `<name_prefix>_deploy_list_jobs` holding `run.jobs.list` alone, the one
  permission that cannot be granted per Job (it reveals Job names and
  labels; it changes nothing);
- with `verify = true` and IAP on, pass IAP to the webserver
  (`roles/iap.httpsResourceAccessor`), so the workflow can ask GraphQL whether
  every code location loaded. IAP has no Dagster roles, so this also lets it do
  what the UI can; it can already replace the code, so this adds little, but it
  is your choice. Without IAP, `verify` needs the UI reachable some other way
  (public ingress).

**What it cannot do**: apply Terraform, read or change a secret, change any
setting but the images (the workflow passes only `--image` and
`DAGSTER_CURRENT_IMAGE`; the grants do not stop a hand-made `gcloud` call with
the same identity from changing other settings of those resources, so the
workflow file and its branch protection are part of the boundary), touch a
bucket, or touch another instance's resources. The code it deploys runs as the
instance's own accounts, with what they are granted: deploying is the same
trust as merging to a deploying branch.

Two things to read plainly. `roles/run.developer` is the narrowest predefined
role that can update an image, and on those same resources it also allows
deleting them, running a Job with a command or environment override, and
opening a shell in a running instance; it does not allow changing who has
access. And "no secret grant" means no direct one: an identity that can change
what a service or Job runs can run code as that resource's account, and so
reach whatever that account can (its secrets, the state bucket). That is true
of any deploy identity.

### Bootstrap

1. Create an Artifact Registry Docker repository for the images (outside this
   module). Push a first set of images by hand, or apply with them given.
2. Set `deploy_identity` and `images_from = "live"`, give the three image
   inputs (and each location's `image`) once, and apply. The project needs the
   IAM Credentials and Security Token Service APIs on
   (`iamcredentials.googleapis.com`, `sts.googleapis.com`). The applying
   identity needs to create custom roles (`iam.roles.create`) and Workload
   Identity pools. A pool or custom role you delete keeps its id reserved for
   weeks (see [Tearing it down](#tearing-it-down)), so re-creating one under
   the same `name_prefix` in that window fails.
3. Remove the image inputs. A plan now reads them and shows no change.
4. Store the two outputs where the calling workflow reads them, e.g. as
   repository variables:

   ```sh
   gh variable set DAGSTER_DEPLOY_WIF_PROVIDER --body "$(tofu output -raw deploy_workload_identity_provider)"
   gh variable set DAGSTER_DEPLOY_SERVICE_ACCOUNT --body "$(tofu output -raw deploy_service_account_email)"
   ```

5. Add the calling workflow (below), at the path `deploy_identity.workflow`
   names, on the default branch: GitHub starts a manual dispatch only for a
   workflow file on the default branch. Dispatch it once for the commit that
   runs now; its summary should say SUCCESS.

### The calling workflow

Pin the workflow and the module **at the same tag**. The workflow relies on
names and labels the module creates; a workflow newer than the module fails
before it builds or changes anything when the labels it needs are missing.

```yaml
# .github/workflows/deploy-dagster.yml in your repository
name: Deploy Dagster

on:
  push:
    branches: [main]
    paths: ["my_pipeline/**", "Containerfile", "pyproject.toml", "uv.lock", "deploy/*.yaml"]
  workflow_dispatch:
    inputs:
      sha:
        description: "Full commit SHA on this branch to deploy (to roll back: the last good one). Empty: the branch head."
        type: string
        default: ""

permissions:
  contents: read
  id-token: write
  pull-requests: write

concurrency:
  group: deploy-dagster
  cancel-in-progress: false

jobs:
  deploy:
    uses: JarvusInnovations/terraform-google-dagster-cloud-run/.github/workflows/deploy.yml@<tag>
    with:
      project: my-project
      region: us-central1
      image_repository: us-central1-docker.pkg.dev/my-project/dagster
      name_prefix: dagster
      containerfile: Containerfile
      context: .
      workload_identity_provider: ${{ vars.DAGSTER_DEPLOY_WIF_PROVIDER }}
      service_account: ${{ vars.DAGSTER_DEPLOY_SERVICE_ACCOUNT }}
      sha: ${{ inputs.sha }}
      # verify: true             # with deploy_identity.verify = true applied (behind IAP)
      # dagster_url: https://dagster.example.com
      # code_locations: pipeline # default: every location
```

`image_repository` here is the Docker path of the repository that
`deploy_identity.image_repository` names. The workflow builds the
`code-server`, `webserver` and `daemon` targets of the Containerfile (the
[kit's](kit/Containerfile), or a copy) at the commit, tags them with its full
SHA, and reuses any already pushed for that SHA. It then rolls, by digest,
the services first (all containers of a service in one revision, all traffic
to it), then the daemon worker pool, and only after those every labelled Job.
Every code location gets the one code-server image; give `code_locations` to
roll only some. It changes only `--image`, and `DAGSTER_CURRENT_IMAGE` on
code-server containers and Jobs, never another setting or a secret, and never
runs `tofu`.

The three steps are also composite actions, for a pipeline of another shape:
[`build`](.github/actions/build/action.yml),
[`roll`](.github/actions/roll/action.yml) (find by label, roll, verify), and
[`export-check`](.github/actions/export-check/action.yml), which runs the
kit's schedule and bucket sensor exports from the code-server image on a pull
request and fails when the committed `*.auto.tfvars.json` differs from a
fresh export:

```yaml
# on: pull_request
      - uses: actions/checkout@v7
      - uses: JarvusInnovations/terraform-google-dagster-cloud-run/.github/actions/export-check@<tag>
        with:
          module: my_pipeline.definitions
          code_location: pipeline
          schedules_file: deploy/tf/schedules.auto.tfvars.json
          bucket_sensors_file: deploy/tf/bucket_sensors.auto.tfvars.json
```

### Rollback

Dispatch the calling workflow with `sha` set to the last good commit (the
previous SUCCESS comment names it). It refuses a commit that is not on the
branch, reuses that commit's images while the registry keeps them, and
rebuilds them from the commit otherwise (the same code under a new digest).

```sh
gh workflow run deploy-dagster.yml --ref main -f sha=<full commit SHA>
```

When the workflow cannot run, roll back by hand as an owner: send the
service's traffic to its previous revision
(`gcloud run services update-traffic <service> --to-revisions <revision>=100`),
then put each labelled Job on the matching image
(`gcloud run jobs update <job> --image <image> --update-env-vars DAGSTER_CURRENT_IMAGE=<image>`
for code-server Jobs). Until the service's template and the Jobs agree again,
a plan with `images_from = "live"` fails as a deploy stopped halfway, which
keeps an apply from acting on a half-rolled-back state; the next deploy, or a
pin of the images, ends it. A pinned image (given in Terraform) lasts until
the next deploy.

### Taking it away

Set `deploy_identity = null` and apply: the pool, provider, account and every
grant are destroyed. Delete or disable the calling workflow too.

## Tearing it down

`tofu destroy` removes what the module created. Run it from the root module
you applied, with the same inputs (the `terraform.tfvars` and the generated
`*.auto.tfvars.json` files in place), in this order:

1. Stop new writes: let an `on-demand` instance scale to zero and pause the
   schedules' Cloud Scheduler jobs
   (`gcloud scheduler jobs pause <job> --location="$REGION" --project="$PROJECT"`),
   so no tick, run or wake writes to the buckets while you empty them.
2. Copy out what you want to keep, then empty the logs and state buckets,
   and a sensor bucket the root module created
   ([Empty the buckets](#empty-the-buckets-first)).
3. `tofu destroy`. Afterwards `tofu state list` prints nothing when every
   resource is gone ([Confirm in the project](#confirm-in-the-project)).
4. Delete what the module never created
   ([What is left outside Terraform](#what-is-left-outside-terraform)).

Some names stay reserved for weeks afterwards
([Names reserved after deletion](#names-reserved-after-deletion)).

### Empty the buckets first

The logs bucket and a module-created state bucket have
`force_destroy = false`, so deleting a bucket that still holds objects fails
the destroy. The state bucket holds **Dagster's run history**
(every run, its event log, schedule and sensor state): emptying it, or
destroying it, deletes that history for good. The logs bucket holds the
compute logs. Copy out what you want to keep, then:

```sh
gcloud storage rm --recursive --all-versions \
  "gs://<name_prefix>-logs-$PROJECT/**" "gs://<name_prefix>-state-$PROJECT/**" \
  "gs://<sensor bucket>/**"
tofu destroy
```

Those are the default names; `tofu output state_bucket_name` and the
`logs_bucket_name` you passed say otherwise, and `tofu output sensor_bucket_names`
lists the sensor buckets the example created (leave out a sensor bucket the
root module did not create). A root module without that output can read the
names from the generated file:
`jq -r '.bucket_sensors[].bucket' bucket_sensors.auto.tfvars.json`. A bucket that is already empty makes the command
end with "The following URLs matched no objects or files" and a non-zero exit
status. That is harmless: the other buckets are still emptied. If a destroy stops at a bucket, empty
it and run `tofu destroy` again: what was already destroyed stays destroyed.
A state bucket you passed by name (`create = false`) is not deleted: the
destroy removes only the module's grants on it, and the state stays in it.

### Confirm in the project

After the destroy, each of these should print nothing (replace
`<name_prefix>`; the image repository is yours to delete, below):

```sh
P=<name_prefix>
gcloud run services list --region="$REGION" --project="$PROJECT" --format='value(name)' | grep "$P"
gcloud run jobs list --region="$REGION" --project="$PROJECT" --format='value(name)' | grep "$P"
gcloud iam service-accounts list --project="$PROJECT" --format='value(email)' | grep "$P"
gcloud storage buckets list --project="$PROJECT" --format='value(name)' | grep "$P"   # and your sensor bucket's name
gcloud pubsub topics list --project="$PROJECT" --format='value(name)' | grep "$P"
gcloud pubsub subscriptions list --project="$PROJECT" --format='value(name)' | grep "$P"
gcloud scheduler jobs list --location="$REGION" --project="$PROJECT" --format='value(name)' | grep "$P"
gcloud artifacts repositories list --location="$REGION" --project="$PROJECT" --format='value(name)' | grep "$AR_REPO"
gcloud projects get-iam-policy "$PROJECT" --flatten='bindings[].members' \
  --format='value(bindings.role,bindings.members)' | grep "$P"
```

The custom role (`<name_prefix>_schedule_toggle`, hyphens as underscores) is
the exception: it stays listed as deleted for its reserved window
(`gcloud iam roles list --project="$PROJECT" --show-deleted`, below).

### Names reserved after deletion

Re-applying with the same `name_prefix` soon after a destroy fails where
Google Cloud keeps a deleted id reserved:

| Deleted | Created when | Reserved for | Source |
| --- | --- | --- | --- |
| Custom roles `<name_prefix>_schedule_toggle`, `<name_prefix>_deploy_list_jobs` | with `schedules` (unless `schedule_pause_role = false`); with `deploy_identity` | Undeletable for 7 days; permanently deleted 7 to 14 days after the request; the id can be used again only after that, up to 44 days after the deletion | [Creating and managing custom roles](https://cloud.google.com/iam/docs/creating-custom-roles) (read 2026-12-13) |
| Workload Identity pool `<name_prefix>-deploy` and its provider | with `deploy_identity` | 30 days, during which it can be undeleted and its id cannot be reused | [Manage workload identity pools and providers](https://cloud.google.com/iam/docs/manage-workload-identity-pools-providers) (read 2026-12-13) |

Inside that window, pick another `name_prefix`, or undelete the role or pool
(`gcloud iam roles undelete`, `gcloud iam workload-identity-pools undelete`)
and `tofu import` it. Service accounts, secrets, buckets and the Cloud Run
resources can be re-created under the same names straight away.

### What is left outside Terraform

The destroy does not touch what the module never created:

- your images, and the Artifact Registry repository that holds them (it
  bills for storage): `gcloud artifacts repositories delete "$AR_REPO" --location="$REGION" --project="$PROJECT"`;
- the bucket a sensor watches, unless you created it in this root module (the
  module only removes its notification);
- the generated `*.auto.tfvars.json` files and your `terraform.tfvars`;
- the registry credential `docker login` stored in your Docker config
  (`~/.docker/config.json`, or the `DOCKER_CONFIG` directory you used):
  `docker logout "$REGION-docker.pkg.dev"`;
- the access-token file, if you made one in step 1:
  `rm "$CLOUDSDK_AUTH_ACCESS_TOKEN_FILE" && unset CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`;
- the APIs you enabled, and the logs Cloud Logging already holds (they expire
  with its retention).

## Upgrading: moved resources

Making Cloud SQL optional put `count` on seven Cloud SQL singletons (the
generated password, both secrets and their versions, the primary SA's secret
access, and its `cloudsql.client` grant). With `cloud_sql_connection_name`
set they are the same objects at index `[0]`, and [`moved.tf`](moved.tf)
records each move, so an upgrade plans as moves only, with no destroy or
create. If your configuration creates the Cloud SQL instance itself, add
`use_cloud_sql = true` so the plan never depends on its connection name
being known (see [Running without Cloud SQL](#running-without-cloud-sql)).

One change does show in an upgrade plan: the module-created logs bucket
(when `logs_bucket_name` is unset) now sets `public_access_prevention =
"enforced"`. Unless that was already enforced on the bucket or through an
organization policy, the plan shows an **in-place update** of
`google_storage_bucket.logs[0]`, not a replacement; objects are untouched.

Upgrading from `v0.5` behind IAP, a deployment with bucket sensors in `on-demand` sees each
sensor's push wake subscription (`google_pubsub_subscription.bucket_sensor_wake`)
**destroyed** and the relay **created** (`google_workflows_workflow.bucket_sensor_relay[0]`,
`google_eventarc_trigger.bucket_sensor_relay["<name>"]`, and two grants). There
is no `moved` block: the push subscription has no counterpart in the relay
(Eventarc makes its own subscription), so nothing is the same object. No event
is lost: the pull subscription holds them, and the next wake delivers them. If
you built your own relay for this, keep it through that apply (a file then
wakes the instance twice, which is harmless), check that a file wakes the
instance through the module's relay, then remove yours. Deployments without
IAP see no change.

## Cross-project shared instances

With `manage_database = false` against an instance in another project, grant
`roles/cloudsql.client` **on the instance's project** to the primary Dagster SA
*and every per-location run-worker SA* (see `run_worker_service_account_emails`
output). The module can only grant within its own project. A missing run-worker
grant surfaces as runs stuck in STARTING with "socket: No such file or directory"
in the worker logs — the 403 appears only in the job's Cloud SQL proxy logs.

## Provider requirements

`google` and `google-beta` ≥ 7.0 (several resources — IAP, Worker Pools, the
consolidated multi-container Service — use `google-beta`), OpenTofu/Terraform
≥ 1.6.

## Support scope

The [`examples/`](examples/) are the contract: configurations materially
matching an example are supported; bespoke topologies are yours to operate.
Issues and PRs welcome.

## Origin

Extracted from the Dagster deployments behind
[gtfs-realtime-archiver](https://github.com/JarvusInnovations/gtfs-realtime-archiver)
(gtfsrt.io) and a second production data platform, where this module runs in
production. Built and maintained by [Jarvus Innovations](https://jarv.us).

## License

[Apache-2.0](LICENSE)
