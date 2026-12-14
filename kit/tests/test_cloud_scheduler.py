"""The tick and the scheduler class against a real local Dagster instance.

These pin Dagster's private scheduler APIs: run them before upgrading Dagster.
Each test gets a fresh DAGSTER_HOME with sqlite storage; the run launcher is
Dagster's own test launcher, which records launches and executes nothing; the
Cloud Scheduler client is faked.
"""

from __future__ import annotations

import json
import logging
import subprocess
import sys
import textwrap
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

import pytest
from conftest import EXAMPLE, KIT
from dagster import DagsterInstance
from dagster._core.definitions.selector import InstigatorSelector
from dagster._core.scheduler.instigation import InstigatorStatus, TickStatus
from dagster._core.storage.dagster_run import DagsterRunStatus, RunsFilter
from dagster._core.storage.tags import (
    SCHEDULE_NAME_TAG,
    SCHEDULED_EXECUTION_TIME_TAG,
    TICK_ID_TAG,
)
from dagster._core.test_utils import freeze_time
from dagster._core.workspace.context import WorkspaceProcessContext
from dagster._core.workspace.load_target import InProcessWorkspaceLoadTarget
from dagster._daemon.controller import create_daemons_from_instance

import cloud_scheduler

TESTS = Path(__file__).resolve().parent
MODULE = "schedule_defs"
LOCATION = "pipeline"
UTC = timezone.utc

OUR_SCHEDULER = """
scheduler:
  module: cloud_scheduler
  class: CloudSchedulerScheduler
  config:
    project: test-project
    region: test-region
    name_prefix: dagster
"""
MOCK_LAUNCHER = """
run_coordinator:
  module: dagster.core.run_coordinator
  class: DefaultRunCoordinator
run_launcher:
  module: dagster._core.test_utils
  class: MockedRunLauncher
"""
QUEUED = """
run_coordinator:
  module: dagster.core.run_coordinator
  class: QueuedRunCoordinator
"""
TELEMETRY = "telemetry:\n  enabled: false\n"


class FakeSchedulerClient:
    """Cloud Scheduler: list, pause, resume. States are ENABLED or PAUSED."""

    def __init__(self, job_ids=(), fail: Exception | None = None):
        self.parent = "projects/test-project/locations/test-region"
        self.jobs = {f"{self.parent}/jobs/{j}": "ENABLED" for j in job_ids}
        self.fail = fail
        self.calls: list[tuple[str, str]] = []

    def list_jobs(self, request):
        self.calls.append(("list", request["parent"]))
        if self.fail is not None:
            raise self.fail
        assert request["parent"] == self.parent
        return [SimpleNamespace(name=n, state=SimpleNamespace(name=s)) for n, s in self.jobs.items()]

    def pause_job(self, request):
        self.calls.append(("pause", request["name"]))
        self.jobs[request["name"]] = "PAUSED"

    def resume_job(self, request):
        self.calls.append(("resume", request["name"]))
        self.jobs[request["name"]] = "ENABLED"


HOURLY_JOBS = ["dagster-schedule-hourly-0123abcd", "dagster-schedule-hourly-89abcdef"]
OTHER_JOBS = [
    "dagster-schedule-hourly_x-0123abcd",  # another schedule whose name starts the same
    "dagster-schedule-nightly-0123abcd",
    "other-schedule-hourly-0123abcd",  # another deployment's prefix
    "dagster-wake-hourly",
]


@pytest.fixture(autouse=True)
def cloud(monkeypatch):
    fake = FakeSchedulerClient(HOURLY_JOBS + OTHER_JOBS)
    monkeypatch.setattr(cloud_scheduler, "_scheduler_client", lambda: fake)
    return fake


@pytest.fixture
def make_instance(tmp_path, monkeypatch):
    """A real Dagster instance in a temporary DAGSTER_HOME, from a dagster.yaml."""
    monkeypatch.chdir(TESTS)
    monkeypatch.delenv(cloud_scheduler.WAKE_URL_ENV, raising=False)
    monkeypatch.delenv(cloud_scheduler.WAKE_AUTH_ENV, raising=False)
    monkeypatch.delenv(cloud_scheduler.NO_DAEMON_ENV, raising=False)
    opened = []

    def make(yaml: str = OUR_SCHEDULER + MOCK_LAUNCHER) -> DagsterInstance:
        home = tmp_path / f"home{len(opened)}"
        home.mkdir()
        (home / "dagster.yaml").write_text(yaml + TELEMETRY)
        instance = DagsterInstance.from_config(str(home))
        opened.append(instance)
        return instance

    yield make
    for instance in opened:
        instance.dispose()


@pytest.fixture
def instance(make_instance):
    return make_instance()


def at(*args) -> datetime:
    return datetime(*args, tzinfo=UTC)


def remote_schedule(instance, name):
    origin = cloud_scheduler._code_location_origin(MODULE, LOCATION)
    with WorkspaceProcessContext(instance, InProcessWorkspaceLoadTarget(origin)) as context:
        return cloud_scheduler._find_schedule(context, LOCATION, name)


