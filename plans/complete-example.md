---
status: in-progress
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

- [x] The example passes `tofu validate` and the offline plan checks in CI
- [ ] Real: applied from an empty project by the walk-through alone; a dropped file launches a run from zero; the schedule fires; a merge deploys; then destroyed with nothing left
- [x] The example depends on nothing private
- [x] README: cost at rest and "start here" appear before any reference material

## Risks / unknowns

- Sign-in on a custom hostname needs domain ownership that a walk-through can
  only describe; the example must also work with the hostname left out.

## Notes

- **Shape.** `examples/complete/` is laid out as the consumer's repository,
  not a Terraform root alone: copied whole (plus the kit's two modules at the
  pinned tag) it builds, applies and deploys. Its Terraform root is
  `examples/complete/tf/`; CI's validate and test loops now visit
  `examples/*/tf/` too. Taken from the adopting project's deployment with
  every name removed: its smoke schedule (a job that logs the scheduled time
  from the run's tags) and smoke bucket sensor (on only where the module set
  its subscription), its `dagster.yaml` retention block, its sign-in gate
  check after a deploy, and its one-time steps (the organization check, the
  IAP service agent, Search Console verification, the domain mapping's DNS
  record and certificate wait). Where the adopter worked around a module gap
  that v0.6.0 has since closed (its own wake relay, deploy identity and live
  image reads, its own domain mapping resource for a DNS output), the example
  uses the module's own input instead; the DNS records come from
  `gcloud beta run domain-mappings describe`.
- **Images.** `images_from = "live"` with the three images given once to
  bootstrap, then removed (README step 6). The first images are built by hand
  under the names the deploy workflow uses (`webserver`, `daemon`,
  `code-server`), so a later roll replaces them in place.
- **Hostname.** `hostname` is optional and maps through the module's
  `custom_domain`; a hostname without `iap_allowed_domain` fails the plan.
  The CI plan check runs with and without it. A load balancer is described,
  not built (it would be the largest cost at rest).
- **Unreleased.** The example is on `main` and not in `v0.6.0`, which its
  module source, workflows and kit files pin; the README marks it
  **(unreleased)** and the walk-through clones `main` and fetches the kit's two
  files at `v0.6.0` (identical to `main`'s when written). Cutting the next
  release should move those pins and the clone to the new tag.
- **Checks run locally** (2026-12-14): `tofu fmt -check -recursive`;
  `tofu validate` at the root and in every example root; `tofu test` at the
  root and in each example with tests (the complete example's mocked test:
  4 runs, placeholder bucket and hostname-without-sign-in refusals, the
  whole setup, and no hostname or deploy identity); kit pytest (88 passed);
  the deploy script tests; the export check and Containerfile identity for
  the complete example; the offline plan of its `terraform.tfvars.example`
  (with the sensor map emptied as CI does: 40 to add with a hostname, 38
  without; the mocked test's plan with a sensor bucket counts 53 and 51); the
  `kit-image` job's steps run locally for all three entries (cloud-sql,
  bucket-state, complete), the complete one building the example's own
  context, firing `daily_report`'s tick and reading the queued run back from
  the emulated bucket; and the export-check action's commands run in an image
  built from a copy of the example.
- **Depends on nothing private** (box ticked): the module and both workflows
  pin public `v0.6.0`; every package in `uv.lock` resolves from
  `files.pythonhosted.org`; the base image is the public
  `ghcr.io/astral-sh/uv` one; the kit files come from the public tag. The
  image build above used only those.
- **Not proven** (box unticked): nothing here was applied to a live project.
  The real box needs a fresh walk-through, from an empty project in an
  organization with a Workspace domain and a verified domain, by the README
  alone: apply, a dropped file launching a run from zero, a schedule firing,
  a merge deploying through the reusable workflow, then destroy. Until then
  the README says the walk-through as a whole has not been run, and its live
  resource count is given as the mocked one.

## Follow-ups

(Populated at closeout.)
