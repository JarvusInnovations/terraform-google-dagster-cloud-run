"""Offline tests for dagster_deploy.py, no Google credentials and no network:

    python3 -m unittest discover -s .github/scripts -v
"""

import json
import tempfile
import unittest
from pathlib import Path

import dagster_deploy as d

REPO = "us-docker.pkg.dev/example-project/dagster"
NEW = {k: f"{REPO}/{k}@sha256:{c * 64}" for k, c in (("code-server", "c"), ("webserver", "a"), ("daemon", "b"))}
OLD = {k: f"{REPO}/{k}@sha256:{'0' * 64}" for k in NEW}


def v1_job(name, labels, image, current=None):
    env = [{"name": "DAGSTER_CURRENT_IMAGE", "value": current}] if current else []
    return {"metadata": {"name": name, "labels": labels},
            "spec": {"template": {"spec": {"template": {"spec": {"containers": [{"image": image, "env": env}]}}}}}}


def v1_service(containers, ready=True, latest_pct=100, created="rev-2", ready_rev="rev-2", url="https://x.a.run.app"):
    return {
        "spec": {"template": {"spec": {"containers": [
            {"name": n, "image": i, "env": [{"name": "DAGSTER_CURRENT_IMAGE", "value": i}] if n == "code-server" else []}
            for n, i in containers.items()
        ]}}},
        "status": {
            "conditions": [{"type": "Ready", "status": "True" if ready else "False"}],
            "latestCreatedRevisionName": created, "latestReadyRevisionName": ready_rev, "url": url,
            "traffic": [{"latestRevision": True, "percent": latest_pct}] + ([{"revisionName": "rev-1", "percent": 100 - latest_pct}] if latest_pct < 100 else []),
        },
    }


def v2_worker_pool(containers):
    return {"name": "projects/p/locations/r/workerPools/x", "template": {"containers": [{"name": n, "image": i} for n, i in containers.items()]},
            "latestCreatedRevision": "wp-2", "latestReadyRevision": "wp-2"}


def labels(deployment, kind, location=None):
    out = {"dagster-deployment": deployment, "dagster-image": kind, "managed-by": "terraform"}
    if location:
        out["dagster-code-location"] = location
    return out


LISTING = [
    v1_job("dagster-run-worker-pipeline", labels("dagster", "code-server", "pipeline"), OLD["code-server"], OLD["code-server"]),
    v1_job("dagster-tick-pipeline", labels("dagster", "code-server", "pipeline"), OLD["code-server"], OLD["code-server"]),
    v1_job("dagster-wake", labels("dagster", "webserver"), OLD["webserver"]),
    # Another instance in the same project, and an unlabelled job: never selected.
    v1_job("other-run-worker-pipeline", labels("other", "code-server", "pipeline"), OLD["code-server"]),
    v1_job("unrelated", {}, "x"),
]


class SelectJobs(unittest.TestCase):
    def test_selects_this_deployment_by_label(self):
        jobs = d.select_jobs(LISTING, "dagster", None)
        self.assertEqual([j["name"] for j in jobs], ["dagster-run-worker-pipeline", "dagster-tick-pipeline", "dagster-wake"])
        self.assertEqual(jobs[0]["location"], "pipeline")
        self.assertEqual(jobs[0]["current_image_env"], OLD["code-server"])

    def test_restricts_code_server_jobs_to_given_locations(self):
        jobs = d.select_jobs(LISTING, "dagster", ["elsewhere"])
        self.assertEqual([j["name"] for j in jobs], ["dagster-wake"])

    def test_reads_v2_job_shape(self):
        job = {"name": "projects/p/locations/r/jobs/dagster-run-worker-a", "labels": labels("dagster", "code-server", "a"),
               "template": {"template": {"containers": [{"image": "img"}]}}}
        self.assertEqual(d.select_jobs([job], "dagster", None)[0]["name"], "dagster-run-worker-a")


def describer(objs):
    return lambda kind, name: objs.get((kind, name))


