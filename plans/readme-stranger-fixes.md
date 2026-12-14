---
status: in-progress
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
- [x] Kit pytest passes (`uv run --locked pytest`, 87 tests); the new mode tests fail without the fix
- [x] `tofu fmt -check -recursive`, `tofu validate` at the root and in each example, `tofu test` at the root and in `examples/ondemand-no-sql`, the deploy script tests and the offline plan checks pass
- [x] `tofu init` with the short registry source fails against registry.opentofu.org and the Git source with `?ref=v0.5.0` succeeds (scratch directory, deleted)
- [x] The same-root sensor bucket pattern plans, and `tofu graph` shows the module's `bucket_sensors` input depending on the bucket
- [x] No private identifiers in the diff, commit messages or PR body
- [ ] A fresh newcomer walk-through reaches a working deployment with no detour except the unpublished backend

## Risks / unknowns

- **The CI image check is the slowest job.** It builds three images (a
  shared base layer) and starts them; minutes, not seconds.
- **The fixture lock ages.** `kit/tests/image/uv.lock` pins the versions the
  check builds with; refresh it with the kit's own lock.

## Notes

- The walk-through's STUCK entries left alone: publishing to the OpenTofu
  registry (a maintainer action; the README documents the Git form), and
  publishing the backend with its `storage:` block and template
  ([`storage-package-release`](storage-package-release.md), which now notes
  the Dagster version clash and the vendored-wheel install).
- OpenTofu can also fetch from the Terraform Registry with the explicit host
  (`registry.terraform.io/JarvusInnovations/dagster-cloud-run/google`); the
  README does not suggest it, because that registry's terms address use with
  Terraform.

## Follow-ups

- Tracked as: [`narrow-run-developer`](narrow-run-developer.md) (planned) —
  replace the primary account's project-wide `roles/run.developer` with
  grants on the instance's own Jobs, if the run launcher allows.
- Tracked as: module follow-up, not yet planned — always set
  `DAGSTER_STATE_PREFIX` when `state_bucket` is set (empty when no prefix is
  given), so a `dagster.yaml` can read it unconditionally. Changing it adds an
  env var to every container and Job, so it rolls revisions; the README
  documents the current behaviour meanwhile.
- Tracked as: maintainer decision — list the module on the OpenTofu registry.
