---
status: done
pr: 14
depends: []
specs:
  - specs/deployment-kit.md
  - specs/architecture.md
awaits: []
issues: []
---

# Plan: Fixes from a newcomer's walk-through

## Scope

A newcomer with only this public repository tried to stand up the headline
setup (on-demand, no SQL database, one schedule, one bucket sensor), first
offline and then in a real project, and logged every place they got stuck.
This plan fixes what that walk-through found in the kit, the examples and the
README.

In scope:

- Two kit defects that stop a deployment from starting, each with a CI check
  that would have caught it.
- The kit's export file mode, and the documented export commands.
- Example inputs that defaulted to a placeholder image.
- README: module source for Terraform and OpenTofu and which version it
  describes; one quick start for the headline setup; the unpublished storage
  backend said plainly; the sensor bucket's lifecycle; every project-wide
  grant; the environment variables the module sets; teardown.

Out of scope: changing the module's grants or environment (follow-ups below),
and publishing the storage backend
([`storage-package-release`](storage-package-release.md)).

## What the walk-through found

- **Blockers in the kit.** With the scheduler switch on, `dagster-webserver`,
  `dagster-daemon` and the run worker's `dagster api execute_run` could not
  import `cloud_scheduler` (console scripts do not put the working directory
  on `sys.path`). `dagster-webserver` and `dagster-daemon run` found no
  `workspace.yaml` in their working directory (the kit put it only in
  `DAGSTER_HOME` and the module passes no `-w`), so the first apply failed
  the service's startup probe.
- **Blocker in the docs.** The documented export commands ran the container
  as root, and the export wrote `0600` files: `tofu` could not read them.
- **Blocker outside this repo.** The bucket-state backend is not published.
- **Traps.** Examples defaulted `code_locations` to a placeholder image; the
  README said "not yet on the Terraform Registry" (it is) and gave a short
  source that OpenTofu cannot resolve; the sensor's bucket had no stated
  lifecycle; `roles/run.developer` on the project was not mentioned outside
  the deploy identity; nothing on teardown; `DAGSTER_STATE_PREFIX` absent
  without a prefix; the proxy command assumed the default `name_prefix`;
  consolidated-starter's `uv add` lacked `dagster-postgres` and
  `dagster-contrib-gcp`.
- **Slowdowns.** The steps were spread over four documents; APIs scattered;
  no local image check; `docker push` through gcloud's helper without a user
  login.

## Implements

- [specs/deployment-kit.md](../specs/deployment-kit.md), Container image: the
  build context root on `PYTHONPATH`; `workspace.yaml` in the working
  directory; CI builds and starts the targets.
- [specs/architecture.md](../specs/architecture.md), CI: the kit image check.

## Approach

1. Reproduce each kit defect locally by building the targets from a
   consumer-shaped context, then fix it in `kit/Containerfile` without
   changing the module's container args (no consumer revision rolls).
2. CI job `kit-image`: builds the three targets from the example's package
   with the scheduler switch on and a locked fixture project
   (`kit/tests/image/`), runs `dagster instance info` in each, then starts
   each with the module's command and waits until it serves.
3. Exports `chmod 0644` before `os.replace`; tests for the mode.
4. Examples: `code_locations` required; ondemand-no-sql also requires
   `region`, takes `name_prefix` and ships `terraform.tfvars.example`, which
   CI's offline plan uses as given.
5. README and example README changes, each as its own commit.

## Validation

- [x] Before the fix, `dagster instance info` fails in all three targets with "Couldn't import module cloud_scheduler"; after it, it succeeds in all three
- [x] Before the fix, `dagster-daemon run` and `dagster-webserver` exit at start with "No arguments given and no [tool.dagster] block in pyproject.toml found"; after it, the webserver serves `/server_info`, the code location loads over GraphQL and the daemon keeps running
- [x] The CI `kit-image` steps, run locally, pass on the fixed Containerfile and fail on each previous one
- [x] Kit pytest passes (`uv run --locked pytest`, 88 tests); the new mode tests fail without the fix
- [x] `tofu fmt -check -recursive`, `tofu validate` at the root and in each example, `tofu test` at the root and in `examples/ondemand-no-sql`, the deploy script tests and the offline plan checks pass
- [x] `tofu init` with the short registry source fails against registry.opentofu.org and the Git source with `?ref=v0.5.0` succeeds (scratch directory, deleted)
- [x] The example creates the sensor bucket from the exported name, refuses the placeholder, and plans 32 resources as shipped (mocked `tofu test -verbose`)
- [x] A forced tick on a fresh deployment fires the latest due cron time once (kit test)
- [x] The same-root sensor bucket pattern plans, and `tofu graph` shows the module's `bucket_sensors` input depending on the bucket
- [x] No private identifiers in the diff, commit messages or PR body
- [x] A fresh newcomer walk-through, with public material only, reaches a working deployment with no detour (two runs together: see Notes, "Closing evidence")