class PlanTargets(unittest.TestCase):
    def test_single_instance(self):
        objs = {("service", "dagster"): v1_service({"code-server": OLD["code-server"], "webserver": OLD["webserver"], "daemon": OLD["daemon"], "cloudsql-proxy": "proxy"})}
        t = d.plan_targets("dagster", d.select_jobs(LISTING, "dagster", None), describer(objs), None)
        self.assertEqual(t["mode"], "single-instance")
        self.assertEqual(t["services"], [{"name": "dagster", "containers": ["code-server", "webserver", "daemon"]}])
        self.assertEqual(t["worker_pools"], [])
        self.assertEqual(t["locations"], ["pipeline"])

    def test_single_instance_without_daemon(self):
        objs = {("service", "dagster"): v1_service({"code-server": OLD["code-server"], "webserver": OLD["webserver"]})}
        t = d.plan_targets("dagster", d.select_jobs(LISTING, "dagster", None), describer(objs), None)
        self.assertEqual(t["services"][0]["containers"], ["code-server", "webserver"])

    def test_split(self):
        listing = [
            v1_job("dagster-run-worker-a", labels("dagster", "code-server", "a"), OLD["code-server"]),
            v1_job("dagster-run-worker-b", labels("dagster", "code-server", "b"), OLD["code-server"]),
        ]
        objs = {
            ("service", "dagster-webserver"): v1_service({"webserver": OLD["webserver"]}),
            ("service", "dagster-code-server-a"): v1_service({"code-server": OLD["code-server"]}),
            ("service", "dagster-code-server-b"): v1_service({"code-server": OLD["code-server"]}),
            ("worker-pool", "dagster-daemon"): v2_worker_pool({"daemon": OLD["daemon"]}),
        }
        t = d.plan_targets("dagster", d.select_jobs(listing, "dagster", None), describer(objs), None)
        self.assertEqual(t["mode"], "split")
        self.assertEqual([s["name"] for s in t["services"]], ["dagster-webserver", "dagster-code-server-a", "dagster-code-server-b"])
        self.assertEqual(t["worker_pools"], [{"name": "dagster-daemon", "containers": ["daemon"]}])

    def test_missing_labels_fail_before_anything_changes(self):
        unlabelled = [v1_job("dagster-run-worker-pipeline", {"managed-by": "terraform"}, OLD["code-server"])]
        with self.assertRaisesRegex(d.CheckFailed, "older than this workflow"):
            d.plan_targets("dagster", d.select_jobs(unlabelled, "dagster", None), describer({}), None)

    def test_run_worker_must_be_among_the_labelled(self):
        only_tick = [v1_job("dagster-tick-pipeline", labels("dagster", "code-server", "pipeline"), OLD["code-server"])]
        with self.assertRaisesRegex(d.CheckFailed, "run-worker Job dagster-run-worker-pipeline"):
            d.plan_targets("dagster", d.select_jobs(only_tick, "dagster", None), describer({}), None)

    def test_named_location_must_exist(self):
        with self.assertRaisesRegex(d.CheckFailed, "'missing'"):
            d.plan_targets("dagster", d.select_jobs(LISTING, "dagster", None), describer({}), ["missing"])

    def test_no_service_readable_fails(self):
        with self.assertRaisesRegex(d.CheckFailed, "neither service"):
            d.plan_targets("dagster", d.select_jobs(LISTING, "dagster", None), describer({}), None)


TARGETS = {
    "deployment": "dagster", "mode": "single-instance", "locations": ["pipeline"],
    "services": [{"name": "dagster", "containers": ["code-server", "webserver", "daemon"]}],
    "worker_pools": [],
    "jobs": d.select_jobs(LISTING, "dagster", None),
}


class RollCommands(unittest.TestCase):
    def test_images_only(self):
        first, jobs = d.roll_commands(TARGETS, NEW, "example-project", "us-central1")
        self.assertEqual(len(first), 1)
        svc = first[0]
        self.assertEqual(svc[:5], ["gcloud", "run", "services", "update", "dagster"])
        self.assertIn(f"DAGSTER_CURRENT_IMAGE={NEW['code-server']}", svc)
        for c in ("code-server", "webserver", "daemon"):
            i = svc.index(c)
            self.assertEqual(svc[i - 1:i + 3], ["--container", c, "--image", NEW[c]])
        self.assertEqual([c[4] for c in jobs], ["dagster-run-worker-pipeline", "dagster-tick-pipeline", "dagster-wake"])
        self.assertIn("--update-env-vars", jobs[0])
        self.assertNotIn("--update-env-vars", jobs[2])
        self.assertEqual(jobs[2][jobs[2].index("--image") + 1], NEW["webserver"])
        flat = " ".join(" ".join(c) for c in first + jobs)
        for forbidden in ("--set-env-vars", "--update-secrets", "--set-secrets", "--clear-", "--remove-"):
            self.assertNotIn(forbidden, flat)

    def test_split_rolls_code_servers_then_webserver_then_pool(self):
        targets = {"services": [{"name": "dagster-webserver", "containers": ["webserver"]},
                                {"name": "dagster-code-server-a", "containers": ["code-server"]}],
                   "worker_pools": [{"name": "dagster-daemon", "containers": ["daemon"]}], "jobs": []}
        first, _ = d.roll_commands(targets, NEW, "p", "r")
        self.assertEqual([(c[2], c[4]) for c in first], [("services", "dagster-code-server-a"), ("services", "dagster-webserver"), ("worker-pools", "dagster-daemon")])

    def test_missing_image_fails(self):
        with self.assertRaisesRegex(d.CheckFailed, "no daemon image"):
            d.roll_commands(TARGETS, {**NEW, "daemon": ""}, "p", "r")


