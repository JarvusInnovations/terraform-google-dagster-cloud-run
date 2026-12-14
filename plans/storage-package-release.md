---
status: done
pr: 14
depends: []
specs:
  - specs/deployment-kit.md
  - specs/module-interface.md
awaits: []
issues: []
---

# Plan: The bucket state backend, released (cross-repo)

## Scope

The module's "No SQL database" mode needs a Dagster storage backend that keeps
run, event-log and schedule state in a bucket. That backend is a separate Python
package that is not published anywhere, so nobody outside can reproduce the
mode the README advertises as costing nothing at rest. This plan gets it
released and makes the kit name it.

**Cross-repo.** The release happens in the backend's own repository and needs a
human-attended session there. In this repo:

- The kit's Containerfile installs the package at a pinned version.
- A `dagster.yaml` template for bucket state ships beside the Cloud SQL one.
- The specs and README name the package and the version range each module
  release is tested with.

## Implements

To be written first: "No SQL database" in
[specs/module-interface.md](../specs/module-interface.md) and the
`dagster.yaml` template section of
[specs/deployment-kit.md](../specs/deployment-kit.md) name the package.

## Approach

1. In the backend's repository: licence, README, a support statement, release
   automation, first published version.
2. Here: spec change, the bucket-state template, the Containerfile install, and
   CI that builds the image and starts Dagster against a fake bucket.

## Validation

- [x] The package installs from the public index at a pinned version:
  `dagster-gcs-storage` 0.1.0 is on PyPI; the quick start's exact
  `uv add "dagster-gcs-storage==0.1.0" ...` line, run in a fresh
  `uv init --bare --python 3.12` project, resolves it from pypi.org with
  Dagster 1.13.33, dagster-gcp 0.29.33 and dagster-contrib-gcp 0.0.10, and
  the image check's fixture lock (`kit/tests/image/uv.lock`) pins the same
- [x] The kit's image builds with it and Dagster starts with the bucket-state
  template: CI's `kit-image` (bucket-state) builds the three targets from
  that lock with `kit/dagster-bucket-state.yaml.tmpl`, loads the instance in
  each (run storage `GCSRunStorageV2`), starts each as the module does
  against fake-gcs-server 1.56.1, runs the tick Job's command, finds runs,
  ticks and daemon heartbeats under the prefix and nothing outside it, and
  the webserver reads back the one queued run and healthy daemon heartbeats
  over GraphQL. Passed locally (both variants) before the push
- [x] `ondemand-no-sql` documents the mode end to end with no private
  dependency: its README and the root quick start name the package, give
  the `uv add` line and the template to copy, and nothing they reference is
  private; the quick start's image check was run as written against images
  built from the fixture and passed
- [x] README names the package, its version range and its maturity:
  "Running without Cloud SQL" (0.1.0, Dagster 1.13.31 to 1.13.33,
  experimental, with a link to the package's "Status and limits" and a check
  of its bucket permissions against the module's grant)

## Risks / unknowns

- The backend is marked experimental. Publishing invites use; its README must
  say what is and is not proven (concurrency, scale).

## Notes

- Released 2026-12-13 as `dagster-gcs-storage` 0.1.0 on PyPI (public repo,
  Apache-2.0). It admits Dagster 1.13.31 to 1.13.33 and dagster-gcp 0.29.31
  to 0.29.33, a range rather than the walk-through wheel's exact pin.
- The kit's floor of `dagster>=1.13.33` came from `uv add dagster` picking
  the newest release when the kit's project was created (096e012), not from
  any need. It is now `>=1.13.31`. The kit's 87 tests pass on 1.13.31,
  1.13.32 and 1.13.33 (separate `uv` environments, and CI's new `kit` matrix
  runs them on each).
- No Containerfile change: the consumer's `uv add` puts the package in
  their `uv.lock`, which pins it, and the kit's dependency `uv sync` installs
  it from the index. The vendored-wheel `COPY vendor/` workaround below is
  moot.
- `DAGSTER_STATE_PREFIX` is set only with `state_bucket.prefix`. The
  package's `prefix` is optional (default `""`), so the answer is in the
  template, not the module: it reads the variable and says to delete its
  `prefix` lines when there is no prefix. The module is unchanged, so no
  consumer's revisions roll.
- Bucket grants match: the package needs `storage.objects.get`, `list`,
  `create` and `delete` and no bucket-level permission, and names
  `roles/storage.objectUser` on the bucket; the module grants exactly that
  role on the state bucket to the primary account (webserver, daemon, code
  server) and every run-worker account (run workers and tick Jobs).
- With bucket state, the code server reads its storage at start and, against
  an unreachable Cloud Storage, gives up after 120 s. The README's image
  check therefore runs fake-gcs-server instead of a closed port.
- Version clash, found by a newcomer's walk-through (2026-12-13), not
  resolved yet: `kit/pyproject.toml` asks for `dagster>=1.13.33`, while the
  backend's first build pins `dagster==1.13.31` (and `dagster-gcp==0.29.31`)
  exactly, so the two cannot be installed together until one moves. The
  walk-through ran the kit's tests on 1.13.31 and they passed (85 tests at the
  time). The release should pin a range, not one version, and the kit's floor
  should not sit above it; the README then states the Dagster range each
  module release and the backend are tested with.
- The same walk-through installed the backend from a vendored wheel as a uv
  path source. `kit/Containerfile` copies only `pyproject.toml` and `uv.lock`
  before its dependency `uv sync`, so a path source is missing there; the
  walk-through added `COPY vendor/ ./vendor/` before that sync. Moot once the
  package installs from the public index.

## Follow-ups

- Tracked as: module follow-up, not yet planned — an optional
  `state_bucket.force_destroy` (default false) so a throwaway stack can be
  destroyed in one step; the README's teardown empties the buckets by hand
  meanwhile.
- Tracked as: module follow-up, not yet planned — a scheduled compaction Job
  (`python -m dagster_gcs_storage compact`) on the code-server image; the
  README points to the package's "Compaction" and the template leaves it off.
- Unverified: a deployment in a real project with the PyPI artifact. The
  newcomer walk-through ran the whole path with a 0.1.0 wheel supplied by
  the maintainer, which pinned Dagster 1.13.31 exactly; the published 0.1.0
  admits a range and resolves 1.13.33 here. Covered by the next newcomer
  walk-through ([`readme-stranger-fixes`](readme-stranger-fixes.md)).