def ticks(instance, name):
    schedule = remote_schedule(instance, name)
    return instance.get_ticks(schedule.get_remote_origin_id(), schedule.selector_id)


def runs(instance, name):
    return instance.get_runs(RunsFilter(tags={SCHEDULE_NAME_TAG: name}))


def fire(instance, name, now):
    return cloud_scheduler.fire(instance, MODULE, LOCATION, name, now=now)


# --- Proof 1 and 2: one named schedule fires, with a native tick and run --------


def test_fires_one_named_schedule_with_native_tick_and_run(instance):
    with freeze_time(at(2026, 12, 12, 9, 30)):
        instance.start_schedule(remote_schedule(instance, "hourly"))

    result = fire(instance, "hourly", at(2026, 12, 12, 10, 0, 7))

    assert result.fired and not result.errors and len(result.run_ids) == 1
    [tick] = ticks(instance, "hourly")
    assert tick.status == TickStatus.SUCCESS
    assert tick.timestamp == at(2026, 12, 12, 10, 0).timestamp()
    assert tick.run_ids == result.run_ids
    # Tick history is keyed by location, repository and name only, so a
    # webserver loading the same location over gRPC reads this tick.
    assert tick.selector_id == InstigatorSelector(location_name=LOCATION, repository_name="__repository__", name="hourly").get_id()

    [run] = runs(instance, "hourly")
    assert run.run_id == tick.run_ids[0]
    assert run.job_name == "noop_job"
    assert run.tags[SCHEDULE_NAME_TAG] == "hourly"
    assert run.tags[SCHEDULED_EXECUTION_TIME_TAG] == "2026-12-12T10:00:00+00:00"
    assert run.tags[TICK_ID_TAG] == str(tick.tick_id)
    assert run.remote_job_origin.location_name == LOCATION
    assert run.status == DagsterRunStatus.STARTING  # the mocked launcher ran nothing
    assert [r.run_id for r in instance.run_launcher.queue()] == [run.run_id]

    # Only the named schedule was evaluated.
    assert ticks(instance, "nightly") == [] and runs(instance, "nightly") == []
    assert ticks(instance, "every_minute") == []


# --- Proof 3: a second tick for the same cron time launches nothing -------------


def test_second_tick_for_the_same_cron_time_launches_nothing(instance):
    with freeze_time(at(2026, 12, 12, 9, 30)):
        instance.start_schedule(remote_schedule(instance, "hourly"))
    first = fire(instance, "hourly", at(2026, 12, 12, 10, 0, 5))
    again = fire(instance, "hourly", at(2026, 12, 12, 10, 0, 50))  # a Cloud Scheduler retry

    assert len(first.run_ids) == 1
    assert again.fired and again.run_ids == [] and not again.errors
    assert len(ticks(instance, "hourly")) == 1
    assert len(runs(instance, "hourly")) == 1

    later = fire(instance, "hourly", at(2026, 12, 12, 11, 0, 3))
    assert len(later.run_ids) == 1
    assert [t.timestamp for t in ticks(instance, "hourly")] == [
        at(2026, 12, 12, 11).timestamp(),
        at(2026, 12, 12, 10).timestamp(),
    ]


def test_a_late_tick_fires_only_the_latest_missed_time(instance):
    with freeze_time(at(2026, 12, 12, 9, 30)):
        instance.start_schedule(remote_schedule(instance, "hourly"))
    result = fire(instance, "hourly", at(2026, 12, 12, 13, 0, 2))
    assert len(result.run_ids) == 1
    [run] = runs(instance, "hourly")
    assert run.tags[SCHEDULED_EXECUTION_TIME_TAG] == "2026-12-12T13:00:00+00:00"


# --- Proof 4: off launches nothing; the UI's toggle turns it on ------------------


def test_off_schedule_launches_nothing_until_switched_on(instance, cloud):
    parent = cloud.parent + "/jobs/"
    off = fire(instance, "hourly", at(2026, 12, 12, 10, 0, 5))  # STOPPED by default
    assert not off.fired and off.run_ids == []
    assert ticks(instance, "hourly") == [] and runs(instance, "hourly") == []
    # The module created its jobs enabled; the first tick finds it off and pauses them.
    assert off.paused_jobs == [parent + j for j in HOURLY_JOBS]
    assert all(cloud.jobs[parent + j] == "PAUSED" for j in HOURLY_JOBS)

    # The call the UI's toggle makes (dagster-graphql's start_schedule mutation).
    with freeze_time(at(2026, 12, 12, 10, 20)):
        state = instance.start_schedule(remote_schedule(instance, "hourly"))
    assert state.status == InstigatorStatus.RUNNING

    on = fire(instance, "hourly", at(2026, 12, 12, 11, 0, 5))
    assert on.fired and len(on.run_ids) == 1
    [run] = runs(instance, "hourly")
    assert run.tags[SCHEDULED_EXECUTION_TIME_TAG] == "2026-12-12T11:00:00+00:00"

    schedule = remote_schedule(instance, "hourly")
    with freeze_time(at(2026, 12, 12, 11, 30)):
        instance.stop_schedule(schedule.get_remote_origin_id(), schedule.selector_id, schedule)
    assert not fire(instance, "hourly", at(2026, 12, 12, 12, 0, 5)).fired
    assert len(runs(instance, "hourly")) == 1


