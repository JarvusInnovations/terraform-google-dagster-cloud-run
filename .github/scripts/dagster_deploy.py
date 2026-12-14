"""Find, roll, verify and report for the Dagster deploy workflow and actions.

Used by .github/workflows/deploy.yml and the composite actions in .github/actions/
(build, roll, export-check). Standard library only, so a runner needs nothing
installed beyond gcloud. Commands:

  find-targets    Find what a roll moves, before anything changes: the instance's
                  Cloud Run service or services, its daemon worker pool (split) and
                  every Cloud Run Job that runs an image input, found by the labels
                  the Terraform module puts on them (dagster-deployment = name_prefix,
                  dagster-image, dagster-code-location). Fails when the labels are
                  missing (a module older than this workflow) or nothing is found.
  roll            Move every target to the new images by digest: services and the
                  worker pool first (all containers of a service in one revision,
                  all traffic to it), then, only if they all succeeded, the Jobs.
                  Only images change, plus DAGSTER_CURRENT_IMAGE, the one variable
                  the module ties to the code-server image.
  verify          Read every target back and fail unless each runs its new image
                  (and a service's latest revision is ready with all traffic).
  graphql-check   Ask Dagster's GraphQL, read-only, whether each code location
                  loaded with at least one asset (token in DAGSTER_TOKEN).
  compare-export  Fail when a committed *.auto.tfvars.json differs from a fresh
                  export of it.
  report          Write the deploy report (Markdown) from the step outcomes and the
                  files the other commands leave in the state directory.

Spec: specs/architecture.md, "Deploy workflow and actions". Tests:
.github/scripts/test_dagster_deploy.py (python3 -m unittest discover -s .github/scripts).
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

KINDS = ("code-server", "webserver", "daemon")
CURRENT_IMAGE_ENV = "DAGSTER_CURRENT_IMAGE"


class CheckFailed(Exception):
    pass


# ---- reading gcloud's JSON ------------------------------------------------------------------
#
# gcloud describes services and jobs in the Knative (v1) shape and worker pools in the
# Cloud Run Admin API v2 shape; these readers take either.


def _containers(obj: dict | None) -> list[dict]:
    if not obj:
        return []
    spec_tmpl = ((obj.get("spec") or {}).get("template") or {}).get("spec") or {}
    if "containers" in spec_tmpl:
        return spec_tmpl.get("containers") or []
    return ((obj.get("template") or {}).get("containers")) or []


def _job_containers(obj: dict | None) -> list[dict]:
    if not obj:
        return []
    try:
        return obj["spec"]["template"]["spec"]["template"]["spec"]["containers"] or []
    except (KeyError, TypeError):
        pass
    try:
        return obj["template"]["template"]["containers"] or []
    except (KeyError, TypeError):
        return []


def _env(container: dict, name: str) -> str | None:
    for e in container.get("env") or []:
        if e.get("name") == name:
            return e.get("value")
    return None


def _labels(obj: dict | None) -> dict:
    if not obj:
        return {}
    return (obj.get("metadata") or {}).get("labels") or obj.get("labels") or {}


def _name(obj: dict | None) -> str:
    if not obj:
        return ""
    name = (obj.get("metadata") or {}).get("name") or obj.get("name") or ""
    return name.rsplit("/", 1)[-1]


def container_images(obj: dict | None) -> dict:
    """Container name -> image, for a service or worker pool."""
    return {c.get("name"): c.get("image") for c in _containers(obj)}


def job_image(obj: dict | None) -> tuple[str | None, str | None]:
    """(image, DAGSTER_CURRENT_IMAGE) of a job's first container."""
    cs = _job_containers(obj)
    if not cs:
        return None, None
    return cs[0].get("image"), _env(cs[0], CURRENT_IMAGE_ENV)


# ---- finding the targets --------------------------------------------------------------------


def select_jobs(listing: list, deployment: str, locations: list[str] | None) -> list[dict]:
    """The jobs of one deployment that run an image input, by the module's labels: code-server
    jobs (of the chosen locations, or all) and webserver jobs, sorted by kind then name."""
    out = []
    for job in listing or []:
        labels = _labels(job)
        if labels.get("dagster-deployment") != deployment:
            continue
        kind = labels.get("dagster-image")
        if kind not in ("code-server", "webserver"):
            continue
        location = labels.get("dagster-code-location") if kind == "code-server" else None
        if kind == "code-server" and locations and location not in locations:
            continue
        image, current = job_image(job)
        out.append({"name": _name(job), "kind": kind, "location": location, "image": image, "current_image_env": current})
    return sorted(out, key=lambda j: (j["kind"] != "code-server", j["name"]))


