---
status: done
pr: 16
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
- The real walk-through, split by what one live run (README at `b52f757`, no hostname, no deploy identity) proved; see "Closing evidence":
  - [x] Real: applied by the walk-through alone (39 added, 0 changed, 0 destroyed); removing the image lines planned no resource change
  - [x] Real: a dropped file launches a run from zero (RUN_SUCCESS 53.5 s after the upload began)
  - [x] Real: the schedule fires (a forced Cloud Scheduler run queued exactly one run, RUN_SUCCESS at 49.6 s)
  - [x] Real: sign-in is enforced (an unauthenticated request got 302 to Google sign-in)
  - [x] Real: destroyed with nothing left (`Destroy complete! Resources: 39 destroyed.`, no errors; every listing by the stack's prefix empty except the soft-deleted custom role)
  - [ ] Real: browser sign-in, the custom hostname, the deploy identity and a merge deploy. Not shown; moved to "Follow-ups" as work still owed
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
- **Live walk-through, 2026-12-14 (times UTC).** A newcomer applied this
  directory from its README at `b52f757` on a temporary stack in a real
  project, with no hostname and no deploy identity, and logged fourteen
  stuck points: 1 to 7 before the apply, 8 to 14 after. All of them are fixed
  in the README. Results:
  - apply: 39 added, 0 changed, 0 destroyed. No Eventarc 403 on the first
    apply. With the image lines removed, the plan changed no resource, only
    the `images` output, which reads `live` after an outputs-only apply. So
    `images_from = "live"` works without the deploy identity;
  - with the instance at zero, a file dropped under the sensor's prefix
    launched one run. The wake workflow started 5.1 s after the upload
    began, and the run reached RUN_SUCCESS at 53.5 s;
  - a forced Cloud Scheduler run queued exactly one run, RUN_SUCCESS at
    49.6 s. Its log line shows the scheduled time in UTC (`T11:00` for 6:00
    New York);
  - the daemon's `Received interrupt` line came 15 min 6 s and 15 min 8 s
    after the last request;
  - an unauthenticated request got 302 to accounts.google.com. No browser
    sign-in was done; the sensor's ticks were confirmed from the service
    logs instead;
  - `gcloud logging read` with ADC or token-file credentials hit a 429 on the
    credentials' quota project, and `--billing-project` fixed it;
  - destroy: `Destroy complete! Resources: 39 destroyed.`, no errors; see
    "Closing evidence".
- **Not walked on a live project:** the custom hostname, the deploy identity
  and deploy on merge (a merge deploy), and browser sign-in. The 51 and 53
  counts in the README remain from the mocked plan.

## Closing evidence (2026-12-14)

The example was built and merged in PR 15. PR 16 adds the fixes from the live
walk-through and this closeout.

- **A real deployment from the README alone.** A newcomer with only this
  repository, the package index and public documentation followed the
  example's README at `b52f757` in a real project, on a temporary stack, with
  no hostname and no deploy identity:
  - the apply added 39, changed 0 and destroyed 0, with no Eventarc 403;
  - with the instance at zero, one dropped file launched one run, which
    succeeded 53.5 s after the upload began;
  - a forced Cloud Scheduler run queued exactly one run, which succeeded at
    49.6 s;
  - the instance returned to zero about 15 minutes after the last request;
  - an unauthenticated request was sent to Google sign-in.
- **A clean teardown.** It was destroyed by the README's teardown:
  - `Destroy complete! Resources: 39 destroyed.`, with no errors, and the
    Artifact Registry repository was deleted;
  - every listing filtered for the stack's prefix came back empty: Cloud Run
    services, Jobs and worker pools, service accounts, buckets, Pub/Sub
    topics and subscriptions, Cloud Scheduler jobs, Eventarc triggers,
    Workflows, Artifact Registry, active custom roles and project IAM;
  - the one exception is the custom role, soft-deleted as the README says.
- **Stuck points fixed.** The run logged sixteen stuck points across the
  plan, the apply, the checks and the teardown. Each one is fixed in
  `examples/complete/README.md` (PRs 15 and 16).
- **What this does not show:**
  - browser sign-in through IAP. Only the redirect was checked, and the
    sensor's ticks came from the logs;
  - the custom hostname: Search Console verification, the domain mapping, the
    DNS record and the certificate;
  - the deploy identity, the first manual dispatch, and a merge deploying
    through the reusable workflow, with its sign-in check;
  - the resource counts with those pieces on (51, and 53 with a hostname),
    which still come from the mocked plan;
  - the README text after PR 16. Its new commands for the checks and the
    teardown were checked for syntax but not re-walked.

## Follow-ups

- **Owed: a live walk of the rest of the example.** Walk the custom hostname,
  the deploy identity, deploy on merge (the first dispatch and a merge
  deploy) and browser sign-in by the README alone, then destroy. It needs a
  throwaway GitHub repository the deploy identity can admit, a DNS zone under
  a domain the applying identity has verified in Search Console, and an
  account in the Workspace domain for the browser. Record the live resource
  counts (the README's 51 and 53 are mocked). Not yet a plan file.
- **At the next release:** move the example's `v0.6.0` pins (the module
  source, both workflows, the kit fetch) and the README's clone ref to the new
  tag. Drop the example's **(unreleased)** marks once it ships.