def test_default_running_schedule_with_no_stored_state_fires(instance):
    schedule = remote_schedule(instance, "nightly")
    assert instance.get_instigator_state(schedule.get_remote_origin_id(), schedule.selector_id) is None

    # 02:00 in New York is 07:00 UTC in December.
    result = fire(instance, "nightly", at(2026, 12, 12, 7, 0, 4))

    assert len(result.run_ids) == 1
    [run] = runs(instance, "nightly")
    assert run.tags[SCHEDULED_EXECUTION_TIME_TAG] == "2026-12-12T07:00:00+00:00"
    state = instance.get_instigator_state(schedule.get_remote_origin_id(), schedule.selector_id)
    assert state.status == InstigatorStatus.DECLARED_IN_CODE
    assert fire(instance, "nightly", at(2026, 12, 12, 7, 1)).run_ids == []


def test_forced_run_on_a_fresh_deployment_fires_the_latest_cron_time_once(instance):
    """A Cloud Scheduler job run by hand hours after the cron time, before the
    schedule has ever ticked (the README's quick start, step 9)."""
    schedule = remote_schedule(instance, "nightly")
    assert instance.get_instigator_state(schedule.get_remote_origin_id(), schedule.selector_id) is None

    # 10:00 in New York: the latest due 02:00 (07:00 UTC) is 8 hours back.
    first = fire(instance, "nightly", at(2026, 12, 12, 15, 0, 0))
    assert len(first.run_ids) == 1
    [run] = runs(instance, "nightly")
    assert run.tags[SCHEDULED_EXECUTION_TIME_TAG] == "2026-12-12T07:00:00+00:00"

    # Forced again before the next cron time: nothing, and no failure.
    again = fire(instance, "nightly", at(2026, 12, 12, 15, 5, 0))
    assert again.fired and again.run_ids == [] and not again.errors
    assert len(runs(instance, "nightly")) == 1


def test_default_running_schedule_switched_off_and_reset(instance, cloud):
    schedule = remote_schedule(instance, "nightly")
    instance.stop_schedule(schedule.get_remote_origin_id(), schedule.selector_id, schedule)
    assert not fire(instance, "nightly", at(2026, 12, 12, 7, 0, 4)).fired

    with freeze_time(at(2026, 12, 12, 8)):
        instance.reset_schedule(schedule)  # back to the default: running
    assert len(fire(instance, "nightly", at(2026, 12, 13, 7, 0, 4)).run_ids) == 1


# --- Jobs start enabled; a tick that finds its schedule off pauses them -----------


def test_off_tick_pauses_only_this_schedules_enabled_jobs(instance, cloud):
    parent = cloud.parent + "/jobs/"
    first = fire(instance, "hourly", at(2026, 12, 12, 10, 0, 5))
    assert first.paused_jobs == [parent + j for j in HOURLY_JOBS]
    assert all(cloud.jobs[parent + j] == "ENABLED" for j in OTHER_JOBS)

    # Already paused: a later off tick (a retry, or a manual run) changes nothing.
    cloud.calls.clear()
    again = fire(instance, "hourly", at(2026, 12, 12, 11, 0, 5))
    assert again.paused_jobs == [] and [c for c in cloud.calls if c[0] != "list"] == []


def test_cron_change_while_switched_on_keeps_firing(instance, cloud):
    """Ships off, switched on in the UI, then its cron changes: the new job is
    created enabled, as every job is, and its first tick fires."""
    parent = cloud.parent + "/jobs/"
    with freeze_time(at(2026, 12, 12, 9, 30)):
        instance.start_schedule(remote_schedule(instance, "hourly"))
    new_job = parent + "dagster-schedule-hourly-fedcba98"
    cloud.jobs[new_job] = "ENABLED"

    result = fire(instance, "hourly", at(2026, 12, 12, 10, 0, 5))
    assert result.fired and len(result.run_ids) == 1 and result.paused_jobs == []
    assert cloud.jobs[new_job] == "ENABLED"


def test_cron_change_while_switched_off_pauses_the_new_job(instance, cloud):
    """The reverse: on by default, switched off in the UI, then its cron
    changes. The new job starts enabled; its first tick fires nothing and
    pauses it."""
    parent = cloud.parent + "/jobs/"
    schedule = remote_schedule(instance, "nightly")
    instance.stop_schedule(schedule.get_remote_origin_id(), schedule.selector_id, schedule)
    assert cloud.jobs[parent + "dagster-schedule-nightly-0123abcd"] == "PAUSED"
    new_job = parent + "dagster-schedule-nightly-fedcba98"
    cloud.jobs[new_job] = "ENABLED"

    result = fire(instance, "nightly", at(2026, 12, 12, 7, 0, 4))
    assert not result.fired and result.run_ids == [] and runs(instance, "nightly") == []
    assert result.paused_jobs == [new_job] and cloud.jobs[new_job] == "PAUSED"