def plan_targets(deployment: str, jobs: list[dict], describe, locations: list[str] | None) -> dict:
    """Work out the services and worker pool from the module's names, checking the labelled jobs.

    `describe(kind, name)` returns the gcloud JSON of a service or worker pool, or None when it
    cannot be read (missing, or not granted to this identity, which for a deploy identity is the
    same thing: it can see only its own instance)."""
    code_jobs = [j for j in jobs if j["kind"] == "code-server"]
    if not code_jobs:
        raise CheckFailed(
            f"no Cloud Run Job carries the labels dagster-deployment={deployment} and dagster-image=code-server"
            + (f" for code locations {locations}" if locations else "")
            + ". Either name_prefix is wrong, or the Terraform module is older than this workflow: pin the"
            " workflow and the module at the same tag and apply the module first. Nothing was changed."
        )
    found = sorted({j["location"] for j in code_jobs if j["location"]})
    for loc in locations or []:
        if loc not in found:
            raise CheckFailed(f"code location {loc!r} has no Job labelled dagster-code-location={loc} in deployment {deployment}. Nothing was changed.")
    for loc in found:
        rw = f"{deployment}-run-worker-{loc}"
        if not any(j["name"] == rw for j in code_jobs):
            raise CheckFailed(f"the run-worker Job {rw} was not found by its labels. Nothing was changed.")

    services, worker_pools = [], []
    single = describe("service", deployment)
    if single is not None:
        mode = "single-instance"
        present = container_images(single)
        services.append({"name": deployment, "containers": [k for k in KINDS if k in present]})
    else:
        web = describe("service", f"{deployment}-webserver")
        if web is None:
            raise CheckFailed(
                f"neither service {deployment} (consolidated, on-demand) nor {deployment}-webserver (split) could be"
                " read. Check project, region and name_prefix, and that the deploy identity is applied. Nothing was changed."
            )
        mode = "split"
        services.append({"name": f"{deployment}-webserver", "containers": ["webserver"]})
        for loc in found:
            name = f"{deployment}-code-server-{loc}"
            if describe("service", name) is None:
                raise CheckFailed(f"code server service {name} could not be read. Nothing was changed.")
            services.append({"name": name, "containers": ["code-server"]})
        if describe("worker-pool", f"{deployment}-daemon") is None:
            raise CheckFailed(f"daemon worker pool {deployment}-daemon could not be read. Nothing was changed.")
        worker_pools.append({"name": f"{deployment}-daemon", "containers": ["daemon"]})
    return {"deployment": deployment, "mode": mode, "locations": found, "services": services,
            "worker_pools": worker_pools, "jobs": jobs}


def _gcloud_json(args: list[str]) -> tuple[int, object, str]:
    r = subprocess.run(["gcloud", *args, "--format=json"], capture_output=True, text=True)
    if r.returncode != 0:
        return r.returncode, None, r.stderr.strip()
    return 0, json.loads(r.stdout or "null"), ""


def _describer(project: str, region: str):
    def describe(kind: str, name: str):
        group = "services" if kind == "service" else "worker-pools"
        rc, obj, _ = _gcloud_json(["run", group, "describe", name, "--project", project, "--region", region])
        return obj if rc == 0 else None
    return describe


def cmd_find_targets(args) -> int:
    locations = args.code_locations.split() if args.code_locations else None
    rc, listing, err = _gcloud_json(["run", "jobs", "list", "--project", args.project, "--region", args.region])
    if rc != 0:
        print(f"::error::Listing the Cloud Run Jobs failed: {err}", file=sys.stderr)
        return 1
    try:
        targets = plan_targets(args.deployment, select_jobs(listing or [], args.deployment, locations),
                               _describer(args.project, args.region), locations)
    except CheckFailed as e:
        print(f"::error::{e}", file=sys.stderr)
        return 1
    Path(args.out).write_text(json.dumps(targets, indent=2))
    print(json.dumps(targets, indent=2))
    return 0


# ---- rolling --------------------------------------------------------------------------------