## Risks / unknowns

- **The CI image check is the slowest job.** It builds three images (a
  shared base layer) and starts them; minutes, not seconds.
- **The fixture lock ages.** `kit/tests/image/uv.lock` pins the versions the
  check builds with; refresh it with the kit's own lock.

## Notes

- The walk-through's STUCK entry left alone: publishing to the OpenTofu
  registry (a maintainer action; the README documents the Git form).
- The backend was published while this PR was open (`dagster-gcs-storage`
  0.1.0 on PyPI), so [`storage-package-release`](storage-package-release.md)
  was done on this same branch and PR: one PR carries the whole newcomer
  path. That resolves the walk-through's backend entries (the backend, its
  `storage:` block, the Dagster version clash, the vendored wheel), and the
  "not published yet" notes this branch had added to the README and the
  example are gone.
- The walk-through's phase 2 and 3 entries, as handled here:
  - Image check before push: with bucket state the code server reads its
    storage at start and gives up after 120 s against the closed-port
    emulator the README first suggested, so the snippet now starts
    fake-gcs-server and creates the bucket; run as written against images
    built from the fixture, it passed.
  - Checking Dagster from a script: already covered by the quick start's
    "Open the UI" (an ID token to `/server_info` and `/graphql`, with the
    warning that each request wakes the instance and restarts its idle
    window); nothing added.
  - A forced Cloud Scheduler run: "Schedules on Cloud Scheduler" says it
    fires the latest past cron time not yet fired, so a second forced run
    before the next cron time launches nothing; step 9 points there.
  - The tick's alembic INFO lines did come from the kit: the tick configures
    the root logger at INFO. It now sets the `alembic` logger to WARNING;
    the CLI tick test asserts no `INFO alembic` line (it failed before), and
    CI's bucket-state image check asserts the same of the real tick.
  - Teardown: "Tearing it down" gives the order (stop writes, copy out and
    empty the buckets, destroy, delete what the module never created) and
    says that emptying or destroying the state bucket deletes Dagster's run
    history. No `force_destroy` input in this PR (a follow-up in
    `storage-package-release`).
- A second walk-through from this branch, public material only, reached a
  clean plan and apply with no blocker. Its friction, as handled here:
  - Release wording: the README is written for `v0.6.0`, the release this
    PR becomes (`~> 0.6`, `?ref=v0.6.0`, the kit cloned at the tag); the
    top note holds on any branch or tag, and the `(unreleased)` marks of
    what ships in it are gone. The tag is cut after the merge, not here.
  - The sensor's bucket: `examples/ondemand-no-sql/main.tf` creates one
    bucket per name in the exported JSON (`create_sensor_buckets`, default
    on), so the name is typed once, in the decorator, and passes it to the
    module through a `locals` map. There is nothing left for the JSON and
    the tfvars to agree on; instead a precondition refuses the
    definitions' placeholder `my-landing-bucket`. The mocked test covers
    the placeholder, an existing bucket and a created one; `tofu graph`
    shows the module's `bucket_sensors` input depending on the bucket.
  - Expected plan: 32 to add for the example as shipped (from the mocked
    plan; the live test's plan said the same), 31 without the bucket.
  - Image tag: a date tag on every build; `git rev-parse` in a directory
    that is not its own repository returned the enclosing one's commit.
  - No user login: `--access-token-file` / `CLOUDSDK_AUTH_ACCESS_TOKEN_FILE`
    checked against gcloud 593's own help and `gcloud config get`; a
    process substitution worked here for one command but failed in the
    walk-through, so the README asks for a real file. An ID token from a
    user's ADC refresh (google-auth) is the fourth way to the UI.
  - Checking without the UI: Job executions (gcloud and REST), Logging
    filters, and the wait after an apply (Cloud Run starts the new
    revision's instance and keeps an idle one up to 15 minutes, with no
    setting). The commands were run read-only against an unrelated project
    to check their syntax. The live run then found the instance-count
    metric unreliable for "at zero" (minutes of lag, 0 through a whole
    wake, an idle instance reported `active`), and the daemon's shutdown
    line reliable (15 minutes after the last request, twice), so the box
    now uses the line: `Received interrupt, shutting down daemon threads...`
    and `Code server was interrupted`, both read from Dagster 1.13.33's
    source (`_daemon/controller.py`, `_cli/api.py`). Step 9 also says a
    forced run after midnight New York fires the previous day's 6:00.
  - Teardown, from the live run: a `jq` fallback for the sensor bucket
    names where a root module lacks `sensor_bucket_names`, and a "Confirm
    in the project" list by `name_prefix` (each command run read-only
    against an unrelated project), with the custom role left listed as
    deleted for its reserved window.
  - A first forced schedule run fires the latest due cron time once: a
    new kit test proves it. `iamcredentials` and Token Creator (which
    Owner lacks, read from the role) are stated for the impersonation
    option. `AR_REPO`, `labels`, `tofu plan -concise -out`, `curl -s`.
  - Not added: a REST or Terraform form of `gcloud services enable`; the
    access token file covers it.
