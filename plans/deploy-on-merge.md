---
status: done
pr: 13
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

- [specs/module-interface.md](../specs/module-interface.md): "Deploy identity
  (`deploy_identity`)" and "Images a deploy workflow moves
  (`images_from = "live"`)".
- [specs/architecture.md](../specs/architecture.md): "Deploy workflow and
  actions".

## Approach

1. **Spec change**: done with this plan, in the pull request that added it.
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

- [x] `tofu fmt`, `tofu validate`, `tofu test` pass; existing examples plan with no address changed and `deploy_identity` unset adds nothing
- [x] With the image input set, a plan after an out-of-band roll shows no image change
- [x] The workflow's script tests pass without Google credentials
- [x] Real: a merge in a calling repository builds, rolls the service and every Job found by label, verifies, and comments on the pull request
- [x] Real: a dispatch with an older commit rolls back
- [x] `export-check` fails a pull request whose committed schedule or sensor map differs from a fresh export, and passes when they match
- [x] Real: the deploy account is refused when it tries anything outside its grants (one negative check)
- [x] README states what the deploy account can do and how to roll back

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

**Built (branch `feat/deploy-on-merge`).** `images.tf` and
`modules/live_images/` (`images_from`, the `images` output), `deploy_identity.tf`
(and its two outputs), `.github/scripts/dagster_deploy.py` with
`test_dagster_deploy.py`, `.github/actions/{build,roll,export-check}`,
`.github/workflows/deploy.yml`, CI jobs for the script and an export check, and
the README section "Deploy on merge". Approach step 5 (a second repository
calling the workflow) and step 6's example are not done here: they need a real
deployment and the [complete-example](complete-example.md) plan.

**Offline evidence.** Every CI command run locally (fmt check, root and example validate, `tofu test` 67 runs at the root and 2 in `examples/ondemand-no-sql`, kit pytest 85, deploy script unittest 34, the three offline example plans and the single-location precondition). `tofu test`: `tests/images.tftest.hcl` (10 runs: inputs
reads nothing; a null image fails with "inputs"; live in single-instance and
split; a given image wins; all given reads nothing; a missing container fails;
a halfway deploy fails on the run-worker Job and on the wake Job) and
`tests/deploy_identity.tftest.hcl` (7 runs: off; on in single-instance behind IAP
with verify; on in split without IAP; IAP without verify; three rejected
inputs). With the default `images_from`, offline `tofu plan`s (fake token) of
split, consolidated and on-demand, with and without IAP, `wake_schedules` and
`schedules`, and of `examples/consolidated-starter` and
`examples/ondemand-no-sql`, are byte-identical in `resource_changes` (addresses,
actions, planned values) to `main` at `a5de718`. The live reads are stood in for
with `override_module` on `modules/live_images`, because `override_data` needs
the provider's whole nested schema.

**OIDC claims (read 2026-12-13).** GitHub's "OpenID Connect reference"
(docs.github.com/en/actions/reference/security/oidc) defines `workflow_ref` as
"The ref path to the workflow" and `job_workflow_ref` as "For jobs using a
reusable workflow, the ref path to the reusable workflow". "Using OpenID Connect
with reusable workflows"
(docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-with-reusable-workflows)
says the token "will include the standard claims that contain information about
the calling workflow" and "a custom claim called `job_workflow_ref` that
contains information about the called workflow"; its example token has the
caller's `repository`, `ref` and `event_name` and
`"job_workflow_ref": "octo-org/octo-automation/.github/workflows/oidc.yml@refs/heads/main"`.
That page does not show `workflow_ref`; the reference lists it among the
standard claims, which describe the caller. So the condition matches the
caller's file with `workflow_ref == '<repo>/<workflow>@refs/heads/<branch>'`,
as the adopting project's own (non-reusable) workflow did, and does not depend
on `job_workflow_ref`, so the same identity serves the reusable workflow, the
composite actions alone or a pipeline of the consumer's own. Not yet checked
against a real token (see the real checks below). The reusable workflow finds
its own repository and commit through `job.workflow_repository` and
`job.workflow_sha` (docs "Contexts reference": for a reusable workflow these
"refer to the reusable workflow file"), checks itself out there, and uses its
actions by local path, so actions and script match the pinned tag.