def test_off_tick_pause_failure_is_logged_and_never_fails(instance, cloud, caplog):
    cloud.fail = RuntimeError("permission denied")
    with caplog.at_level(logging.ERROR, logger="dagster.cloud_scheduler"):
        result = cloud_scheduler.tick(MODULE, LOCATION, "hourly", instance, at(2026, 12, 12, 10, 0, 5))
    assert not result.fired and result.paused_jobs == []
    assert "could not pause" in caplog.text and "permission denied" in caplog.text


def test_day_of_month_or_day_of_week(instance):
    """`0 0 1 * MON` fires on a Monday that is not the 1st, as Cloud Scheduler does."""
    monday = at(2026, 12, 14, 0, 0, 3)
    assert monday.weekday() == 0
    assert len(fire(instance, "first_or_monday", monday).run_ids) == 1
    assert len(fire(instance, "first_or_monday", at(2027, 1, 1, 0, 0, 3)).run_ids) == 1  # a Friday


def test_failed_evaluation_fails_the_tick_and_a_retry_reevaluates(instance, monkeypatch):
    from schedule_defs import FAIL_ENV

    monkeypatch.setenv(FAIL_ENV, "1")
    failed = fire(instance, "flaky", at(2026, 12, 12, 10, 30, 2))
    assert failed.errors and "flaky schedule evaluation failed" in failed.errors[0].to_string()
    [tick] = ticks(instance, "flaky")
    assert tick.status == TickStatus.FAILURE

    with pytest.raises(cloud_scheduler.TickError, match="flaky schedule evaluation failed"):
        cloud_scheduler.tick(MODULE, LOCATION, "flaky", instance, at(2026, 12, 12, 10, 30, 40))

    monkeypatch.delenv(FAIL_ENV)
    retried = fire(instance, "flaky", at(2026, 12, 12, 10, 31, 30))
    assert len(retried.run_ids) == 1 and not retried.errors
    [tick] = ticks(instance, "flaky")  # the same tick, now a success
    assert tick.status == TickStatus.SUCCESS and tick.run_ids == retried.run_ids


def test_unknown_schedule_or_unloadable_location_fails(instance):
    with pytest.raises(cloud_scheduler.TickError, match="not found"):
        fire(instance, "no_such_schedule", at(2026, 12, 12, 10))
    with pytest.raises(cloud_scheduler.TickError, match="did not load"):
        cloud_scheduler.fire(instance, "no_such_module", LOCATION, "hourly", now=at(2026, 12, 12))


# --- Proof 5: the class takes the scheduler daemon away; toggles reach it --------


def test_scheduler_daemon_is_required_only_for_the_default_class(make_instance):
    default = make_instance(MOCK_LAUNCHER)
    assert "SCHEDULER" in default.get_required_daemon_types()

    ours = make_instance()
    assert isinstance(ours.scheduler, cloud_scheduler.CloudSchedulerScheduler)
    required = ours.get_required_daemon_types()
    assert "SCHEDULER" not in required
    assert "SENSOR" in required  # the daemon still runs sensors
    assert "SCHEDULER" not in [d.daemon_type() for d in create_daemons_from_instance(ours)]


def test_toggle_pauses_and_resumes_only_this_schedules_jobs(instance, cloud):
    schedule = remote_schedule(instance, "hourly")
    parent = cloud.parent + "/jobs/"

    instance.start_schedule(schedule)  # its jobs are already enabled: nothing to do
    assert [c for c in cloud.calls if c[0] != "list"] == []

    instance.stop_schedule(schedule.get_remote_origin_id(), schedule.selector_id, schedule)
    assert [c for c in cloud.calls if c[0] != "list"] == [("pause", parent + j) for j in HOURLY_JOBS]
    assert all(cloud.jobs[parent + j] == "ENABLED" for j in OTHER_JOBS)
    state = instance.get_instigator_state(schedule.get_remote_origin_id(), schedule.selector_id)
    assert state.status == InstigatorStatus.STOPPED

    cloud.calls.clear()
    instance.start_schedule(schedule)
    assert [c for c in cloud.calls if c[0] != "list"] == [("resume", parent + j) for j in HOURLY_JOBS]

    cloud.calls.clear()
    instance.reset_schedule(schedule)  # hourly's default is stopped
    assert [c for c in cloud.calls if c[0] != "list"] == [("pause", parent + j) for j in HOURLY_JOBS]

    # stop without the remote schedule (the UI can stop a schedule whose code is gone)
    nightly = remote_schedule(instance, "nightly")
    cloud.calls.clear()
    instance.stop_schedule(nightly.get_remote_origin_id(), nightly.selector_id, nightly)
    assert cloud.calls[-1] == ("pause", parent + "dagster-schedule-nightly-0123abcd")


