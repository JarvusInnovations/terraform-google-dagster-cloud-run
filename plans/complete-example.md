---
status: planned
depends: [deploy-on-merge, iap-sensor-wake, storage-package-release]
specs:
  - specs/architecture.md
awaits: []
issues: []
---

# Plan: One complete example, and the README as the front door

## Scope

Someone who follows a link to this repo can learn what the setup is, what it
costs, and replicate all of it from one example without reading another repo.

In scope:

- `examples/complete/`: scale to zero, state in a bucket with no database,
  Google sign-in on a custom hostname, one schedule fired by Cloud Scheduler,
  one bucket sensor, and deploy on merge by calling this repo's workflow. A
  small pipeline package, the Containerfile, a tfvars example and a walk-through
  from an empty project to a run launched by a dropped file. Taken from the
  adopting project that proved each piece, with its names removed.
- README restructure: what it is and the cost at rest in the first screen, then
  "start here" pointing at the example, then the reference. Links out to the
  state backend's package and, once they exist, the upstream scheduler and
  sensor subpackages, for people who want one piece without this module.

Out of scope: changing what the module does.

## Implements

[specs/architecture.md](../specs/architecture.md): the examples list gains the
complete example and says it is the one the README leads with.

## Approach

1. Spec change.
2. Build the example against the released pieces. It can start before
   [iap-sensor-wake](iap-sensor-wake.md) and
   [storage-package-release](storage-package-release.md) land, but it cannot be
   called complete while it needs a relay or a private package.
3. Apply it from scratch in a throwaway project, following only the
   walk-through, and destroy it.
4. README restructure.

## Validation

- [ ] The example passes `tofu validate` and the offline plan checks in CI
- [ ] Real: applied from an empty project by the walk-through alone; a dropped file launches a run from zero; the schedule fires; a merge deploys; then destroyed with nothing left
- [ ] The example depends on nothing private
- [ ] README: cost at rest and "start here" appear before any reference material

## Risks / unknowns

- Sign-in on a custom hostname needs domain ownership that a walk-through can
  only describe; the example must also work with the hostname left out.

## Notes

(Populated during the work.)

## Follow-ups

(Populated at closeout.)