def roll_commands(targets: dict, images: dict, project: str, region: str) -> tuple[list[list[str]], list[list[str]]]:
    """The gcloud commands of a roll: (services and worker pools, jobs). Only --image per container
    and --update-env-vars DAGSTER_CURRENT_IMAGE on code-server; never --set-env-vars, a secret flag
    or a --clear-* flag, so every other setting stays as Terraform set it."""
    where = ["--project", project, "--region", region, "--quiet"]
    first: list[list[str]] = []
    for svc in sorted(targets.get("services", []), key=lambda s: (s["containers"] == ["webserver"], s["name"])):
        cmd = ["gcloud", "run", "services", "update", svc["name"], *where]
        for c in svc["containers"]:
            if not images.get(c):
                raise CheckFailed(f"no {c} image to roll service {svc['name']} to")
            cmd += ["--container", c, "--image", images[c]]
            if c == "code-server":
                cmd += ["--update-env-vars", f"{CURRENT_IMAGE_ENV}={images[c]}"]
        first.append(cmd)
    for wp in targets.get("worker_pools", []):
        cmd = ["gcloud", "run", "worker-pools", "update", wp["name"], *where]
        for c in wp["containers"]:
            if not images.get(c):
                raise CheckFailed(f"no {c} image to roll worker pool {wp['name']} to")
            cmd += ["--container", c, "--image", images[c]]
        first.append(cmd)
    jobs: list[list[str]] = []
    for j in targets.get("jobs", []):
        img = images.get(j["kind"])
        if not img:
            raise CheckFailed(f"no {j['kind']} image to roll job {j['name']} to")
        cmd = ["gcloud", "run", "jobs", "update", j["name"], *where, "--image", img]
        if j["kind"] == "code-server":
            cmd += ["--update-env-vars", f"{CURRENT_IMAGE_ENV}={img}"]
        jobs.append(cmd)
    return first, jobs


def latest_traffic_percent(svc: dict) -> int:
    return sum(t.get("percent") or 0 for t in (svc.get("status") or {}).get("traffic") or [] if t.get("latestRevision"))


def _run(cmd: list[str]) -> None:
    print("+ " + " ".join(cmd), flush=True)
    subprocess.run(cmd, check=True)


def cmd_roll(args) -> int:
    targets = json.loads(Path(args.targets).read_text())
    images = {"code-server": args.code_server, "webserver": args.webserver, "daemon": args.daemon}
    try:
        first, jobs = roll_commands(targets, images, args.project, args.region)
    except CheckFailed as e:
        print(f"::error::{e}", file=sys.stderr)
        return 1
    try:
        for cmd in first:
            _run(cmd)
        # A revision pinned by hand (a manual rollback) would keep the traffic. A deploy is the
        # newer intent: send all traffic to the latest revision.
        for svc in targets.get("services", []):
            rc, obj, err = _gcloud_json(["run", "services", "describe", svc["name"], "--project", args.project, "--region", args.region])
            if rc == 0 and latest_traffic_percent(obj) != 100:
                _run(["gcloud", "run", "services", "update-traffic", svc["name"], "--project", args.project,
                      "--region", args.region, "--to-latest", "--quiet"])
        # Only after every service is ready on the new code, so a failed service roll leaves the
        # jobs alone.
        for cmd in jobs:
            _run(cmd)
    except subprocess.CalledProcessError as e:
        print(f"::error::{' '.join(e.cmd[:5])} failed (exit {e.returncode})", file=sys.stderr)
        return 1
    return 0


# ---- verifying ------------------------------------------------------------------------------


def check_service(svc: dict | None, name: str, want: dict) -> list[str]:
    if svc is None:
        return [f"service {name}: could not be read"]
    problems = []
    status = svc.get("status") or {}
    ready = [c.get("status") for c in status.get("conditions") or [] if c.get("type") == "Ready"]
    if ready != ["True"]:
        problems.append(f"service {name}: not Ready ({ready or 'no Ready condition'})")
    if status.get("latestReadyRevisionName") != status.get("latestCreatedRevisionName"):
        problems.append(f"service {name}: latest revision {status.get('latestCreatedRevisionName')} is not the ready one ({status.get('latestReadyRevisionName')})")
    if latest_traffic_percent(svc) != 100:
        problems.append(f"service {name}: {latest_traffic_percent(svc)}% of traffic on the latest revision, not 100%")
    live = {c.get("name"): c for c in _containers(svc)}
    for c, img in want.items():
        got = (live.get(c) or {}).get("image")
        if got != img:
            problems.append(f"service {name}: container {c} runs {got}, not {img}")
        elif c == "code-server" and _env(live[c], CURRENT_IMAGE_ENV) != img:
            problems.append(f"service {name}: {CURRENT_IMAGE_ENV} is {_env(live[c], CURRENT_IMAGE_ENV)}, not {img}")
    return problems