def test_cloud_scheduler_failure_never_fails_the_toggle(instance, cloud, caplog):
    cloud.fail = RuntimeError("permission denied")
    schedule = remote_schedule(instance, "hourly")
    # Started before the tick's time: the start is stored with the real clock.
    with caplog.at_level(logging.ERROR, logger="dagster.cloud_scheduler"), freeze_time(at(2026, 12, 12, 10, 30)):
        state = instance.start_schedule(schedule)
    assert state.status == InstigatorStatus.RUNNING
    assert "could not resume" in caplog.text and "permission denied" in caplog.text
    assert len(fire(instance, "hourly", at(2026, 12, 12, 11, 0, 1)).run_ids) == 1


def test_unconfigured_class_pauses_nothing(make_instance, cloud):
    instance = make_instance(
        "scheduler:\n  module: cloud_scheduler\n  class: CloudSchedulerScheduler\n" + MOCK_LAUNCHER
    )
    schedule = remote_schedule(instance, "hourly")
    assert instance.start_schedule(schedule).status == InstigatorStatus.RUNNING
    assert cloud.calls == []


# --- The tick command: refusals and the queued coordinator's wake ----------------


def test_tick_refuses_without_the_scheduler_class(make_instance):
    instance = make_instance(MOCK_LAUNCHER)
    with pytest.raises(cloud_scheduler.TickError, match="scheduler:"):
        cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 0, 1))
    assert runs(instance, "nightly") == []


class FakeResponse:
    status = 200

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


@pytest.fixture
def wake_requests(monkeypatch):
    sent = []

    def urlopen(request, timeout):
        sent.append(request)
        return FakeResponse()

    monkeypatch.setattr(cloud_scheduler, "_urlopen", urlopen)
    monkeypatch.setattr(cloud_scheduler, "_access_token", lambda: "access-123")
    monkeypatch.setattr(cloud_scheduler, "_id_token", lambda audience: f"id-for-{audience}")
    return sent


URL = "https://dagster.example.test/server_info"


@pytest.mark.parametrize(
    "auth, header",
    [(None, None), ("access_token", "Bearer access-123"), ("id_token", "Bearer id-for-https://dagster.example.test")],
)
def test_queued_coordinator_ends_with_a_wake(make_instance, wake_requests, monkeypatch, auth, header):
    instance = make_instance(OUR_SCHEDULER + QUEUED)
    monkeypatch.setenv(cloud_scheduler.WAKE_URL_ENV, URL)
    if auth:
        monkeypatch.setenv(cloud_scheduler.WAKE_AUTH_ENV, auth)

    result = cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 0, 3))

    assert result.woke
    [run] = runs(instance, "nightly")
    assert run.status == DagsterRunStatus.QUEUED
    [request] = wake_requests
    assert request.full_url == URL and request.get_method() == "GET"
    assert request.get_header("Authorization") == header


def test_no_wake_when_off_unset_or_not_queued(make_instance, wake_requests, monkeypatch):
    queued = make_instance(OUR_SCHEDULER + QUEUED)
    cloud_scheduler.tick(MODULE, LOCATION, "nightly", queued, at(2026, 12, 12, 7, 0, 3))  # no URL
    monkeypatch.setenv(cloud_scheduler.WAKE_URL_ENV, URL)
    assert not cloud_scheduler.tick(MODULE, LOCATION, "hourly", queued, at(2026, 12, 12, 8)).woke
    direct = make_instance()
    assert not cloud_scheduler.tick(MODULE, LOCATION, "nightly", direct, at(2026, 12, 12, 7, 0, 3)).woke
    assert wake_requests == []


def test_failed_wake_fails_the_tick(make_instance, monkeypatch):
    instance = make_instance(OUR_SCHEDULER + QUEUED)
    monkeypatch.setenv(cloud_scheduler.WAKE_URL_ENV, URL)

    def refuse(request, timeout):
        raise OSError("connection refused")

    monkeypatch.setattr(cloud_scheduler, "_urlopen", refuse)
    with pytest.raises(cloud_scheduler.TickError, match="wake request failed"):
        cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 0, 3))
    assert len(runs(instance, "nightly")) == 1  # the run is queued all the same


def queued_with_wake_url(make_instance, monkeypatch):
    instance = make_instance(OUR_SCHEDULER + QUEUED)
    monkeypatch.setenv(cloud_scheduler.WAKE_URL_ENV, URL)
    return instance


def test_skipped_tick_does_not_wake(make_instance, wake_requests, monkeypatch):
    instance = queued_with_wake_url(make_instance, monkeypatch)

    result = cloud_scheduler.tick(MODULE, LOCATION, "skipping", instance, at(2026, 12, 12, 10, 15, 3))

    assert result.fired and result.run_ids == [] and not result.woke
    [tick] = ticks(instance, "skipping")
    assert tick.status == TickStatus.SKIPPED
    assert runs(instance, "skipping") == [] and wake_requests == []


