---
status: planned
depends: [bucket-sensors, cloud-scheduler-schedules]
specs:
  - specs/module-interface.md
  - specs/architecture.md
awaits: []
issues: []
---

# Plan: Deploy on merge (`deploy_identity` and a reusable workflow)

## Scope

A consumer gets deploy-on-merge from this repo instead of writing about 900
lines of its own: a keyless deploy identity the module creates on request, and a
workflow in this repo that another repository calls to build the images, roll
every resource that carries them, verify and report. Both exist today only in
one adopting project's repo, with that project's names written in.

In scope:

- A `deploy_identity` input, off by default: a Workload Identity Federation pool
  and provider bound to one GitHub repository, its branches and one workflow
  file; a deploy service account; push on the image repository; update on the
  service and on each Job in `cloud_run_jobs_by_image`; a custom role that only
  lists Jobs (to find them by label); act-as on the identities those resources
  run as; IAP access for the verify step when IAP is on. Outputs: the provider
  name and the account email.
- An input that tells the module a deploy workflow moves the images, so a plan
  reads the images that are live instead of rolling them back to stale inputs.
- `.github/workflows/deploy.yml` as a reusable workflow (`workflow_call`) and
  its script, taking the project, region, image repository, `name_prefix`,
  Containerfile path and build context as inputs. It finds the Jobs by the
  `dagster-deployment`, `dagster-image` and `dagster-code-location` labels and
  never runs `tofu`.
- Three composite actions the workflow is built from, usable on their own by a
  project with a different pipeline shape: `build` (images from the kit's
  Containerfile, tagged by commit, reused when the registry has them), `roll`
  (find by label, move to digests, verify, roll back by commit) and
  `export-check` (run the schedule and sensor exports on a pull request and fail
  when the committed map is stale).
- README: the feature, what the deploy account can and cannot do, rollback.

Out of scope:

- Applying Terraform from CI.
- Registries other than Artifact Registry; CI systems other than GitHub Actions.

## Implements

To be written first, as this plan's opening commit:

- [specs/module-interface.md](../specs/module-interface.md): a new "Deploy
  identity (`deploy_identity`)" section, and an amendment to "Images" for
  images a deploy workflow moves. This touches the principle
  "Terraform is the image mover"; the spec change says when each holds.
- [specs/architecture.md](../specs/architecture.md): the repo ships a reusable
  workflow, versioned by the same tag as the module.

## Approach

1. **Spec change** for the two sections above.
2. **The image question first**, since it decides the rest: prove offline and
   then on a real deployment that with the new input a plan after a roll shows
   no image change on the service or any Job, and that without it nothing in
   existing consumers' plans moves.
3. **`deploy_identity`**, lifted from the adopting project and made generic.
   Every grant is per resource, never project-wide, except the list-only custom
   role. `tofu test` cases for on, off, IAP on and off.
4. **The reusable workflow and script**, lifted the same way, with the project's
   names turned into inputs. Its unit tests come along.
5. **Prove it from a second repository**: the adopting project replaces its own
   workflow and Terraform with a call to this one, pinned to the branch, and a
   merge there rolls the service and all Jobs and verifies.
6. README and the example ([complete-example](complete-example.md)).

## Validation

- [ ] `tofu fmt`, `tofu validate`, `tofu test` pass; existing examples plan with no address changed and `deploy_identity` unset adds nothing
- [ ] With the image input set, a plan after an out-of-band roll shows no image change
- [ ] The workflow's script tests pass without Google credentials
- [ ] Real: a merge in a calling repository builds, rolls the service and every Job found by label, verifies, and comments on the pull request
- [ ] Real: a dispatch with an older commit rolls back
- [ ] `export-check` fails a pull request whose committed schedule or sensor map differs from a fresh export, and passes when they match
- [ ] Real: the deploy account is refused when it tries anything outside its grants (one negative check)
- [ ] README states what the deploy account can do and how to roll back

## Risks / unknowns

- **A reusable workflow pins by ref.** A caller pinning `@v0.6.0` gets the
  workflow and should pin the module at the same tag; say so, and fail the
  workflow early when the labels it needs are missing.
- **Reading live images at plan time** needs a data source that exists before
  first apply; the first apply still needs real image inputs.
- **The WIF attribute condition** must name the workflow file in the calling
  repository's claim, which differs for a reusable workflow (`job_workflow_ref`).
  Verify against a real token before writing the condition.

## Notes

(Populated during the work.)

## Follow-ups

(Populated at closeout.)