def check_worker_pool(wp: dict | None, name: str, want: dict) -> list[str]:
    if wp is None:
        return [f"worker pool {name}: could not be read"]
    problems = []
    live = container_images(wp)
    for c, img in want.items():
        if live.get(c) != img:
            problems.append(f"worker pool {name}: container {c} runs {live.get(c)}, not {img}")
    latest_created = wp.get("latestCreatedRevision") or (wp.get("status") or {}).get("latestCreatedRevisionName")
    latest_ready = wp.get("latestReadyRevision") or (wp.get("status") or {}).get("latestReadyRevisionName")
    if latest_created and latest_ready and latest_created != latest_ready:
        problems.append(f"worker pool {name}: latest revision {latest_created} is not the ready one ({latest_ready})")
    return problems


def check_jobs(jobs: list, images: dict) -> list[str]:
    problems = []
    for j in jobs:
        expected = images.get(j.get("kind"))
        if j.get("error"):
            problems.append(f"job {j['name']}: could not be read ({j['error']})")
        elif j.get("image") != expected:
            problems.append(f"job {j['name']}: runs {j.get('image')}, not {expected}")
        elif j.get("kind") == "code-server" and j.get("current_image_env") != expected:
            problems.append(f"job {j['name']}: {CURRENT_IMAGE_ENV} is {j.get('current_image_env')}, not {expected}")
    return problems


def verify(targets: dict, images: dict, describe, jobs_now: list) -> dict:
    live = {"services": {}, "worker_pools": {}, "jobs": jobs_now}
    problems = []
    for svc in targets.get("services", []):
        obj = describe("service", svc["name"])
        live["services"][svc["name"]] = {"images": container_images(obj), "url": ((obj or {}).get("status") or {}).get("url"),
                                         "revision": ((obj or {}).get("status") or {}).get("latestReadyRevisionName")}
        problems += check_service(obj, svc["name"], {c: images[c] for c in svc["containers"]})
    for wp in targets.get("worker_pools", []):
        obj = describe("worker-pool", wp["name"])
        live["worker_pools"][wp["name"]] = {"images": container_images(obj)}
        problems += check_worker_pool(obj, wp["name"], {c: images[c] for c in wp["containers"]})
    names = {j["name"] for j in targets.get("jobs", [])}
    now = {j["name"]: j for j in jobs_now}
    for n in sorted(names - set(now)):
        problems.append(f"job {n}: no longer found by its labels")
    problems += check_jobs([now[n] for n in sorted(names & set(now))], images)
    live["problems"] = problems
    live["ok"] = not problems
    return live


def cmd_verify(args) -> int:
    targets = json.loads(Path(args.targets).read_text())
    images = {"code-server": args.code_server, "webserver": args.webserver, "daemon": args.daemon}
    rc, listing, err = _gcloud_json(["run", "jobs", "list", "--project", args.project, "--region", args.region])
    jobs_now = select_jobs(listing or [], targets["deployment"], targets.get("locations")) if rc == 0 else []
    result = verify(targets, images, _describer(args.project, args.region), jobs_now)
    if rc != 0:
        result["problems"].insert(0, f"listing the jobs failed: {err}")
        result["ok"] = False
    Path(args.out).write_text(json.dumps(result, indent=2))
    for p in result["problems"]:
        print(f"::error::{p}", file=sys.stderr)
    url = next((s["url"] for s in result["services"].values() if s.get("url")), "")
    if args.github_output:
        with open(args.github_output, "a") as f:
            f.write(f"url={url}\n")
    return 0 if result["ok"] else 1


# ---- GraphQL --------------------------------------------------------------------------------