def test_firing_tick_wakes_once(make_instance, wake_requests, monkeypatch):
    instance = queued_with_wake_url(make_instance, monkeypatch)

    result = cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 0, 3))

    assert len(result.run_ids) == 1 and result.woke
    assert len(wake_requests) == 1


def test_retry_after_a_failed_wake_wakes_for_the_still_queued_run(make_instance, wake_requests, monkeypatch):
    instance = queued_with_wake_url(make_instance, monkeypatch)

    def refuse(request, timeout):
        raise OSError("connection refused")

    with monkeypatch.context() as m:
        m.setattr(cloud_scheduler, "_urlopen", refuse)
        with pytest.raises(cloud_scheduler.TickError, match="wake request failed"):
            cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 0, 3))
    [run] = runs(instance, "nightly")
    assert run.status == DagsterRunStatus.QUEUED

    # The tick Job's retry: the cron time already fired, so nothing is submitted,
    # but the run the first attempt queued still waits for a daemon.
    retry = cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 1, 10))

    assert retry.fired and retry.run_ids == [] and retry.woke
    assert len(wake_requests) == 1
    assert [r.run_id for r in runs(instance, "nightly")] == [run.run_id]
    assert len(ticks(instance, "nightly")) == 1


def test_retry_with_no_queued_run_does_not_wake(make_instance, wake_requests, monkeypatch):
    from dagster._core.events import DagsterEvent, DagsterEventType

    instance = queued_with_wake_url(make_instance, monkeypatch)
    first = cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 0, 3))
    assert first.woke and len(wake_requests) == 1
    # The daemon dequeued and started it.
    [run] = runs(instance, "nightly")
    instance.report_dagster_event(
        DagsterEvent(DagsterEventType.RUN_START.value, job_name=run.job_name), run_id=run.run_id
    )
    assert instance.get_run_by_id(run.run_id).status == DagsterRunStatus.STARTED
    # Another schedule's queued run is not this schedule's to wake for.
    with freeze_time(at(2026, 12, 12, 6, 30)):
        instance.start_schedule(remote_schedule(instance, "hourly"))
    cloud_scheduler.tick(MODULE, LOCATION, "hourly", instance, at(2026, 12, 12, 7, 0, 4))
    assert len(wake_requests) == 2 and runs(instance, "hourly")[0].status == DagsterRunStatus.QUEUED

    retry = cloud_scheduler.tick(MODULE, LOCATION, "nightly", instance, at(2026, 12, 12, 7, 1, 10))

    assert retry.fired and retry.run_ids == [] and not retry.woke
    assert len(wake_requests) == 2


def test_no_daemon_with_queued_coordinator_fires_nothing(make_instance, monkeypatch):
    monkeypatch.setenv(cloud_scheduler.NO_DAEMON_ENV, "1")
    queued = make_instance(OUR_SCHEDULER + QUEUED)
    with pytest.raises(cloud_scheduler.TickError, match="no daemon"):
        cloud_scheduler.tick(MODULE, LOCATION, "nightly", queued, at(2026, 12, 12, 7, 0, 3))
    assert runs(queued, "nightly") == [] and ticks(queued, "nightly") == []
    direct = make_instance()  # default run coordinator: the tick launches the run itself
    cloud_scheduler.tick(MODULE, LOCATION, "nightly", direct, at(2026, 12, 12, 7, 0, 3))
    assert len(runs(direct, "nightly")) == 1


# --- The command line, end to end in a subprocess ----------------------------------


def run_cli(home: Path, *args: str):
    env = {
        "PATH": "/usr/bin:/bin",
        "PYTHONPATH": str(KIT),
        "PYTHONDONTWRITEBYTECODE": "1",
        "DAGSTER_HOME": str(home),
        "GOOGLE_APPLICATION_CREDENTIALS": "/nonexistent",
    }
    return subprocess.run(
        [sys.executable, "-m", "cloud_scheduler", *args],
        cwd=TESTS,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )


def tick_args(name):
    return ["tick", "--module", MODULE, "--code-location", LOCATION, "--schedule", name]


def test_cli_tick_fires_and_is_idempotent(make_instance):
    instance = make_instance()
    home = Path(instance.root_directory)

    first = run_cli(home, *tick_args("every_minute"))
    second = run_cli(home, *tick_args("every_minute"))
    assert first.returncode == 0, first.stderr
    assert second.returncode == 0, second.stderr
    # The tick logs at INFO, but not alembic's plugin setup lines from Dagster's
    # storage (several per tick, before any Dagster line).
    assert "INFO alembic" not in first.stderr, first.stderr

    fired = runs(instance, "every_minute")
    # Two calls in the same minute fire once; across a minute boundary, twice.
    assert 1 <= len(fired) <= 2
    assert len(ticks(instance, "every_minute")) == len(fired)

    # Off: fires nothing and exits 0. Its pause cannot reach Cloud Scheduler
    # here (no credentials), which is logged and does not fail the tick.
    off = run_cli(home, *tick_args("hourly"))
    assert off.returncode == 0 and "is off" in off.stderr
    assert "could not pause" in off.stderr