- A third walk-through (public material only) reached a saved plan of 32
  with no detour. Its friction, as handled here: `configure-docker` is for
  a user login only (step 5's `docker login` otherwise, before the push);
  the token-file paragraph comes before the first `gcloud` command; step 8
  gives the `add-iam-policy-binding` command and says a browser needs Cloud
  Shell or IAP without a user login, and the ADC ID token is stated as
  observed, not promised; Logging and Monitoring are named for the checks;
  the sensor bucket joins the teardown's `rm`, whose "matched no objects"
  error on an empty bucket was checked harmless against fake-gcs-server
  (exit 1, the other buckets still emptied); the Docker credential and the
  token file are listed as leftovers.
- OpenTofu can also fetch from the Terraform Registry with the explicit host
  (`registry.terraform.io/JarvusInnovations/dagster-cloud-run/google`); the
  README does not suggest it, because that registry's terms address use with
  Terraform.

### Closing evidence (2026-12-13 and 14)

The box is ticked on two fresh runs taken together, each by an agent that had
only this branch, the public package index and public documentation.

- **A real deployment from public material only.** The second walk-through
  applied the example as a temporary second deployment in an existing project:
  32 resources in under two minutes with no error and no retry, the backend
  installed from the package index. With the instance at zero, one file woke it
  and Dagster recorded one sensor tick and one run, SUCCESS 52 s after the
  upload. With the instance at zero again, one forced Cloud Scheduler run gave
  one tick Job execution, one wake and one run, SUCCESS in 51 s. The instance
  returned to zero 15 minutes after the last request both times. It was then
  torn down by this README's teardown section as written: 32 destroyed in one
  pass, and every listing by name prefix came back empty except the custom
  role, shown as deleted. That run still logged nine detours or guesses, all
  in documentation, and each was then fixed here.
- **No detour to a plan after those fixes.** A third fresh walk-through followed
  the corrected quick start to a saved plan (32 to add, the count the README
  states) with no detour and no guess through the apply step. Its six notes on
  the steps after that (UI access, checks without the UI, teardown) were fixed
  afterwards, along with the second run's last three.
- **What this does not show:** one unbroken run from the final text through
  apply, proof and teardown with nothing logged at all. The final wording of
  the at-zero check and the teardown additions was syntax-checked, not
  re-walked by a newcomer.

## Follow-ups

- Tracked as: [`narrow-run-developer`](narrow-run-developer.md) (planned) —
  replace the primary account's project-wide `roles/run.developer` with
  grants on the instance's own Jobs, if the run launcher allows.
- Not needed: always setting `DAGSTER_STATE_PREFIX` when `state_bucket` is
  set. The backend's `prefix` is optional, so the kit's bucket-state
  template reads the variable and says to delete its `prefix` lines without
  a prefix; the module is unchanged and no revisions roll.
- Tracked as: maintainer decision — list the module on the OpenTofu registry.