WORKSPACE_QUERY = """
query DeployCheck {
  workspaceOrError {
    __typename
    ... on Workspace {
      locationEntries {
        name
        loadStatus
        locationOrLoadError {
          __typename
          ... on PythonError { message }
        }
      }
    }
    ... on PythonError { message }
  }
  assetNodes { id repository { location { name } } }
}
"""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def post_graphql(url: str, token: str, query: str, timeout: float = 60.0) -> tuple[int, str]:
    req = urllib.request.Request(
        url.rstrip("/") + "/graphql",
        data=json.dumps({"query": query}).encode(),
        method="POST",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    # A redirect here means IAP sent the request to sign-in: do not follow it.
    opener = urllib.request.build_opener(_NoRedirect())
    try:
        with opener.open(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace") if e.fp else ""


def evaluate_workspace(payload: dict, locations: list[str]) -> dict:
    """Judge one GraphQL answer for every location. Raises CheckFailed on a definite failure;
    `loading` in the result means a location is still loading and the caller may ask again."""
    if payload.get("errors"):
        raise CheckFailed(f"GraphQL errors: {json.dumps(payload['errors'])[:500]}")
    data = payload.get("data") or {}
    ws = data.get("workspaceOrError") or {}
    if ws.get("__typename") != "Workspace":
        raise CheckFailed(f"workspace not available: {ws.get('__typename')}: {str(ws.get('message', ''))[:300]}")
    entries = {e.get("name"): e for e in ws.get("locationEntries") or []}
    result = {"loading": False, "locations": {}}
    for location in locations:
        if location not in entries:
            raise CheckFailed(f"code location {location!r} not in the workspace (found: {sorted(entries)})")
        entry = entries[location]
        loaded = entry.get("locationOrLoadError") or {}
        if loaded.get("__typename") == "PythonError":
            raise CheckFailed(f"code location {location!r} has a load error: {str(loaded.get('message', ''))[:500]}")
        if entry.get("loadStatus") != "LOADED" or loaded.get("__typename") != "RepositoryLocation":
            result["loading"] = True
            result["locations"][location] = {"load_status": entry.get("loadStatus")}
            continue
        assets = [n for n in data.get("assetNodes") or []
                  if ((n.get("repository") or {}).get("location") or {}).get("name") == location]
        if not assets:
            raise CheckFailed(f"code location {location!r} loaded with zero assets")
        result["locations"][location] = {"load_status": "LOADED", "assets": len(assets)}
    return result


def graphql_check(url: str, token: str, locations: list[str], wake_seconds: int, load_seconds: int,
                  sleep=time.sleep, post=post_graphql) -> dict:
    # Wake the instance (on-demand scales to zero) with the smallest query.
    deadline = time.monotonic() + wake_seconds
    last = ""
    while True:
        try:
            code, text = post(url, token, "{ version }")
        except Exception as e:  # timeouts and resets during a cold start
            code, text = 0, type(e).__name__
        if code in (301, 302, 303, 307, 401, 403):
            raise CheckFailed(f"the webserver refused the deploy identity's token (HTTP {code}); see README, Deploy on merge, verify")
        if code == 200:
            try:
                version = json.loads(text)["data"]["version"]
                break
            except (ValueError, KeyError, TypeError):
                last = f"HTTP 200 but not a GraphQL answer: {text[:200]!r}"
        else:
            last = f"HTTP {code}"
        if time.monotonic() > deadline:
            raise CheckFailed(f"no GraphQL answer within {wake_seconds} s (last: {last})")
        sleep(15)

    deadline = time.monotonic() + load_seconds
    while True:
        code, text = post(url, token, WORKSPACE_QUERY)
        if code != 200:
            raise CheckFailed(f"workspace query: HTTP {code}")
        result = evaluate_workspace(json.loads(text), locations)
        if not result["loading"]:
            result["dagster_version"] = version
            return result
        if time.monotonic() > deadline:
            raise CheckFailed(f"code locations still loading after {load_seconds} s: {result['locations']}")
        sleep(10)


def cmd_graphql_check(args) -> int:
    token = os.environ.get("DAGSTER_TOKEN", "")
    if not token:
        print("::error::DAGSTER_TOKEN is empty", file=sys.stderr)
        return 1
    try:
        result = graphql_check(args.url, token, args.locations.split(), args.wake_seconds, args.load_seconds)
        result["ok"] = True
        rc = 0
    except CheckFailed as e:
        result = {"ok": False, "error": str(e)}
        print(f"::error::GraphQL check failed: {e}", file=sys.stderr)
        rc = 1
    Path(args.out).write_text(json.dumps(result))
    print(json.dumps(result))
    return rc


# ---- export check ---------------------------------------------------------------------------


def compare_export(committed: Path, fresh: Path) -> list[str]:
    """Differences between a committed export and a fresh one, as JSON values (formatting aside)."""
    if not fresh.exists():
        return [f"the export wrote no {fresh.name}"]
    if not committed.exists():
        return [f"{committed} is not committed; commit the export's output"]
    a, b = json.loads(committed.read_text()), json.loads(fresh.read_text())
    if a == b:
        return []
    prefix = ""
    # The file is {"<variable>": {<entry>: ...}}: name the entries that differ.
    if isinstance(a, dict) and isinstance(b, dict) and a.keys() == b.keys() and len(a) == 1:
        key = next(iter(a))
        if isinstance(a[key], dict) and isinstance(b[key], dict):
            prefix, a, b = f"{key}.", a[key], b[key]
    if not (isinstance(a, dict) and isinstance(b, dict)):
        return [f"{committed} differs from the fresh export"]
    out = []
    for k in sorted(set(a) | set(b)):
        if k not in a:
            out.append(f"{prefix}{k}: in the fresh export, not in {committed}")
        elif k not in b:
            out.append(f"{prefix}{k}: in {committed}, not in the fresh export")
        elif a[k] != b[k]:
            out.append(f"{prefix}{k}: {json.dumps(a[k], sort_keys=True)} committed, {json.dumps(b[k], sort_keys=True)} exported")
    return out


def cmd_compare_export(args) -> int:
    diffs = compare_export(Path(args.committed), Path(args.fresh))
    for d in diffs:
        print(f"::error file={args.committed}::{d}", file=sys.stderr)
    if diffs:
        print(f"{args.committed} is stale. Run the export again and commit the result.", file=sys.stderr)
        return 1
    print(f"{args.committed} matches a fresh export.")
    return 0


# ---- report ---------------------------------------------------------------------------------

STEPS = [
    ("resolve", "resolve the commit"),
    ("auth", "authenticate to Google Cloud"),
    ("find", "find what to roll"),
    ("build", "build and push the images"),
    ("roll", "roll and verify the images"),
    ("iap_token", "get a token for the GraphQL check"),
    ("graphql", "query GraphQL"),
]


def _load_json(path: Path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def build_report(env: dict, state_dir: Path) -> tuple[str, bool]:
    outcomes = {sid: env.get(f"OUTCOME_{sid.upper()}", "") for sid, _ in STEPS}
    failed = [(sid, what) for sid, what in STEPS if outcomes[sid] == "failure"]
    ok = not failed and outcomes["roll"] == "success"
    sha = env.get("DEPLOY_SHA") or env.get("GITHUB_SHA", "")
    run_url = f"{env.get('GITHUB_SERVER_URL', 'https://github.com')}/{env.get('GITHUB_REPOSITORY', '')}/actions/runs/{env.get('GITHUB_RUN_ID', '')}"
    deployment = env.get("DEPLOYMENT", "")

    lines = []
    if failed:
        lines.append(f"### Dagster deploy `{deployment}`: FAILED at step \"{failed[0][1]}\"")
    elif ok:
        lines.append(f"### Dagster deploy `{deployment}`: SUCCESS")
    else:
        lines.append(f"### Dagster deploy `{deployment}`: NOT COMPLETED")
    lines.append("")
    lines.append(f"- Commit: `{sha}`")
    trigger = env.get("GITHUB_EVENT_NAME", "")
    label = {"push": "merge (push)", "workflow_dispatch": "manual dispatch"}.get(trigger, trigger)
    lines.append(f"- Trigger: {label} on `{env.get('GITHUB_REF_NAME', '')}`")
    lines.append(f"- Run: {run_url}")
    lines.append("")

    images = {k: env.get(f"IMAGE_{k.upper().replace('-', '_')}", "") for k in KINDS}
    sources = {k: env.get(f"SOURCE_{k.upper().replace('-', '_')}", "") for k in KINDS}
    if any(images.values()):
        lines.append("| Image | Pushed as | |")
        lines.append("| --- | --- | --- |")
        for k in KINDS:
            lines.append(f"| {k} | `{images[k] or 'none'}` | {sources[k]} |")
        lines.append("")

    live = _load_json(state_dir / "verify.json")
    targets = _load_json(state_dir / "targets.json")
    if live:
        lines.append("**What runs now** (read after the roll):")
        lines.append("")
        for name, s in sorted((live.get("services") or {}).items()):
            lines.append(f"- Service `{name}` (revision `{s.get('revision') or '?'}`):")
            for c, img in sorted((s.get("images") or {}).items()):
                if c in images:
                    lines.append(f"  - {c}: `{img}` {'new' if img == images[c] else 'NOT the new image'}")
        for name, w in sorted((live.get("worker_pools") or {}).items()):
            for c, img in sorted((w.get("images") or {}).items()):
                if c in images:
                    lines.append(f"- Worker pool `{name}` {c}: `{img}` {'new' if img == images[c] else 'NOT the new image'}")
        for j in live.get("jobs") or []:
            want = images.get(j.get("kind"), "")
            lines.append(f"- Job `{j.get('name')}` ({j.get('kind')}): `{j.get('image') or 'unknown'}` {'new' if j.get('image') == want else 'NOT the new image'}")
        lines.append("")
        if live.get("problems"):
            lines.append("**Problems:**")
            lines.append("")
            lines += [f"- {p}" for p in live["problems"]]
            lines.append("")
    elif targets:
        lines.append("**Found to roll** (nothing was read back):")
        lines.append("")
        lines += [f"- Service `{s['name']}` ({', '.join(s['containers'])})" for s in targets.get("services", [])]
        lines += [f"- Worker pool `{w['name']}`" for w in targets.get("worker_pools", [])]
        lines += [f"- Job `{j['name']}` ({j['kind']})" for j in targets.get("jobs", [])]
        lines.append("")

    gql = _load_json(state_dir / "graphql.json")
    if gql and gql.get("ok"):
        locs = ", ".join(f"`{k}` {v.get('assets')} assets" for k, v in sorted((gql.get("locations") or {}).items()))
        lines.append(f"- GraphQL: Dagster {gql.get('dagster_version')}, loaded: {locs}")
    elif gql:
        lines.append(f"- GraphQL: FAILED: {gql.get('error')}")
    else:
        lines.append("- GraphQL check: not run (verify is off).")
    lines.append("")
    if failed:
        lines.append("Steps that failed: " + ", ".join(f"\"{w}\"" for _, w in failed) + ". Read the run's log for the error.")
        if any(sid == "roll" for sid, _ in failed):
            lines.append("")
            lines.append("If the roll stopped halfway, the next `tofu plan` with `images_from = \"live\"` fails until the"
                         " images agree again: run this workflow again for this commit, or for the last good one to roll back.")
    return "\n".join(lines) + "\n", ok


def cmd_report(args) -> int:
    text, _ = build_report(dict(os.environ), Path(args.state_dir))
    Path(args.out).write_text(text)
    print(text)
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)

    f = sub.add_parser("find-targets")
    f.add_argument("--project", required=True)
    f.add_argument("--region", required=True)
    f.add_argument("--deployment", required=True, help="the module's name_prefix (label dagster-deployment)")
    f.add_argument("--code-locations", default="", help="space-separated code_locations keys to roll; empty: all found")
    f.add_argument("--out", required=True)
    f.set_defaults(func=cmd_find_targets)

    for name, func in (("roll", cmd_roll), ("verify", cmd_verify)):
        r = sub.add_parser(name)
        r.add_argument("--project", required=True)
        r.add_argument("--region", required=True)
        r.add_argument("--targets", required=True)
        r.add_argument("--code-server", required=True)
        r.add_argument("--webserver", required=True)
        r.add_argument("--daemon", default="")
        if name == "verify":
            r.add_argument("--out", required=True)
            r.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
        r.set_defaults(func=func)

    g = sub.add_parser("graphql-check")
    g.add_argument("--url", required=True)
    g.add_argument("--locations", required=True, help="space-separated code location names")
    g.add_argument("--wake-seconds", type=int, default=300)
    g.add_argument("--load-seconds", type=int, default=180)
    g.add_argument("--out", required=True)
    g.set_defaults(func=cmd_graphql_check)

    c = sub.add_parser("compare-export")
    c.add_argument("--committed", required=True)
    c.add_argument("--fresh", required=True)
    c.set_defaults(func=cmd_compare_export)

    rp = sub.add_parser("report")
    rp.add_argument("--state-dir", required=True)
    rp.add_argument("--out", required=True)
    rp.set_defaults(func=cmd_report)

    args = p.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