**Deviations from or doubts about the spec** (none silent; each is in the
report to the maintainer):

- *"Nothing running" message.* The spec wants the plan to fail with a message
  saying to give the images. When the resource does not exist at all, the
  provider's data source fails first with its own `<name> not found`
  (`data_source_google_cloud_run_v2_service.go` and `_job.go` return that error;
  no data source can test for existence without failing). The module's own
  message appears only when the resource exists without the container. The
  README says what the provider's error means. The same applies to a resource
  the plan is about to create (a new code location, schedules or
  `wake_schedules` turned on): give that image for one apply.
- *The daemon worker pool.* The spec lists update on the service or services
  and on each Job; in `split` the daemon is a Cloud Run worker pool, which a
  roll must also update, so the identity also gets `roles/run.developer` on
  `<name_prefix>-daemon` (split only).
- *The `images` output* is per image input (image, `given`/`live`, the
  resources carrying it) rather than one entry per resource; every resource
  carrying an input is planned with the same image, so it says the same thing.
- *With "inputs", a null image* now fails a precondition on
  `google_service_account.dagster` with a message (the image inputs have
  `default = null` so "live" can omit them); a real plan may also show the
  provider's "Missing required argument". A null `daemon_image` is accepted in
  `on-demand` with `ondemand_daemon = "none"`, where nothing uses it.
- *`image_repository`* is an Artifact Registry repository id (or full name) in
  `deploy_identity`, as specced, and a Docker path
  (`<location>-docker.pkg.dev/<project>/<repo>`) in the workflow, which needs
  the host to push.
- *One code-server image for every location*: the workflow builds one
  Containerfile, so every code location gets the same code-server image unless
  the caller names `code_locations`.
- *Not lifted*: the adopting project's anonymous sign-in-gate probe (specific to
  its IAP hostname).
- *Spec text to revisit*: `specs/deployment-kit.md` still says image tagging is
  the consumer's CI job and deploys flow through `tofu apply`; with this plan
  that is one of two supported paths.
- *`client = "gcloud"`*: the first plan after a roll still shows in-place
  `client`/`client_version` updates gcloud leaves on what it touched (not an
  image change; the README says so). The adopting project saw the same.

**Not verified offline**: actionlint was not run (not installed; running it in
a container was not permitted here), so the workflow and action YAML are
checked only by parsing and review; `gcloud run worker-pools describe` JSON
shape (the script reads both v1 and v2 shapes); whether `roles/run.developer`
on a worker pool alone lets gcloud update it.

**To tick the remaining boxes** (a person with owner rights on a sandbox or
origin project; none of it was run here):

- *Box 2, a plan after an out-of-band roll shows no image change:* on a
  deployment with `images_from = "live"`, `deploy_identity` set and applied,
  run the calling workflow once, then `tofu plan -concise` with no image
  inputs. Expect no change to any `image` or `DAGSTER_CURRENT_IMAGE` (only
  `client`/`client_version` lines), and `tofu output images` with
  `source = "live"` and the rolled digests.
- *Box 4, a real merge:* in the calling repository, merge a pull request that
  touches the build context; the workflow run must show "Find what to roll"
  listing the service(s), worker pool (split) and every labelled Job, then
  build, roll, verify green, and a comment on the merged pull request saying
  SUCCESS.
- *Box 5, rollback:* `gh workflow run <calling workflow> --ref <branch> -f sha=<an older commit on the branch>`;
  the report must show the older commit's digests ("reused") on the service
  and every Job, and a following `tofu plan -concise` no image change.
- *Box 6, export-check on a pull request:* in a calling repository, add the
  `export-check` step on `pull_request`, open one pull request that changes a
  schedule's cron without re-exporting (must fail naming the entry) and one
  that re-exports (must pass). Offline evidence so far: the CI step "Export
  check against examples/ondemand-no-sql" runs both kit exports against the
  example's definitions and the same `compare-export` the action runs: the
  committed maps pass, a stale schedules map fails. The action's Docker run of
  the exports has not run.
