---
status: planned
depends: []
specs:
  - specs/deployment-kit.md
  - specs/module-interface.md
awaits:
  - "Maintainer picks the package name and registers the PyPI project or trusted publisher (publishing itself approved 2026-12-13)"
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

- [ ] The package installs from the public index at a pinned version
- [ ] The kit's image builds with it and Dagster starts with the bucket-state template
- [ ] `ondemand-no-sql` documents the mode end to end with no private dependency
- [ ] README names the package, its version range and its maturity

## Risks / unknowns

- The backend is marked experimental. Publishing invites use; its README must
  say what is and is not proven (concurrency, scale).

## Notes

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

(Populated at closeout.)