def test_cli_tick_refuses_the_default_scheduler(make_instance):
    instance = make_instance(MOCK_LAUNCHER)
    result = run_cli(Path(instance.root_directory), *tick_args("every_minute"))
    assert result.returncode != 0
    assert "scheduler:" in result.stderr and "CloudSchedulerScheduler" in result.stderr
    assert runs(instance, "every_minute") == []


def test_cli_tick_fails_on_failed_evaluation(make_instance):
    instance = make_instance()
    home = Path(instance.root_directory)
    env_run = subprocess.run(
        [sys.executable, "-m", "cloud_scheduler", *tick_args("flaky")],
        cwd=TESTS,
        env={
            "PATH": "/usr/bin:/bin",
            "PYTHONPATH": str(KIT),
            "PYTHONDONTWRITEBYTECODE": "1",
            "DAGSTER_HOME": str(home),
            "SCHEDULE_DEFS_FAIL": "1",
        },
        capture_output=True,
        text=True,
        timeout=120,
    )
    # flaky is due at :30 of each hour; it only fails if that time has a tick to
    # evaluate, which it always has on the first call (the state starts there).
    assert env_run.returncode != 0
    assert "flaky schedule evaluation failed" in env_run.stderr


# --- The export ------------------------------------------------------------------------

EXPORT_HEADER = """
import dagster as dg

@dg.op
def noop():
    pass

@dg.job
def noop_job():
    noop()
"""


@pytest.fixture
def defs_module(tmp_path, monkeypatch):
    """Write a definitions module under a unique name and put it on sys.path."""
    monkeypatch.syspath_prepend(str(tmp_path))
    counter = iter(range(1000))

    def write(body: str) -> str:
        name = f"sched_defs_{next(counter)}_{abs(hash(body)) % 10**8}"
        (tmp_path / f"{name}.py").write_text(EXPORT_HEADER + textwrap.dedent(body))
        return name

    yield write
    for name in [m for m in sys.modules if m.startswith("sched_defs_")]:
        del sys.modules[name]


def run_export(module, out, location="pipeline"):
    return cloud_scheduler.main(
        ["export", "--module", module, "--code-location", location, "--out", str(out)]
    )


def test_export_writes_a_sorted_stable_map(defs_module, tmp_path):
    module = defs_module(
        """
        zeta = dg.ScheduleDefinition(name="zeta", cron_schedule="@daily", job=noop_job)
        alpha = dg.ScheduleDefinition(
            name="alpha",
            cron_schedule=["30 6 * * MON-FRI", "0 12 1 * *"],
            execution_timezone="America/New_York",
            job=noop_job,
            default_status=dg.DefaultScheduleStatus.RUNNING,
        )
        mid = dg.ScheduleDefinition(name="mid", cron_schedule="*/15 * * * *", job=noop_job)
        defs = dg.Definitions(jobs=[noop_job], schedules=[zeta, alpha, mid])
        """
    )
    out = tmp_path / "schedules.auto.tfvars.json"
    assert run_export(module, out, "analytics") == 0
    first = out.read_bytes()
    assert json.loads(first) == {
        "schedules": {
            "alpha": {
                "code_location": "analytics",
                "crons": ["0 12 1 * *", "30 6 * * MON-FRI"],
                "time_zone": "America/New_York",
            },
            "mid": {
                "code_location": "analytics",
                "crons": ["*/15 * * * *"],
                "time_zone": "Etc/UTC",
            },
            "zeta": {
                "code_location": "analytics",
                "crons": ["0 0 * * *"],
                "time_zone": "Etc/UTC",
            },
        }
    }
    text = first.decode()
    assert text.index('"alpha"') < text.index('"mid"') < text.index('"zeta"')

    assert run_export(module, out, "analytics") == 0
    assert out.read_bytes() == first


@pytest.mark.parametrize(
    "macro, expanded",
    [
        ("@hourly", "0 * * * *"),
        ("@daily", "0 0 * * *"),
        ("@weekly", "0 0 * * 0"),
        ("@monthly", "0 0 1 * *"),
        ("@yearly", "0 0 1 1 *"),
        ("@annually", "0 0 1 1 *"),
        ("@midnight", "0 0 * * *"),
    ],
)
def test_export_expands_macros(macro, expanded):
    assert cloud_scheduler.cloud_scheduler_crons("s", macro) == [expanded]


def test_export_passes_five_fields_through():
    assert cloud_scheduler.cloud_scheduler_crons("s", "5 4 * * sun") == ["5 4 * * sun"]
    assert cloud_scheduler.cloud_scheduler_crons("s", "0 0 1-7 JAN,JUL 1") == ["0 0 1-7 JAN,JUL 1"]


@pytest.mark.parametrize(
    "cron, message",
    [
        ("0 0 * * * *", "6 fields"),
        ("0 0 * *", "4 fields"),
        ("0 0 L * *", "does not support"),
        ("0 0 * * 1#2", "does not support"),
        ("@reboot", "not supported"),
        (None, "no cron string"),
        ([], "no cron string"),
        ("", "no cron string"),
    ],
)
def test_export_rejects_what_cloud_scheduler_cannot_run(cron, message):
    with pytest.raises(cloud_scheduler.ExportError, match=message) as raised:
        cloud_scheduler.cloud_scheduler_crons("my_schedule", cron)
    assert "'my_schedule'" in str(raised.value)


