---
status: done
pr: 8
depends: [external-database-mode, on-demand-mode]
specs:
  - specs/module-interface.md
  - specs/architecture.md
issues: []
---

# Plan: Optional Cloud SQL, state bucket, name prefix, on-demand daemon switch

## Scope

Let consumers run Dagster with a storage backend that needs no SQL database (for
example one that keeps state in object storage), so an `on-demand` instance costs
nothing at rest. In scope:

- `cloud_sql_connection_name` becomes optional; with it null, nothing Cloud
  SQL-related is created or injected.
- `state_bucket` (existing or module-created private bucket) with IAM and env.
- `name_prefix` so two instances share one project.
- `ondemand_daemon = "sidecar" | "none"`.
- `wake_schedules`: Cloud Scheduler OIDC jobs that wake an on-demand instance
  before cron times.
- Offline `tofu test` suite with mocked providers, run in CI.
- README, example (`examples/ondemand-no-sql`), spec.

Out of scope: shipping or naming any particular object-storage Dagster backend
(the consumer's image and `dagster.yaml` own that); kit templates for it.

## Implements

- [specs/module-interface.md](../specs/module-interface.md) — "Instance naming",
  "Run storage" (Cloud SQL / no SQL / state bucket), on-demand "Daemon switch"
  and "Waking for schedules", state bucket output.
- [specs/architecture.md](../specs/architecture.md) — run/event storage row.

## Approach

- `local.uses_cloud_sql = var.cloud_sql_connection_name != null` gates every Cloud
  SQL resource. Singleton resources gain `count` and a `moved` block from the bare
  address to `[0]` (`moved.tf`); `for_each` resources keep their keys and switch
  to `local.uses_cloud_sql ? … : {}`. Env, volumes, volume mounts, the proxy
  container and container `depends_on` become conditional in place, so with SQL set
  the rendered configuration is identical.
- `use_cloud_sql` (default null = infer from the connection name) for callers
  whose connection name is unknown at plan (instance created in the same apply);
  found when CI's offline plan of `consolidated-starter` failed with "Invalid
  count argument".
- `manage_database` becomes nullable (null → true when SQL is set) so a null
  connection name with the default does not conflict; explicit conflicts fail via
  preconditions (OpenTofu 1.6 cannot cross-reference variables in validation).
- `state_bucket` object `{ name, create, prefix }`; env added to `common_env` only
  when set.
- `name_prefix` default `"dagster"` feeds every project-unique name; HMAC secret IDs
  keep their unprefixed names at the default.
- `ondemand_daemon = "none"` drops the daemon container and switches the Service to
  request-based billing (no background work remains).
- `wake_schedules` → one invoker SA, `run.invoker` on the Service, one Cloud
  Scheduler job per cron.

## Validation

- [x] `tofu fmt -check -recursive`, `tofu validate` at root and in every example
- [x] `tofu test` (mocked providers) covers: SQL set (resource set and containers
      unchanged), SQL null (no SQL resources, no proxy, no Postgres env), state
      bucket (existing and created), name prefix, daemon none, wake schedules,
      conflicting-input preconditions
- [x] With SQL set and new inputs at their defaults, a verbose mocked plan of
      split / consolidated / on-demand / external-db configurations is identical
      to `main` except for the `[0]` index on newly-counted singletons, each
      covered by a `moved` block
- [x] First real apply of an `on-demand` no-SQL instance (`cloud_sql_connection_name`
      null, `state_bucket` created, non-default `name_prefix`, daemon sidecar, one
      `wake_schedules` cron): resources create cleanly, the service runs
      webserver + code server + daemon, a run executes as a Cloud Run Job to
      success, and the daemons report healthy
- [ ] Unverified at closeout (see Follow-ups): a real plan of an existing Cloud SQL
      caller (moves only — [production deployments are the test bed](../specs/principles.md#production-deployments-are-the-test-bed)),
      `ondemand_daemon = "none"` (request-based billing), and wake jobs with IAP

## Risks / unknowns

- **Request-based billing with `ondemand_daemon = "none"`** — chosen because the
  always-allocated floor (instance total >= 1 vCPU) would reject the default
  0.75 vCPU without the daemon and proxy; verify at first apply.
- **Wake jobs with IAP enabled** — the module grants the invoker SA `run.invoker`
  and, when IAP is on, `iap.httpsResourceAccessor`; whether a Cloud Scheduler OIDC
  token passes Cloud Run's direct IAP is unverified.

## Notes

- CI's first offline plan of `consolidated-starter` failed with "Invalid count
  argument": a connection name from an instance created in the same apply is
  unknown at plan, so `!= null` cannot gate `count`. Fixed with `use_cloud_sql`
  (null = infer); the examples that create an instance set it to `true`.
- A real apply (caller pinned at 6d00750, fresh project, on-demand, no Cloud SQL,
  created state bucket, non-default `name_prefix`, daemon sidecar, one wake cron)
  created the module's 20 resources cleanly; the service came up with all three
  containers, a run succeeded as a Cloud Run Job, and the daemons reported
  healthy. The wake job was created; its firing was not part of the report.
- That caller surfaced two doc/config gaps fixed before merge: `project_number`
  is IAP-only and its `google_project` read needs the Cloud Resource Manager
  API; the module-created logs bucket now enforces public access prevention
  (an in-place update for existing deployments, not a replace).
- `moved.tf` was verified offline only (mocked-plan address diff against
  `main`); OpenTofu test runs cannot share state across module sources, so no
  offline state migration was exercised.

## Follow-ups

- **Real plan of an existing Cloud SQL caller** — confirm moves only (plus the
  logs-bucket in-place update) before the release tag.
- **`ondemand_daemon = "none"` apply** — confirm Cloud Run accepts
  request-based billing across the multi-container Service and runs launch
  from the webserver with the default run coordinator.
- **Wake job with IAP enabled** — confirm a Cloud Scheduler OIDC token passes
  Cloud Run's direct IAP with the granted `iap.httpsResourceAccessor`.