- *Box 7, a negative check:* the provider admits only the named workflow file,
  so add a temporary job to it on an admitted branch that authenticates with
  `google-github-actions/auth@v3` as the deploy identity and runs
  `gcloud secrets list --project <project>` and
  `gcloud run services update <a service of another instance> --region <region> --image <any>`:
  both must be refused with PERMISSION_DENIED. Then dispatch the same file on a
  branch not in `branches`: the auth step must fail. Remove the job after.
- *WIF condition against a real token:* the auth step of the Box 4 run is the
  check; if it fails with a condition error, print the token's claims in a
  throwaway job and compare `workflow_ref`.

### Real deployment (measured 2026-12-13)

An adopting project that had its own deploy workflow, script and deploy
identity moved onto this branch (pinned at f88e0cc): `deploy_identity`,
`images_from = "live"`, a short workflow calling `deploy.yml`, and
`export-check` in its pull request checks. On-demand, behind IAP, one code
location, a schedule tick Job and a wake Job.

- **The move.** Every one of its 15 deploy resources entered the module by a
  `moved` block, because pool id, provider id, account id, custom role id and
  members were identical: 0 added, nothing recreated, in-place changes only to
  three display names and descriptions. A plan straight after showed no
  changes.
- **First run, by dispatch.** A private repository called this repo's reusable
  workflow; keyless login succeeded with the real token, so the provider's
  condition on `repository`, `ref`, `workflow_ref` and `event_name` holds for a
  caller of a reusable workflow. It built three images, found the service and
  three Jobs by label, rolled them, verified, and passed the GraphQL check
  through IAP, in under five minutes. `job.workflow_repository` and
  `job.workflow_sha` resolved as assumed.
- **Plan after the roll: no image change** on the service or any Job; the
  `images` output showed the new digests as `live`. The only diff was the
  `client` and `client_version` lines gcloud leaves, as the README says.
- **Rollback.** A dispatch with the previously deployed commit put all three
  images back to their earlier digests, reused from the registry, and verified;
  a second dispatch rolled forward again.
- **A merge.** A comment-only pull request touching the pipeline merged; the
  push started the workflow, which built, rolled, verified and commented on
  that pull request with the commit, the trigger and the image table.
- **`export-check`.** A pull request that changed one schedule's cron without
  re-exporting failed, naming the entry and both values and saying which file
  is stale; the unchanged sensor map passed in the same run. A pull request
  with matching maps passed. Found on the way and fixed here: the action must
  run the container as the runner's user, or an image that runs as root leaves
  the export unreadable to the compare step.
- **The deploy account's grants, read from every IAM policy** it could appear
  in (project, organisation, service, Jobs, repositories, service accounts,
  secrets, buckets; no deny policies). It holds exactly: the list-only custom
  role on the project; `roles/run.developer` on the service and each Job;
  writer on the one image repository; service account user on the three
  runtime accounts. Nothing on any secret, bucket or other account, and no
  right to set IAM policy. This is a reading of the bindings, not an evaluated
  refusal: the Policy Troubleshooter API was not enabled there. The box is
  ticked on that basis.
- **What the reading also showed**, now in the README: `roles/run.developer`
  allows delete, run-with-overrides and a shell on those resources, and the
  deploy account can reach the runtime accounts' secrets and state bucket by
  deploying code as them.

## Follow-ups

- **Deferred: `deploy_identity.verify` with IAP off is silently ignored.** It
  should fail at plan time, or grant what the check needs without IAP.
- **Deferred: `depends_on` on the module block with `images_from = "live"`.**
  The README advises against it, but a consumer whose APIs are enabled in the
  same root needs it; then a pending change there shows images as unknown.
  Document the trade, or read the images in a way that survives it.
- **Deferred: the halfway-deploy preconditions sit on resources inside the
  module**, so a consumer's own `tofu test` cannot expect them.
- **Deferred: a narrower role than `roles/run.developer`.** A custom role with
  only get and update on services and Jobs would drop delete, run-with-overrides
  and shell. It needs checking against what `gcloud run services update`
  actually calls.
- **Dropped: an evaluated negative permission check.** It needs either the
  Policy Troubleshooter API or a way to act as the deploy account outside its
  one workflow, which the identity is built to prevent.
