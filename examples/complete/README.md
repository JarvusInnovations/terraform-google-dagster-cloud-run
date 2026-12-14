# complete

Everything this module does for a small pipeline, in one directory you copy
to start your own repository:

- **Scale to zero.** The `on-demand` topology: the webserver, the daemon and
  the code server share one Cloud Run service that runs only while someone
  uses it, and each run executes in its own Cloud Run Job.
- **No database.** Dagster keeps its runs, event log and schedule state in a
  bucket through [`dagster-gcs-storage`](https://pypi.org/project/dagster-gcs-storage/),
  an experimental backend on PyPI.
- **Google sign-in.** IAP lets in the accounts of one Google Workspace
  domain, at the service's `run.app` address and, optionally, on your own
  hostname.
- **One Dagster-native schedule**, fired by GCP-native Cloud Scheduler with
  the instance at zero, and **one GCP-native bucket sensor**, whose bucket
  wakes the instance when a file lands. Dagster-native sensors would not fire
  at zero: see the root README's
  ["How the cost at rest stays this low"](../../README.md#how-the-cost-at-rest-stays-this-low-and-what-it-costs-you).
- **Deploy on merge.** A merge to `main` builds the images and rolls them,
  with no key, through this repository's reusable workflow.

This README is the walk-through, from an empty Google Cloud project to a run
launched by a file you drop in a bucket. It depends on nothing private: this
repository at a release tag, PyPI, and the public base image the
Containerfile builds on.

**What it costs at rest:** storage only, usually under $1 a month. Nothing
runs between uses: no instance, no database, no load balancer. What remains
is the state and logs objects (a few megabytes), your images in Artifact
Registry (about $0.10 per GB a month beyond the first 0.5 GB), and Cloud
Scheduler jobs beyond the three free per billing account ($0.10 each a
month). IAP and a Cloud Run domain mapping add nothing. Each wake costs
about $0.022 for the default instance. These are list prices at the time of
writing, before any free tier; check Google's pricing pages before you quote
them, and see the root README's
["Bucket sensors"](../../README.md#bucket-sensors) and
["Schedules on Cloud Scheduler"](../../README.md#schedules-on-cloud-scheduler)
for how they add up.

**Status.** Each piece was proven on a real deployment, and the offline
checks in this repository's CI build, plan and test this directory. A
newcomer followed this walk-through on a real project without a hostname or
deploy on merge: the apply, a dropped file and a forced schedule all worked,
and what they got stuck on is fixed here. The hostname, deploy on merge and
browser sign-in have not yet been walked live; if a step does not work as
written, please open an issue.

## What is in this directory

| Path | What it is |
| --- | --- |
| `my_pipeline/definitions.py` | The code location: the `daily_report` schedule (6:00 New York time) and the `landing_files` bucket sensor (objects under `incoming/`). Each job logs one line; replace them with your pipeline |
| `pyproject.toml`, `uv.lock` | The dependencies, locked. `dagster-gcs-storage` pins Dagster to the releases it supports |
| `Containerfile` | [`kit/Containerfile`](../../kit/Containerfile), unchanged: the `webserver`, `daemon` and `code-server` images from one build |
| `deploy/dagster.yaml`, `deploy/workspace.yaml` | The Dagster instance and workspace baked into the images: bucket state, the Cloud Run run launcher, the Cloud Scheduler switch on |
| `tf/` | The Terraform root: `main.tf`, `variables.tf`, `terraform.tfvars.example`, and the two generated `*.auto.tfvars.json` files |
| `.github/workflows/deploy-dagster.yml` | Deploy on merge, calling this repository's workflow at `v0.6.0` |
| `.github/workflows/check-dagster.yml` | On a pull request, fails when a generated file is stale |

Two files come from the kit at the same tag (step 3): `cloud_scheduler.py` and
`bucket_sensor.py`, copied beside `my_pipeline/`.

## 1. Prerequisites

- A Google Cloud project with billing enabled, **in a Google Cloud
  organization**, and a Google Workspace domain for sign-in. IAP here uses
  Google's managed OAuth client, which lets in only accounts in the project's
  organization. Check: `gcloud projects describe "$PROJECT"
  --format='value(parent.type,parent.id)'` should print `organization <id>`.
  Someone outside it needs a custom OAuth client, which this example does not
  set up.
- An identity to run `tofu apply` that may create service accounts, IAM
  grants (some on the project, see the root README's
  [Project-wide grants](../../README.md#project-wide-grants)), custom roles
  (`iam.roles.create`), a Workload Identity pool, Cloud Run services, Jobs and
  domain mappings, buckets, Pub/Sub, Eventarc, Workflows and Cloud Scheduler
  resources, and act as the service accounts it creates. Owner of the project
  covers all of it.
- `gcloud` logged in as that identity (`gcloud auth login`, and
  `gcloud auth application-default login` for the Google provider). Without a
  user login, the root README's
  [token-file note](../../README.md#1-prerequisites) works for every `gcloud`
  command here too.
- `docker`, [`uv`](https://docs.astral.sh/uv/), `git`, `jq`, OpenTofu or
  Terraform ≥ 1.6, and a GitHub repository for your copy (the
  [`gh`](https://cli.github.com/) CLI is used below; the web UI works too).

Set these once, in the shell you run every later step in:

```sh
export PROJECT=<project> REGION=<region>
export AR_REPO=<new repository name> NAME_PREFIX=dagster
export DOMAIN=<your Workspace domain> GITHUB_REPO=<owner>/<name>
```

- `AR_REPO` is the Artifact Registry repository step 2 creates. Pick a name
  not already used in the project and region
  (`gcloud artifacts repositories list --location="$REGION" --project="$PROJECT"`).
- `NAME_PREFIX` prefixes every name the module creates, and it is baked into
  the images (`deploy/dagster.yaml`), so choose it now, before the first
  build. It must be 6 to 20 characters: a lowercase letter, then lowercase
  letters, digits or hyphens, not ending in a hyphen. Use a new one for a
  second instance in the same project.
- `GITHUB_REPO` is the repository you will push your copy to. To skip deploy
  on merge, leave it out: see step 7.

Pick a region where Cloud Run domain mappings are offered if you want your
own hostname (step 8): only some regions have them, so check Google's
"Mapping custom domains" page first.

## 2. Enable the APIs and create the Artifact Registry repository

The module enables no APIs. This setup needs exactly these:

| API | Needed for |
| --- | --- |
| `run.googleapis.com` | the service, the run-worker and tick Jobs, the domain mapping |
| `iam.googleapis.com` | the service accounts and the custom roles |
| `cloudresourcemanager.googleapis.com` | the project-level grants, and reading the project number for IAP |
| `artifactregistry.googleapis.com` | your images |
| `storage.googleapis.com` | the logs, state and sensor buckets, and the sensor bucket's notification |
| `cloudscheduler.googleapis.com` | the schedule's Cloud Scheduler job |
| `pubsub.googleapis.com` | the sensor's topic and subscription |
| `iap.googleapis.com` | sign-in |
| `eventarc.googleapis.com`, `workflows.googleapis.com` | the sensor's wake behind IAP (a Pub/Sub push cannot pass IAP, so an Eventarc trigger starts a small workflow that wakes the instance) |
| `iamcredentials.googleapis.com`, `sts.googleapis.com` | that workflow's token, and the deploy workflow's keyless login |

```sh
gcloud services enable run.googleapis.com iam.googleapis.com \
  cloudresourcemanager.googleapis.com artifactregistry.googleapis.com \
  storage.googleapis.com cloudscheduler.googleapis.com pubsub.googleapis.com \
  iap.googleapis.com eventarc.googleapis.com workflows.googleapis.com \
  iamcredentials.googleapis.com sts.googleapis.com --project "$PROJECT"

# The IAP service agent, which the module lets invoke the service. It may not
# exist yet in a new project, and the grant fails without it.
gcloud beta services identity create --service=iap.googleapis.com --project="$PROJECT"

gcloud artifacts repositories create "$AR_REPO" --repository-format=docker \
  --location="$REGION" --project="$PROJECT"
gcloud auth configure-docker "$REGION-docker.pkg.dev"   # with a gcloud user login only
```

Without a `gcloud` user login, skip `configure-docker` and log Docker in with
a token before the push (step 4).

## 3. Make your repository from this directory

```sh
EXAMPLE_REF=main   # the ref you read this README at: main, or a release tag that has examples/complete
git clone --depth 1 --branch "$EXAMPLE_REF" \
  https://github.com/JarvusInnovations/terraform-google-dagster-cloud-run.git
cp -r terraform-google-dagster-cloud-run/examples/complete my-pipeline && cd my-pipeline

# The kit's two modules, at the tag the module and the workflows pin (v0.6.0).
for f in cloud_scheduler.py bucket_sensor.py; do
  curl -fsSLO "https://raw.githubusercontent.com/JarvusInnovations/terraform-google-dagster-cloud-run/v0.6.0/kit/$f"
done

printf '.venv/\n.terraform/\n*.tfstate\n*.tfstate.*\n*.tfvars\ntfplan\n' > .gitignore
git init -b main
```

`examples/complete` first appeared after `v0.6.0`, so until a release
includes it, `main` is the ref that has it. Its files pin `v0.6.0`, the
release it was written against, for the module, the two workflows and the
kit's two files. When you clone a later tag that has this directory, its
files pin that tag instead; check with `grep -rn 'v0\.' tf/main.tf .github/`.

Your `NAME_PREFIX` and the deploy workflow's inputs go in now, before the
first build (`sed -i.bak` works with GNU and BSD `sed`):

```sh
sed -i.bak -e "s/dagster-run-worker-pipeline/$NAME_PREFIX-run-worker-pipeline/" \
  -e "s/^    name_prefix: dagster\$/    name_prefix: $NAME_PREFIX/" deploy/dagster.yaml
sed -i.bak -e "s|us-central1-docker.pkg.dev/my-project/dagster|$REGION-docker.pkg.dev/$PROJECT/$AR_REPO|" \
  -e "s/project: my-project/project: $PROJECT/" -e "s/region: us-central1/region: $REGION/" \
  -e "s/name_prefix: dagster\$/name_prefix: $NAME_PREFIX/" .github/workflows/deploy-dagster.yml
rm deploy/dagster.yaml.bak .github/workflows/deploy-dagster.yml.bak
grep -n -e "run-worker-pipeline" -e "name_prefix:" -e "project:" -e "region:" -e "image_repository:" \
  deploy/dagster.yaml .github/workflows/deploy-dagster.yml   # check every value
```

Then make two edits by hand:

1. **The module source**, in `tf/main.tf`: replace `source = "../../.."`
   with `source = "github.com/JarvusInnovations/terraform-google-dagster-cloud-run?ref=v0.6.0"`
   for OpenTofu, or `source = "JarvusInnovations/dagster-cloud-run/google"`
   and `version = "~> 0.6"` for Terraform (root README,
   [Module source and versions](../../README.md#module-source-and-versions)).
2. **The sensor's bucket**, in `my_pipeline/definitions.py`: set
   `LANDING_BUCKET` to a new, globally unique bucket name (`tf/main.tf`
   creates it), or to a bucket that exists (then set
   `create_sensor_buckets = false` in step 6). The name is typed only there;
   the plan fails while it is still the placeholder `my-landing-bucket`.

The state of `tofu` lives in `tf/terraform.tfstate` on your machine in this
walk-through. For anything you keep, add a
[`gcs` backend](https://opentofu.org/docs/language/settings/backends/gcs/)
to `tf/main.tf` before the first apply.

The deploy workflow finds the service and Jobs by these names and the
module's labels, so its inputs must match `tf/terraform.tfvars` (step 6); it
fails before it changes anything when they disagree. `deploy/workspace.yaml`
needs no edit for the location key `pipeline`.

## 4. Build, check and push the first images

The deploy workflow builds every image after this. The first set you build
by hand, because the first apply needs images to run:

```sh
export REGISTRY=$REGION-docker.pkg.dev/$PROJECT/$AR_REPO
export TAG=bootstrap-$(date +%Y%m%d-%H%M%S)

docker build -f Containerfile --target webserver   -t "$REGISTRY/webserver:$TAG" .
docker build -f Containerfile --target daemon      -t "$REGISTRY/daemon:$TAG" .
docker build -f Containerfile --target code-server -t "$REGISTRY/code-server:$TAG" .
```

The image names `webserver`, `daemon` and `code-server` are the ones the
deploy workflow pushes too.

**Check the images before you push them.** A Cloud Run revision that fails at
start costs a slow failed apply; the same failure shows here in seconds. This
is the check this repository's CI runs on this directory. The state bucket is
a local storage emulator, [fake-gcs-server](https://github.com/fsouza/fake-gcs-server),
because the code server reads its storage at start. Your Application Default
Credentials only let the other Google clients be built; nothing reaches
Google Cloud:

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

# 1. Every image loads the instance (catches a class dagster.yaml names that the image cannot import).
for image in webserver daemon code-server; do
  docker run --rm --network dagster-check "${check_env[@]}" "$REGISTRY/$image:$TAG" \
    dagster instance info >/dev/null && echo "$image: ok"
done

# 2. Each image starts with the command the module gives it, sharing one network as in the service.
docker run -d --name check-code-server --network dagster-check "${check_env[@]}" "$REGISTRY/code-server:$TAG" \
  dagster api grpc --host 0.0.0.0 --port 3030 --module-name my_pipeline.definitions
docker run -d --name check-webserver --network container:check-code-server "${check_env[@]}" \
  "$REGISTRY/webserver:$TAG" dagster-webserver --host 0.0.0.0 --port 3000
docker run -d --name check-daemon --network container:check-code-server "${check_env[@]}" \
  "$REGISTRY/daemon:$TAG" dagster-daemon run
sleep 30
docker exec check-code-server dagster api grpc-health-check --port 3030
docker exec check-webserver python -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:3000/server_info').read())"
docker ps --filter name=check-daemon --format '{{.Names}} {{.Status}}'   # still Up
docker logs check-daemon 2>&1 | tail -20
curl -s "http://127.0.0.1:4443/storage/v1/b/check/o?prefix=dagster/" | grep -o '"name":"[^"]*"'   # Dagster's state, in the bucket
docker rm -f check-code-server check-webserver check-daemon check-gcs && docker network rm dagster-check
```

Expect `ok` three times, `gRPC connection successful`, the Dagster version
from `/server_info`, the daemon still `Up`, and heartbeat objects under
`dagster/daemons/heartbeats/`. If the daemon starts before the code server
serves, its log shows a gRPC `UNAVAILABLE ... Connection refused` traceback
for `127.0.0.1:3030`. That is expected: the daemon keeps running and
connects once the code server is up (seen with the code server's start
delayed by 25 seconds: the daemon stayed up and all five heartbeats landed).
The bucket sensor stays off here (no Pub/Sub subscription is set outside
Cloud Run), so it logs nothing.

Then push. Without a `gcloud` user login (you skipped `configure-docker` in
step 2), log Docker in with an access token first. If `configure-docker` was
ever run on this machine, it left a `credHelpers` entry for this host in
`~/.docker/config.json`, Docker keeps using that helper, and the push fails
with "error getting credentials": remove the entry, or use a separate
`DOCKER_CONFIG` directory (root README,
[step 5](../../README.md#5-build-and-push-the-images)).

```sh
# Without a gcloud user login only:
gcloud auth application-default print-access-token \
  | docker login -u oauth2accesstoken --password-stdin "https://$REGION-docker.pkg.dev"

for image in webserver daemon code-server; do docker push "$REGISTRY/$image:$TAG"; done
```

## 5. Export the schedule and the sensor

From the code-server image you built, into `tf/`:

```sh
cd tf
for kit in cloud_scheduler:schedules bucket_sensor:bucket_sensors; do
  docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/out" -w /opt/dagster \
    "$REGISTRY/code-server:$TAG" \
    python -m "${kit%%:*}" export --module my_pipeline.definitions \
    --code-location pipeline --out "/out/${kit#*:}.auto.tfvars.json"
done
```

This rewrites `schedules.auto.tfvars.json` and `bucket_sensors.auto.tfvars.json`,
which `tofu` loads on its own. The sensor's file now names your bucket. They
are generated: re-run the export after changing a schedule or sensor, and
never edit them. On a pull request, `check-dagster.yml` fails when they are
stale.

## 6. Apply, once with the images given

```sh
cp terraform.tfvars.example terraform.tfvars   # then set every value in it
tofu init
tofu plan -concise -out=tfplan
tofu apply tfplan
```

In `terraform.tfvars`: `project_id`, `region` and `name_prefix` (your
`NAME_PREFIX`); `iap_allowed_domain` (your `DOMAIN`);
`artifact_registry_repository` (your `AR_REPO`); `github_repository` (your
`GITHUB_REPO`), which the deploy identity admits; and the three images.
`terraform.tfvars` cannot read shell variables, so print the image lines and
paste them in:

```sh
for image in webserver daemon code-server; do
  printf '%-17s = "%s"\n' "$(echo "${image}_image" | tr - _)" "$REGISTRY/$image:$TAG"
done
```

Leave `hostname` commented out for now (step 8).

**Without deploy on merge**, set `github_repository = null` (or delete the
line): the module then creates no deploy identity, step 7 does not apply,
and you move images with `tofu apply` instead (root README,
["Images move with your deploys"](../../README.md#images-move-with-your-deploys--dont-apply-with-stale-pins)).
Keep the three image lines in `terraform.tfvars` in that case and change them
on each deploy, since nothing else rolls the images.

What to expect, with one schedule and one bucket sensor whose bucket this
root creates: a real plan with no hostname and no deploy identity counted
**39 to add**. The deploy identity adds 12 and a hostname 2 (counted from
the offline, mocked plan), so 51 for this directory as shipped and 53 with a
hostname. Among them: the service named `<name_prefix>`, the run-worker Job
`<name_prefix>-run-worker-pipeline`, the tick Job `<name_prefix>-tick-pipeline`
and its Cloud Scheduler job, the sensor's bucket, topic, notification and
subscription, the Eventarc trigger and the workflow that wake the instance
behind IAP, the state and logs buckets, the deploy identity's pool, provider
and account, the service accounts and their grants.

Right after the APIs are enabled, Eventarc has refused the trigger with a 403
naming Pub/Sub for a few minutes, and the relay's token grant has taken about
three minutes to take effect. If the first apply stops there, apply again
(root README, ["Bucket sensors"](../../README.md#bucket-sensors)).

**Then delete the three image lines from `terraform.tfvars`.** From now on
each plan reads the images that run (`images_from = "live"` in `main.tf`), so
a plan never rolls back what the deploy workflow rolled. This works with or
without the deploy identity:

```sh
tofu plan -concise    # no resource change; only the images output, "given" -> "live"
tofu apply -concise   # changes no resource; it records the outputs
tofu output images    # each image's source: "live"
```

`tofu output` reads the state, so it shows `live` only after that apply.

## 7. Deploy on merge

Skip this step if you set `github_repository = null` in step 6; delete
`.github/workflows/deploy-dagster.yml` from your copy too.

Commit everything, push it to `GITHUB_REPO`, and give the workflow its two
repository variables from the outputs:

```sh
cd ..   # the repository root
git add . && git commit -m "Start from the complete example"
gh repo create "$GITHUB_REPO" --private --source=. --push   # or push to one that exists
gh variable set DAGSTER_DEPLOY_WIF_PROVIDER --repo "$GITHUB_REPO" \
  --body "$(tofu -chdir=tf output -raw deploy_workload_identity_provider)"
gh variable set DAGSTER_DEPLOY_SERVICE_ACCOUNT --repo "$GITHUB_REPO" \
  --body "$(tofu -chdir=tf output -raw deploy_service_account_email)"
```

Run the workflow once by hand for the commit that runs now, and wait for it:

```sh
gh workflow run deploy-dagster.yml --repo "$GITHUB_REPO" --ref main
gh run watch --repo "$GITHUB_REPO"   # pick the run it started
```

Its summary should say SUCCESS: it built the three images for that commit,
rolled the service and both Jobs to them, and the sign-in check found the
`run.app` address sending a browser to Google sign-in. From now on every merge to
`main` that touches the pipeline, `deploy/`, the Containerfile or the lock
deploys the same way, and comments on the merged pull request. To roll back,
run it with `-f sha=<last good commit>` (root README,
[Rollback](../../README.md#rollback)).

A merge that changes a schedule or a sensor rolls the new code, but the Cloud
Scheduler job, the bucket's notification and the rest are Terraform's: after
the merge, `tofu plan` and `tofu apply` in `tf/` with the committed
`*.auto.tfvars.json`. A merge that changes nothing but `tf/` deploys nothing.

The deploy identity admits only `.github/workflows/deploy-dagster.yml` on the
branches in `deploy_branches`, on a push or a manual run; what it can and
cannot do is in the root README's
["The deploy identity"](../../README.md#the-deploy-identity).

## 8. Your own hostname (optional)

Without one, the UI is the service's `run.app` address, behind the same
sign-in (`tofu -chdir=tf output -raw dagster_url`). To put it on, say,
`dagster.example.com`:

1. **Verify the domain.** Cloud Run maps a hostname only for an identity
   that has verified its domain in Google Search Console, and the identity
   that runs `tofu apply` must be one. `gcloud domains list-user-verified`
   lists yours; `gcloud domains verify example.com` opens Search Console,
   which gives a TXT record to add. When `tofu` runs as a service account,
   add that account as an owner in Search Console.
2. **Apply.** Set `hostname = "dagster.example.com"` in `terraform.tfvars`,
   then plan and apply in `tf/` as in step 6: it adds the domain mapping and
   a plan-time guard (a hostname without `iap_allowed_domain` fails the
   plan).
3. **Add the DNS record** Cloud Run asks for. For a subdomain it has been one
   `CNAME` to `ghs.googlehosted.com.`, but take the value it gives:

   ```sh
   gcloud beta run domain-mappings describe --domain=dagster.example.com \
     --region="$REGION" --project="$PROJECT" --format='yaml(status.resourceRecords)'
   ```

4. **Wait for the certificate.** Google says a domain mapping's certificate
   usually takes about 15 minutes and can take up to 24 hours; the
   `describe` command above shows its progress.
5. **Tell the deploy workflow**, so its sign-in check covers the hostname too:
   `gh variable set DAGSTER_URL --repo "$GITHUB_REPO" --body https://dagster.example.com`.

Cloud Run domain mappings are a Google preview, not recommended for
production because of latency. A global external Application Load Balancer
is the supported alternative, with IAP left on the service, but it bills its
forwarding rule by the hour whether anyone uses Dagster or not, which would
be the largest cost at rest by far; this example does not build one.

## 9. Sign in

Open `tofu -chdir=tf output -raw dagster_url` in a browser and sign in with
an account in `DOMAIN`. The first request wakes the instance: allow a cold
start of a minute or two. You should see the `pipeline` code location, the
`daily_report` schedule and the `landing_files` sensor, both running.

To let in more accounts than the domain, grant
`roles/iap.httpsResourceAccessor` on the service, from the console's IAP page
or with `google_iap_web_cloud_run_service_iam_member` in `tf/` (accounts
outside the organization need a custom OAuth client, as in step 1).

**Without a browser.** Behind IAP an ID token does not get you in, so a
script can check the gate and the logs, not the UI itself. A request with no
credentials must be sent to Google sign-in, and it wakes nothing:

```sh
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' "$(tofu -chdir=tf output -raw dagster_url)/"
# 302 https://accounts.google.com/...
```

The service's logs show the rest while the instance is up: the code server
loaded the definitions, and the daemon evaluates the sensor about every 30
seconds (which means the `pipeline` location loaded and `landing_files` is
on). `daily_report` shows in the tick Job's log when it fires (step 10).

```sh
LOGS=(--project="$PROJECT" --billing-project="$PROJECT" --freshness=1h --format='value(timestamp,textPayload)')
SERVICE='resource.type="cloud_run_revision" AND resource.labels.service_name="'"$NAME_PREFIX"'"'
gcloud logging read "${LOGS[@]}" --limit=1 "$SERVICE AND \"Started Dagster code server for module my_pipeline.definitions\""
gcloud logging read "${LOGS[@]}" --limit=3 "$SERVICE AND \"Checking for new runs for sensor: landing_files\""
```

`--billing-project` matters when `gcloud` uses Application Default
Credentials or a token file: Cloud Logging's read quota is then charged to
the credentials' quota project, which may be another project shared with
other tools, and a `429 RESOURCE_EXHAUSTED` naming that other project means
exactly this. The flag charges `PROJECT` instead. Every log command below
carries it.

## 10. Try it

**Wait until the instance is at zero.** Cloud Run keeps an idle instance for
up to 15 minutes after its last request, and any request restarts that
window, so stop polling the service. It is at zero when the daemon's
shutdown line is newer than your last request (in the walk-through it came
15 minutes and 6 to 8 seconds after it):

```sh
gcloud logging read "${LOGS[@]}" --limit=1 "$SERVICE AND \"Received interrupt, shutting down daemon threads\""
gcloud logging read --project="$PROJECT" --billing-project="$PROJECT" --freshness=1h --limit=3 \
  --format='value(timestamp,httpRequest.requestUrl)' "$SERVICE AND log_id(\"run.googleapis.com/requests\")"   # your last requests
```

Then copy any file under `incoming/` in your bucket:

```sh
gcloud storage cp ./some-file "gs://<LANDING_BUCKET>/incoming/"
```

The bucket's notification goes to the sensor's topic; behind IAP an Eventarc
trigger starts the wake workflow (`<name_prefix>-wake`), which wakes the
instance; the daemon evaluates `landing_files`, and one run of `ingest_file`
launches in the run-worker Job. In the walk-through the run succeeded 53.5
seconds after the upload began. A redelivered event launches no second run.
To see each part:

```sh
gcloud workflows executions list "$NAME_PREFIX-wake" --location="$REGION" --project="$PROJECT" --limit=3
gcloud run jobs executions list --job="$NAME_PREFIX-run-worker-pipeline" --region="$REGION" --project="$PROJECT"
gcloud logging read "${LOGS[@]}" --limit=3 \
  'resource.type="cloud_run_job" AND resource.labels.job_name="'"$NAME_PREFIX"'-run-worker-pipeline" AND "ingesting gs://"'
```

`daily_report` fires at 6:00 New York time without waking anything until its
run is queued. To fire it now, run its Cloud Scheduler job by hand:

```sh
gcloud scheduler jobs run \
  "$(tofu -chdir=tf output -json schedule_scheduler_job_names | jq -r '.daily_report[0]')" \
  --location="$REGION" --project="$PROJECT"
```

The tick Job fires the latest due 6:00 not yet fired, queues one run and wakes
the instance through IAP (in the walk-through the run succeeded 49.6 seconds
after the trigger). The run logs
`daily report: launched by schedule daily_report for <time>`, with the
scheduled time in UTC: 6:00 New York time shows as `T11:00` in winter (`T10:00`
in summer). Forced between midnight and 6:00 New York time, it fires the
previous day's 6:00. A second forced run before the next 6:00 launches
nothing, which is not a failure (root README,
[Schedules on Cloud Scheduler](../../README.md#schedules-on-cloud-scheduler)).

```sh
gcloud run jobs executions list --job="$NAME_PREFIX-tick-pipeline" --region="$REGION" --project="$PROJECT"
gcloud logging read "${LOGS[@]}" --limit=3 \
  'resource.type="cloud_run_job" AND resource.labels.job_name="'"$NAME_PREFIX"'-run-worker-pipeline" AND "daily report: launched by schedule"'
```

## 11. Tear it down

From `tf/`, with the same `terraform.tfvars` and `*.auto.tfvars.json` files in
place. The root README's [Tearing it down](../../README.md#tearing-it-down)
explains each step.

1. **Stop deploys** (with deploy on merge):
   `gh workflow disable deploy-dagster.yml --repo "$GITHUB_REPO"`.
2. **Stop new writes**: let the instance scale to zero (step 10's check) and
   pause the schedule's Cloud Scheduler job:

   ```sh
   gcloud scheduler jobs pause \
     "$(tofu output -json schedule_scheduler_job_names | jq -r '.daily_report[0]')" \
     --location="$REGION" --project="$PROJECT"
   ```

3. **Empty the buckets.** The state bucket holds Dagster's run history, and
   emptying it deletes that for good; copy out what you want to keep first.
   The names come from the outputs (the sensor bucket only if this root
   created it). A bucket that is already empty makes the command end with
   "matched no objects" and a non-zero exit; the others are still emptied.

   ```sh
   buckets=("gs://$(tofu output -raw state_bucket_name)/**" "gs://$(tofu output -raw logs_bucket_name)/**")
   for b in $(tofu output -json sensor_bucket_names | jq -r '.[]'); do buckets+=("gs://$b/**"); done
   gcloud storage rm --recursive --all-versions "${buckets[@]}"
   ```

4. **Destroy**, then check that the state is empty (in the walk-through:
   `Destroy complete! Resources: 39 destroyed.`):

   ```sh
   tofu destroy -concise
   tofu state list   # prints nothing
   ```

   The root README's [Confirm in the project](../../README.md#confirm-in-the-project)
   lists every resource kind by name prefix.
5. **Delete what Terraform never created**: the DNS record from step 8, if
   you added one; the Artifact Registry repository and the images in it;
   the two repository variables; and the local images. The root README's
   [What is left outside Terraform](../../README.md#what-is-left-outside-terraform)
   has the rest (the Docker credential, the token file).

   ```sh
   gcloud artifacts repositories delete "$AR_REPO" --location="$REGION" --project="$PROJECT"
   gh variable delete DAGSTER_DEPLOY_WIF_PROVIDER --repo "$GITHUB_REPO"
   gh variable delete DAGSTER_DEPLOY_SERVICE_ACCOUNT --repo "$GITHUB_REPO"
   docker rmi "$REGISTRY/webserver:$TAG" "$REGISTRY/daemon:$TAG" "$REGISTRY/code-server:$TAG"
   ```

The custom role `<name_prefix>_schedule_toggle` stays listed as deleted, and
with deploy on merge the Workload Identity pool (`<name_prefix>-deploy`) and
the second custom role do too: their ids stay reserved for weeks, so applying
again under the same `name_prefix` in that window fails (root README,
[Names reserved after deletion](../../README.md#names-reserved-after-deletion)).

## Changing it

- **Your pipeline.** Replace the two jobs in `my_pipeline/definitions.py`,
  add dependencies with `uv add`, and merge: the workflow deploys it. Keep
  the code location key `pipeline`, or change it in `tf/main.tf`,
  `deploy/workspace.yaml`, `deploy/dagster.yaml` and both workflows together.
- **More schedules or sensors.** Declare them in Python, re-run step 5, merge,
  then `tofu apply`.
- **Upgrading.** Move the module's `?ref=`, the two workflows' `@v0.6.0` and
  the kit's two files to the same new tag together, and read that release's
  notes and README first.