def test_export_fails_naming_the_schedule_and_keeps_the_old_file(defs_module, tmp_path, capsys):
    module = defs_module(
        """
        good = dg.ScheduleDefinition(name="good", cron_schedule="@daily", job=noop_job)
        bad = dg.ScheduleDefinition(name="bad", cron_schedule="0 0 * * *", job=noop_job)
        bad._cron_schedule = "0 0 0 * * *"  # a seconds field Dagster would refuse up front
        defs = dg.Definitions(jobs=[noop_job], schedules=[good, bad])
        """
    )
    out = tmp_path / "out.json"
    out.write_text("previous\n")
    assert run_export(module, out) == 1
    assert "'bad'" in capsys.readouterr().err
    assert out.read_text() == "previous\n"
    assert [p.name for p in tmp_path.glob(".schedules.*")] == []


def test_export_no_schedules_writes_an_empty_map(defs_module, tmp_path):
    module = defs_module("defs = dg.Definitions(jobs=[noop_job])\n")
    out = tmp_path / "out.json"
    assert run_export(module, out) == 0
    assert json.loads(out.read_text()) == {"schedules": {}}


def test_export_writes_a_file_others_can_read(defs_module, tmp_path):
    # Run in a container as root, a 0600 file would be unreadable by tofu and CI.
    module = defs_module("defs = dg.Definitions(jobs=[noop_job])\n")
    out = tmp_path / "schedules.auto.tfvars.json"
    assert run_export(module, out) == 0
    assert out.stat().st_mode & 0o777 == 0o644
    out.chmod(0o600)
    assert run_export(module, out) == 0
    assert out.stat().st_mode & 0o777 == 0o644


def test_export_fails_when_the_module_does_not_import(defs_module, tmp_path, capsys):
    module = defs_module("raise RuntimeError('needs a secret at import')\n")
    out = tmp_path / "out.json"
    out.write_text("previous\n")
    assert run_export(module, out) == 1
    assert "needs a secret at import" in capsys.readouterr().err
    assert out.read_text() == "previous\n"


def test_export_fails_without_exactly_one_definitions(defs_module, tmp_path):
    assert run_export(defs_module("x = 1\n"), tmp_path / "out.json") == 1
    two = defs_module("a = dg.Definitions(jobs=[noop_job])\nb = dg.Definitions(jobs=[noop_job])\n")
    assert run_export(two, tmp_path / "out.json") == 1
    assert not (tmp_path / "out.json").exists()


def test_export_fails_when_definitions_do_not_load(defs_module, tmp_path, capsys):
    module = defs_module(
        """
        s = dg.ScheduleDefinition(name="s", cron_schedule="@daily", job_name="no_such_job")
        defs = dg.Definitions(schedules=[s])
        """
    )
    assert run_export(module, tmp_path / "out.json") == 1
    assert "do not load" in capsys.readouterr().err


def test_export_runs_as_a_module(tmp_path):
    out = tmp_path / "out.json"
    result = subprocess.run(
        [sys.executable, "-m", "cloud_scheduler", "export", "--module", MODULE,
         "--code-location", LOCATION, "--out", str(out)],
        cwd=TESTS,
        env={"PYTHONPATH": str(KIT), "PATH": "/usr/bin:/bin", "PYTHONDONTWRITEBYTECODE": "1"},
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr
    schedules = json.loads(out.read_text())["schedules"]
    assert sorted(schedules) == ["every_minute", "first_or_monday", "flaky", "hourly", "nightly", "skipping"]
    assert schedules["nightly"] == {
        "code_location": LOCATION,
        "crons": ["0 2 * * *"],
        "time_zone": "America/New_York",
    }
    # No starting state: every job starts enabled, and the tick pauses an off one.
    assert all("paused" not in s for s in schedules.values())


def test_example_export_matches_the_committed_file(tmp_path):
    """The ondemand-no-sql example plans with the file its definitions export,
    and a second export writes an identical file."""
    outs = []
    for n in (1, 2):
        out = tmp_path / f"schedules{n}.auto.tfvars.json"
        result = subprocess.run(
            [sys.executable, "-m", "cloud_scheduler", "export", "--module", "my_pipeline.definitions",
             "--code-location", "pipeline", "--out", str(out)],
            cwd=EXAMPLE,
            env={"PYTHONPATH": str(KIT), "PATH": "/usr/bin:/bin", "PYTHONDONTWRITEBYTECODE": "1"},
            capture_output=True,
            text=True,
            timeout=120,
        )
        assert result.returncode == 0, result.stderr
        outs.append(out.read_bytes())
    assert outs[0] == outs[1] == (EXAMPLE / "schedules.auto.tfvars.json").read_bytes()
