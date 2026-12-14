# Architecture

## What this is

A Terraform module that deploys open-source Dagster on Google Cloud Run — fully
serverless: no GKE cluster, no VMs. It is the extraction of a module that ran (as
vendored copies) inside two production repos:

- `JarvusInnovations/gtfs-realtime-archiver` — `tf/modules/dagster/` (origin; adds
  consolidated mode via PR #67)
- a second production data platform (private repo) — vendored copy that added
  private-ingress + reverse-proxy mode, `--path-prefix`, and per-SA HMAC keys

The published module is the superset of both, with consumer-specific naming
generalized (see [principles: generic over project-named](principles.md#generic-over-project-named)).

## Components deployed

| Component | Cloud Run shape | Notes |
| --- | --- | --- |
| Dagster webserver | Service | ingress posture per `module-interface.md` |
| Dagster daemon | Worker Pool | singleton; always-allocated CPU by design |
| Code server(s) | Service per code location | internal gRPC, port 3030 |
| Run workers | Job per code location | launched per-run by `dagster-contrib-gcp`'s `CloudRunRunLauncher` |
| Run/event storage | Cloud SQL Postgres (optional) or a consumer-chosen backend, e.g. one keeping state in a GCS bucket | Unix-socket mount `/cloudsql/...` when Cloud SQL is used; see `module-interface.md` "Run storage" |
| Secrets | Secret Manager | instance config + per-location grants |

In `consolidated` mode the webserver, daemon, and single code server collapse into
one multi-container Service (see `module-interface.md`).

## Repo structure

Terraform Registry standard module layout:

```
main.tf, variables.tf, outputs.tf, versions.tf, ...   # module at repo root
examples/
├── complete/                # the one the README leads with: a whole consumer repository
│                            #   (pipeline, Containerfile, deploy/, tf/, deploy-on-merge caller)
├── consolidated-starter/    # minimal single-location starter (the cost-floor rung)
├── ondemand-no-sql/         # on-demand, no SQL database, state bucket (nothing at rest)
├── split-production/        # full split topology, IAP ingress
└── private-proxy/           # split, private ingress behind a proxying service
tests/                       # offline `tofu test` suites (mocked providers)
kit/                         # deployment kit (incl. bucket_sensor.py + tests/) — see specs/deployment-kit.md
.github/workflows/deploy.yml # reusable deploy workflow, called from a consumer's repo
.github/actions/             # build, roll, export-check: the pieces deploy.yml is made of
specs/  plans/               # specops
```

`examples/complete/` is the example the README's "start here" points at, and
the only one laid out as the consumer's own repository rather than a Terraform
root alone: copied whole, it is a project that deploys. It combines the
headline pieces: `on-demand` with no SQL database (`dagster-gcs-storage` from
PyPI and a state bucket), Google sign-in through IAP with an optional custom
hostname, one Dagster-native schedule fired by GCP-native Cloud Scheduler, one
GCP-native bucket sensor, and deploy on merge through a caller of `.github/workflows/deploy.yml` pinned at a release
tag (an example file inside the directory, not a workflow of this repository).
Its Terraform root is `examples/complete/tf/`. It depends on nothing private:
this repository, PyPI and public base images. Its README is the walk-through
from an empty project to a run launched by a dropped file.

## Deploy workflow and actions

The repo ships the deploy half as well as the infrastructure half, under the same
tag, because the two break together: the workflow finds resources by labels and
names the module creates.

- `.github/workflows/deploy.yml` is a **reusable workflow** (`workflow_call`). A
  consumer's own short workflow calls it on a merge with the project, region,
  image repository, instance `name_prefix`, Containerfile path, build context and
  the two `deploy_identity` outputs. It logs in without a key, builds the images,
  rolls the service and every Job found by the `dagster-deployment`,
  `dagster-image` and `dagster-code-location` labels to them by digest, verifies,
  and reports on the merged pull request. Dispatched with an older commit it
  rolls back, reusing that commit's images when the registry still has them. It
  never runs `tofu` and never reads a secret.
- Three **composite actions** it is built from, usable alone by a consumer with a
  different pipeline shape: `build`, `roll`, and `export-check`, which runs the
  kit's schedule and bucket sensor exports on a pull request and fails when the
  committed `*.auto.tfvars.json` differs from a fresh export.
- A consumer pins the workflow and the module at the same tag. The workflow
  fails before it changes anything when the labels it needs are missing (a
  module older than the workflow).
- The workflow's script has unit tests that run in CI without Google credentials.

## Provider posture

- Cloud Run Worker Pools and multi-container features require `google-beta`; the
  module pins provider version ranges and documents the beta dependency in README.
- Provider version bumps are validated by CI plans of every example before release
  (see [principles: production deployments are the test bed](principles.md#production-deployments-are-the-test-bed)).

## CI

Every PR runs: `tofu fmt -check -recursive`, `tofu validate` at root and in each
example's Terraform root, `tofu test` (offline, mocked providers, under `tests/` and any
example's `tests/`), the kit's Python tests (`kit/tests/`, Google clients
faked, on the lock's Dagster and on the oldest Dagster the kit supports), a
build of the kit's image targets that loads the Dagster instance in each with
the kit's scheduler switched on and starts each as the module does (once with
the Cloud SQL template's storage dropped, once with the bucket-state template
against a storage emulator, and once from `examples/complete/`'s own build
context, its lock and its `deploy/` files, against the same emulator), a check
that the complete example's exported schedule and sensor maps match a fresh
export and that its `Containerfile` is the kit's, and `tofu plan` of each example against a sandbox project when
credentials are available. A release is a semver tag on `main`.

## Versioning & distribution

- Published to the Terraform Registry as `JarvusInnovations/dagster-cloud-run/google`.
- Semver. Pre-`v1.0.0`, minor versions may change variable names (never state
  addresses — see [principles](principles.md#state-addresses-are-the-compatibility-surface)).
- Consumers pin a version; the two origin repos consume the registry module and
  delete their vendored copies.

## Non-goals

- Kubernetes/GKE deployment (Dagster's Helm chart owns that)
- Dagster+ / Dagster Cloud hybrid agents
- Managing the contents of Dagster images (the kit provides templates; consumers own
  their images). The deploy workflow builds and rolls whatever the consumer's
  Containerfile produces
- Applying Terraform from CI
