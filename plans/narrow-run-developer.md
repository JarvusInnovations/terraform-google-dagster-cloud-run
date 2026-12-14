---
status: planned
depends: []
specs:
  - specs/module-interface.md
awaits: []
issues: []
---

# Plan: Narrow the primary account's `roles/run.developer`

## Scope

The primary service account (`<name_prefix>@…`, which the webserver, daemon
and code server run as) holds `roles/run.developer` on the whole project
(`google_project_iam_member.dagster_run_developer` in `iam.tf`). Its purpose
is the run launcher: running each run-worker Job with overrides and
cancelling its executions. On the project it also lets that account delete,
run with overrides and open a shell in every Cloud Run service, Job and worker
pool in the project, including another Dagster instance's, so one instance's
code can run code as the other's accounts. The README's "Project-wide grants"
section states this (added by a newcomer's walk-through,
[`readme-stranger-fixes`](readme-stranger-fixes.md)).

In scope: replace the project grant with grants on the instance's own
resources, if `dagster-contrib-gcp`'s `CloudRunRunLauncher` (and the
webserver's run termination) works with them.

Out of scope: the schedule toggle role and the Workflows invoker grant, which
have no narrower resource in Google Cloud IAM.

## Implements

[specs/module-interface.md](../specs/module-interface.md): the IAM section
names the run launcher's grants per run-worker Job instead of on the project.
The spec change comes first, once step 1 shows what the launcher needs.

## Approach

1. Read what `CloudRunRunLauncher` calls (jobs `run` with overrides,
   executions `get` / `cancel` / `list`, any `jobs.get`), and whether any of it
   is project- or location-scoped (a list, an operation poll).
2. If every call is on a Job or its executions: grant
   `roles/run.developer` (or `roles/run.jobsExecutorWithOverrides` plus what
   cancel needs) on each run-worker Job with `google_cloud_run_v2_job_iam_member`,
   and drop the project grant. Anything that must stay project-wide goes into
   a custom role holding only that permission, as `deploy_list_jobs` does.
3. Upgrade path: the project grant is destroyed and the per-Job grants
   created in one apply; check whether a run launched during that apply can
   fail, and say so in the README's upgrade notes.

## Validation

- [ ] The launcher's calls are listed with the narrowest resource each needs
- [ ] Offline plans: the project grant is gone; one grant per run-worker Job
- [ ] Real: on a deployment, a run launches, is cancelled from the UI, and a second launches, with no project-level Cloud Run grant on the primary account
- [ ] README "Project-wide grants" updated

## Risks / unknowns

- The launcher may list executions or poll operations at the location level,
  which per-Job IAM cannot grant; then a custom role with only those
  permissions is the floor.

## Notes

(Populated during the work.)

## Follow-ups

(Populated at closeout.)