class Verify(unittest.TestCase):
    def now(self, images):
        return [dict(j, image=images[j["kind"]], current_image_env=images[j["kind"]] if j["kind"] == "code-server" else None) for j in TARGETS["jobs"]]

    def test_all_new(self):
        objs = {("service", "dagster"): v1_service(NEW)}
        r = d.verify(TARGETS, NEW, describer(objs), self.now(NEW))
        self.assertTrue(r["ok"], r["problems"])

    def test_old_job_fails(self):
        objs = {("service", "dagster"): v1_service(NEW)}
        jobs = self.now(NEW)
        jobs[1]["image"] = OLD["code-server"]
        r = d.verify(TARGETS, NEW, describer(objs), jobs)
        self.assertFalse(r["ok"])
        self.assertTrue(any("dagster-tick-pipeline" in p for p in r["problems"]))

    def test_traffic_not_on_latest_fails(self):
        objs = {("service", "dagster"): v1_service(NEW, latest_pct=0)}
        r = d.verify(TARGETS, NEW, describer(objs), self.now(NEW))
        self.assertTrue(any("traffic" in p for p in r["problems"]))

    def test_not_ready_fails(self):
        objs = {("service", "dagster"): v1_service(NEW, ready=False, ready_rev="rev-1")}
        r = d.verify(TARGETS, NEW, describer(objs), self.now(NEW))
        self.assertTrue(any("not Ready" in p for p in r["problems"]))

    def test_vanished_job_fails(self):
        objs = {("service", "dagster"): v1_service(NEW)}
        r = d.verify(TARGETS, NEW, describer(objs), self.now(NEW)[:2])
        self.assertTrue(any("dagster-wake: no longer found" in p for p in r["problems"]))

    def test_worker_pool(self):
        self.assertEqual(d.check_worker_pool(v2_worker_pool({"daemon": NEW["daemon"]}), "dagster-daemon", {"daemon": NEW["daemon"]}), [])
        self.assertTrue(d.check_worker_pool(v2_worker_pool({"daemon": OLD["daemon"]}), "dagster-daemon", {"daemon": NEW["daemon"]}))


def workspace(locations, status="LOADED", typename="RepositoryLocation", assets=3, message=""):
    return {"data": {
        "workspaceOrError": {"__typename": "Workspace", "locationEntries": [
            {"name": loc, "loadStatus": status, "locationOrLoadError": {"__typename": typename, "message": message}} for loc in locations]},
        "assetNodes": [{"id": f"{loc}{i}", "repository": {"location": {"name": loc}}} for loc in locations for i in range(assets)],
    }}


class Graphql(unittest.TestCase):
    def test_all_loaded(self):
        r = d.evaluate_workspace(workspace(["a", "b"]), ["a", "b"])
        self.assertEqual((r["loading"], r["locations"]["b"]["assets"]), (False, 3))

    def test_load_error_fails(self):
        with self.assertRaisesRegex(d.CheckFailed, "load error"):
            d.evaluate_workspace(workspace(["a"], typename="PythonError", message="ImportError"), ["a"])

    def test_zero_assets_fails(self):
        with self.assertRaisesRegex(d.CheckFailed, "zero assets"):
            d.evaluate_workspace(workspace(["a"], assets=0), ["a"])

    def test_missing_location_fails(self):
        with self.assertRaisesRegex(d.CheckFailed, "not in the workspace"):
            d.evaluate_workspace(workspace(["other"]), ["a"])

    def test_loading_asks_again(self):
        self.assertTrue(d.evaluate_workspace(workspace(["a"], status="LOADING"), ["a"])["loading"])

    def run_check(self, answers):
        answers = list(answers)
        return d.graphql_check("https://x", "t", ["a"], 30, 30, sleep=lambda s: None,
                               post=lambda url, token, query, timeout=60.0: answers.pop(0))

    def test_cold_start_then_ok(self):
        r = self.run_check([(503, ""), (200, json.dumps({"data": {"version": "1.13.33"}})), (200, json.dumps(workspace(["a"])))])
        self.assertEqual(r["dagster_version"], "1.13.33")

    def test_refusal_fails_at_once(self):
        with self.assertRaisesRegex(d.CheckFailed, "refused"):
            self.run_check([(302, "")])


