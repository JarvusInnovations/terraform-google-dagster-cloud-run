---
status: planned
depends: []
specs:
  - specs/deployment-kit.md
  - specs/module-interface.md
awaits:
  - "Maintainer decides to make the bucket state backend's repository public and publish it to PyPI, picks the package name, and registers the PyPI project or trusted publisher"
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

(Populated during the work.)

## Follow-ups

(Populated at closeout.)