class CompareExport(unittest.TestCase):
    def write(self, tmp, name, value):
        p = Path(tmp) / name
        p.write_text(value if isinstance(value, str) else json.dumps(value))
        return p

    def test_same_values_any_formatting_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = self.write(tmp, "a.json", '{"nightly": {"crons": ["0 6 * * *"], "time_zone": "Etc/UTC"}}')
            b = self.write(tmp, "b.json", json.dumps({"nightly": {"time_zone": "Etc/UTC", "crons": ["0 6 * * *"]}}, indent=2))
            self.assertEqual(d.compare_export(a, b), [])

    def test_stale_fails_and_names_the_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = self.write(tmp, "a.json", {"nightly": {"crons": ["0 6 * * *"]}})
            b = self.write(tmp, "b.json", {"nightly": {"crons": ["0 7 * * *"]}, "hourly": {"crons": ["0 * * * *"]}})
            diffs = d.compare_export(a, b)
            self.assertEqual(len(diffs), 2)
            self.assertTrue(diffs[0].startswith("hourly: in the fresh export"))

    def test_names_the_entry_inside_the_variable(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = self.write(tmp, "a.json", {"schedules": {"nightly": {"crons": ["0 6 * * *"]}, "weekly": {"crons": ["0 6 * * 1"]}}})
            b = self.write(tmp, "b.json", {"schedules": {"nightly": {"crons": ["0 7 * * *"]}, "weekly": {"crons": ["0 6 * * 1"]}}})
            self.assertEqual([x.split(":")[0] for x in d.compare_export(a, b)], ["schedules.nightly"])

    def test_uncommitted_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            b = self.write(tmp, "b.json", {})
            self.assertTrue(d.compare_export(Path(tmp) / "missing.json", b))

    def test_cli_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            a = self.write(tmp, "a.json", {"x": 1})
            b = self.write(tmp, "b.json", {"x": 1})
            c = self.write(tmp, "c.json", {"x": 2})
            self.assertEqual(d.main(["compare-export", "--committed", str(a), "--fresh", str(b)]), 0)
            self.assertEqual(d.main(["compare-export", "--committed", str(a), "--fresh", str(c)]), 1)


class Report(unittest.TestCase):
    def env(self, **outcomes):
        e = {"DEPLOY_SHA": "f" * 40, "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "1", "GITHUB_EVENT_NAME": "push",
             "GITHUB_REF_NAME": "main", "DEPLOYMENT": "dagster",
             "IMAGE_CODE_SERVER": NEW["code-server"], "IMAGE_WEBSERVER": NEW["webserver"], "IMAGE_DAEMON": NEW["daemon"],
             "SOURCE_CODE_SERVER": "built", "SOURCE_WEBSERVER": "reused", "SOURCE_DAEMON": "built"}
        e.update({f"OUTCOME_{k.upper()}": v for k, v in outcomes.items()})
        return e

    def test_success(self):
        with tempfile.TemporaryDirectory() as tmp:
            objs = {("service", "dagster"): v1_service(NEW)}
            jobs = [dict(j, image=NEW[j["kind"]]) for j in TARGETS["jobs"]]
            Path(tmp, "verify.json").write_text(json.dumps(d.verify(TARGETS, NEW, describer(objs), jobs)))
            text, ok = d.build_report(self.env(resolve="success", auth="success", find="success", build="success", roll="success"), Path(tmp))
            self.assertTrue(ok)
            self.assertIn("SUCCESS", text)
            self.assertIn("dagster-wake", text)
            self.assertIn("verify is off", text)

    def test_failure_names_first_failed_step(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "targets.json").write_text(json.dumps(TARGETS))
            text, ok = d.build_report(self.env(resolve="success", auth="success", find="success", build="success", roll="failure"), Path(tmp))
            self.assertFalse(ok)
            self.assertIn('FAILED at step "roll and verify the images"', text)
            self.assertIn("Found to roll", text)
            self.assertIn("stopped halfway", text)

    def test_labels_missing_reports_find(self):
        with tempfile.TemporaryDirectory() as tmp:
            text, ok = d.build_report(self.env(resolve="success", auth="success", find="failure"), Path(tmp))
            self.assertIn('FAILED at step "find what to roll"', text)


if __name__ == "__main__":
    unittest.main()
