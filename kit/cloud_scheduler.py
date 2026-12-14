"""Dagster schedules fired by Cloud Scheduler, with no scheduler daemon.

Copy this file into your build context beside your code location's package (so
``import cloud_scheduler`` works in the code-server image, which the webserver,
the run worker and the tick Job all run). Your schedules stay ordinary Dagster
schedules. The file has three parts.

**The scheduler class.** Name it in ``dagster.yaml``::

    scheduler:
      module: cloud_scheduler
      class: CloudSchedulerScheduler
      config:
        project: {env: GCP_PROJECT_ID}
        region: {env: GCP_REGION}
        name_prefix: dagster          # the Terraform module's name_prefix

Because it is not Dagster's default scheduler class, Dagster no longer expects
a scheduler daemon. The UI toggle (start, stop, reset) records state through
Dagster's own base class, unchanged, and then pauses or resumes the schedule's
Cloud Scheduler jobs. The module names those jobs
``<name_prefix>-schedule-<schedule name>-<8 hex of sha1(cron)>``, one per cron,
so the class finds them by listing the region's jobs and keeping the ones
whose id is ``<name_prefix>-schedule-<schedule name>-`` plus 8 hex digits.
A failure to reach Cloud Scheduler is logged and never fails the toggle: the
stored state is the truth, and the tick obeys it.

**The tick**, what the tick Job runs when Cloud Scheduler calls it::

    python -m cloud_scheduler tick --module my_pipeline.definitions \\
        --code-location pipeline --schedule nightly

It loads the instance from ``DAGSTER_HOME`` and the code location in-process,
under the same location name as the workspace (``--code-location``, the
``code_locations`` key), so the tick and run land in the schedule's own
history. It refuses to run unless the instance's scheduler is
``CloudSchedulerScheduler``; when the schedule is off it fires nothing, pauses
the schedule's Cloud Scheduler jobs through the class (the module creates every
job enabled, so a schedule that ships off, or whose cron changed while it was
off, stops costing ticks after one), and exits 0; and otherwise calls Dagster's own per-schedule function
(``launch_scheduled_runs_for_schedule_iterator``), which writes the tick and
submits the run exactly as the daemon would, and fires a cron time at most
once. It exits non-zero when the evaluation or the run submission fails, so
Cloud Scheduler retries; the class's ``max_tick_retries`` (default 5) is how
many such retries Dagster re-evaluates a failed tick for. With the queued run
coordinator and ``DAGSTER_SCHEDULE_TICK_WAKE_URL`` set, it finally requests
that URL so an instance (and its daemon) comes up to start the queued run, but
only when a run is waiting: one it just submitted, or one of this schedule's
runs (by Dagster's ``dagster/schedule_name`` and ``dagster/code_location``
tags) still QUEUED, as after a retry whose first attempt queued the run and
then failed at the wake. A tick that skipped or had already fired wakes nothing;
``DAGSTER_SCHEDULE_TICK_WAKE_AUTH`` = ``access_token`` or ``id_token`` adds a
Google token to that request. With ``DAGSTER_SCHEDULE_TICK_NO_DAEMON`` set (the
module sets it when the deployment runs no daemon) and the queued run
coordinator, it fires nothing and fails, since the run would never start.

**The export** writes every schedule in a code location's definitions as the
module's ``schedules`` map, for the same ``tofu apply`` that moves the images::

    python -m cloud_scheduler export --module my_pipeline.definitions \\
        --code-location pipeline --out schedules.auto.tfvars.json

The class and the tick use Dagster APIs with no stability promise. The kit's
tests run them against a real local Dagster instance; run those tests before
upgrading Dagster. Depends on ``dagster``; ``google-cloud-scheduler`` (the
class) and ``google-auth`` (the wake's token) are imported only when used.
"""

from __future__ import annotations

import argparse
import datetime
import importlib
import json
import logging
import os
import re
import sys
import tempfile
import urllib.parse
import urllib.request
from collections import Counter
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from typing import Any

import dagster as dg
from dagster._config import Field, IntSource, StringSource
from dagster._core.instance import DagsterInstance
from dagster._core.remote_origin import InProcessCodeLocationOrigin
from dagster._core.remote_representation.external import RemoteSchedule
from dagster._core.scheduler.instigation import (
    InstigatorState,
    InstigatorStatus,
    InstigatorType,
    ScheduleInstigatorData,
    TickStatus,
)
from dagster._core.scheduler.scheduler import DEFAULT_MAX_CATCHUP_RUNS, Scheduler
from dagster._core.types.loadable_target_origin import LoadableTargetOrigin
from dagster._core.workspace.context import WorkspaceProcessContext
from dagster._core.workspace.load_target import InProcessWorkspaceLoadTarget
from dagster._serdes import ConfigurableClass
from dagster._serdes.config_class import ConfigurableClassData
from dagster._time import get_current_datetime
from dagster._utils.error import SerializableErrorInfo
from dagster._utils.schedules import schedule_execution_time_iterator

log = logging.getLogger("dagster.cloud_scheduler")

WAKE_URL_ENV = "DAGSTER_SCHEDULE_TICK_WAKE_URL"
WAKE_AUTH_ENV = "DAGSTER_SCHEDULE_TICK_WAKE_AUTH"
NO_DAEMON_ENV = "DAGSTER_SCHEDULE_TICK_NO_DAEMON"
DEFAULT_MAX_TICK_RETRIES = 5
IAP_SCOPES = ("openid", "https://www.googleapis.com/auth/userinfo.email")


# --- The scheduler class --------------------------------------------------------


def _scheduler_client():
    """The Cloud Scheduler client. Tests replace this with a fake."""
    from google.cloud import scheduler_v1

    return scheduler_v1.CloudSchedulerClient()


def job_id_pattern(name_prefix: str, schedule_name: str) -> re.Pattern[str]:
    """Job ids the module gives a schedule's Cloud Scheduler jobs, one per cron."""
    return re.compile(
        rf"^{re.escape(name_prefix)}-schedule-{re.escape(schedule_name)}-[0-9a-f]{{8}}$"
    )


def _state_name(job: Any) -> str:
    state = getattr(job, "state", None)
    return str(getattr(state, "name", state))


class CloudSchedulerScheduler(Scheduler, ConfigurableClass):
    """Dagster's schedule toggle, plus pausing the schedule's Cloud Scheduler jobs.

    start/stop/reset are Dagster's base implementation, called first and
    unchanged; this class only adds the pause or resume afterwards. Without
    ``project``, ``region`` and ``name_prefix`` it pauses nothing, and the
    tick's own check still honours the toggle.
    """

    def __init__(
        self,
        project: str | None = None,
        region: str | None = None,
        name_prefix: str | None = None,
        max_catchup_runs: int = DEFAULT_MAX_CATCHUP_RUNS,
        max_tick_retries: int = DEFAULT_MAX_TICK_RETRIES,
        inst_data: ConfigurableClassData | None = None,
    ):
        self.project = project or None
        self.region = region or None
        self.name_prefix = name_prefix or None
        self.max_catchup_runs = max_catchup_runs
        self.max_tick_retries = max_tick_retries
        self._inst_data = inst_data

    @property
    def inst_data(self) -> ConfigurableClassData | None:
        return self._inst_data

    @classmethod
    def config_type(cls):
        return {
            "project": Field(StringSource, is_required=False),
            "region": Field(StringSource, is_required=False),
            "name_prefix": Field(
                StringSource,
                is_required=False,
                description="The Terraform module's name_prefix: jobs are"
                " <name_prefix>-schedule-<schedule>-<8 hex>.",
            ),
            "max_catchup_runs": Field(
                IntSource, is_required=False, default_value=DEFAULT_MAX_CATCHUP_RUNS
            ),
            "max_tick_retries": Field(
                IntSource,
                is_required=False,
                default_value=DEFAULT_MAX_TICK_RETRIES,
                description="How many times a failed tick is evaluated again when Cloud"
                " Scheduler retries it. Keep it at least the jobs' retry count.",
            ),
        }

    @classmethod
    def from_config_value(cls, inst_data: ConfigurableClassData, config_value: Mapping[str, Any]):
        return cls(inst_data=inst_data, **config_value)

    def debug_info(self) -> str:
        return (
            f"CloudSchedulerScheduler(project={self.project!r}, region={self.region!r},"
            f" name_prefix={self.name_prefix!r})"
        )

    def get_logs_path(self, instance: DagsterInstance, schedule_origin_id: str) -> str:
        directory = os.path.join(instance.schedules_directory(), "logs", schedule_origin_id)
        os.makedirs(directory, exist_ok=True)
        return os.path.join(directory, "scheduler.log")

    def start_schedule(self, instance: DagsterInstance, remote_schedule: RemoteSchedule):
        state = super().start_schedule(instance, remote_schedule)
        self.sync_jobs(remote_schedule.name, running=True)
        return state

    def stop_schedule(
        self,
        instance: DagsterInstance,
        schedule_origin_id: str,
        schedule_selector_id: str,
        remote_schedule: RemoteSchedule | None,
    ):
        state = super().stop_schedule(
            instance, schedule_origin_id, schedule_selector_id, remote_schedule
        )
        self.sync_jobs(state.instigator_name, running=False)
        return state

    def reset_schedule(self, instance: DagsterInstance, remote_schedule: RemoteSchedule):
        state = super().reset_schedule(instance, remote_schedule)
        running = remote_schedule.get_current_instigator_state(state).is_running
        self.sync_jobs(remote_schedule.name, running=running)
        return state

    def sync_jobs(self, schedule_name: str, running: bool) -> list[str]:
        """Pause or resume the schedule's jobs. Never raises; returns jobs changed."""
        if not (self.project and self.region and self.name_prefix):
            log.warning(
                "CloudSchedulerScheduler: project, region or name_prefix not configured;"
                " not %s the Cloud Scheduler jobs of schedule %s",
                "resuming" if running else "pausing",
                schedule_name,
            )
            return []
        changed: list[str] = []
        try:
            client = _scheduler_client()
            pattern = job_id_pattern(self.name_prefix, schedule_name)
            parent = f"projects/{self.project}/locations/{self.region}"
            for job in client.list_jobs(request={"parent": parent}):
                if not pattern.match(job.name.rsplit("/", 1)[-1]):
                    continue
                state = _state_name(job)
                if running and state == "PAUSED":
                    client.resume_job(request={"name": job.name})
                    changed.append(job.name)
                elif not running and state == "ENABLED":
                    client.pause_job(request={"name": job.name})
                    changed.append(job.name)
        except Exception:
            log.exception(
                "CloudSchedulerScheduler: could not %s the Cloud Scheduler jobs of schedule"
                " %s; the schedule's stored state is changed and the tick obeys it",
                "resume" if running else "pause",
                schedule_name,
            )
        return changed


# --- The tick --------------------------------------------------------------------


class TickError(Exception):
    """The tick cannot or did not complete; the command exits non-zero."""


@dataclass
class TickResult:
    schedule: str
    fired: bool  # False: the schedule is off
    run_ids: list[str] = field(default_factory=list)
    paused_jobs: list[str] = field(default_factory=list)  # paused because it is off
    errors: list[SerializableErrorInfo] = field(default_factory=list)
    woke: bool = False


def _code_location_origin(module_name: str, code_location: str) -> InProcessCodeLocationOrigin:
    return InProcessCodeLocationOrigin(
        LoadableTargetOrigin(
            executable_path=sys.executable,
            module_name=module_name,
            working_directory=os.getcwd(),
        ),
        location_name=code_location,
    )


def _find_schedule(context: WorkspaceProcessContext, code_location: str, name: str) -> RemoteSchedule:
    request_context = context.create_request_context()
    entry = request_context.get_code_location_entries().get(code_location)
    if entry is None or entry.code_location is None:
        error = entry.load_error.to_string() if entry and entry.load_error else "not loaded"
        raise TickError(f"code location {code_location!r} did not load: {error}")
    found = [
        schedule
        for repo in entry.code_location.get_repositories().values()
        for schedule in repo.get_schedules()
        if schedule.name == name
    ]
    if len(found) != 1:
        raise TickError(f"schedule {name!r} not found in code location {code_location!r}")
    return found[0]


def _latest_due(schedule: RemoteSchedule, now: datetime.datetime) -> float:
    """The latest cron time at or before ``now``."""
    latest = next(
        schedule_execution_time_iterator(
            now.timestamp(), schedule.cron_schedule, schedule.execution_timezone, ascending=False
        )
    )
    return latest.timestamp()


def fire(
    instance: DagsterInstance,
    module_name: str,
    code_location: str,
    schedule_name: str,
    now: datetime.datetime | None = None,
) -> TickResult:
    """Fire one schedule for the cron time due at ``now``, as the daemon would."""
    # Imported here: importing it before dagster._daemon is a circular import.
    from dagster._scheduler.scheduler import launch_scheduled_runs_for_schedule_iterator

    scheduler = instance.scheduler
    if not isinstance(scheduler, CloudSchedulerScheduler):
        raise TickError(
            "the instance's scheduler is"
            f" {type(scheduler).__name__ if scheduler else None}, not CloudSchedulerScheduler."
            " Set `scheduler:` in dagster.yaml to module cloud_scheduler, class"
            " CloudSchedulerScheduler; otherwise the scheduler daemon fires this schedule too."
        )
    now = now or get_current_datetime()
    origin = _code_location_origin(module_name, code_location)
    with WorkspaceProcessContext(instance, InProcessWorkspaceLoadTarget(origin)) as context:
        schedule = _find_schedule(context, code_location, schedule_name)
        stored = instance.get_instigator_state(schedule.get_remote_origin_id(), schedule.selector_id)
        if stored is not None and stored.instigator_type != InstigatorType.SCHEDULE:
            raise TickError(f"stored state for {schedule_name!r} is not a schedule's")
        if not schedule.get_current_instigator_state(stored).is_running:
            # The module creates every job enabled, since it cannot know the
            # stored toggle: a job for a schedule that is off is paused here,
            # by the same call the toggle's stop makes. Never raises.
            log.info("schedule %s is off; firing nothing and pausing its jobs", schedule_name)
            paused = scheduler.sync_jobs(schedule_name, running=False)
            return TickResult(schedule_name, fired=False, paused_jobs=paused)
        if stored is None:
            # Running by default and never toggled. The daemon would record it
            # as started on its first pass and fire from the next cron time;
            # Cloud Scheduler calls us at the cron time itself, so start there.
            stored = instance.add_instigator_state(
                InstigatorState(
                    schedule.get_remote_origin(),
                    InstigatorType.SCHEDULE,
                    InstigatorStatus.DECLARED_IN_CODE,
                    ScheduleInstigatorData(schedule.cron_schedule, _latest_due(schedule, now)),
                )
            )
        origin_id, selector_id = schedule.get_remote_origin_id(), schedule.selector_id
        before = instance.get_ticks(origin_id, selector_id, limit=1)
        floor = before[0].tick_id if before else -1
        floor_seen = (before[0].status, before[0].failure_count) if before else None
        result = TickResult(schedule_name, fired=True)
        for value in launch_scheduled_runs_for_schedule_iterator(
            context,
            log,
            schedule,
            stored,
            now,
            scheduler.max_catchup_runs,
            scheduler.max_tick_retries,
            instance.get_tick_retention_settings(InstigatorType.SCHEDULE),
            None,
            submit_threadpool_executor=None,
            in_memory_last_iteration_timestamp=None,
        ):
            if isinstance(value, SerializableErrorInfo):
                result.errors.append(value)
        # The ticks this call wrote or resumed.
        touched = [
            t
            for t in instance.get_ticks(origin_id, selector_id, limit=max(10, scheduler.max_catchup_runs + 1))
            if t.tick_id > floor
            or (t.tick_id == floor and (t.status, t.failure_count) != floor_seen)
        ]
        for t in touched:
            result.run_ids.extend(t.run_ids)
            if t.status == TickStatus.FAILURE and not result.errors and t.error is not None:
                result.errors.append(t.error)  # a failed tick is a failed command
    return result


def _describe(error: SerializableErrorInfo | None) -> str:
    """An error and its causes on one line, innermost last."""
    parts = []
    while error is not None:
        parts.append(error.message.strip())
        error = error.cause
    return " <- caused by: ".join(parts) or "unknown error"


def _access_token() -> str:
    import google.auth
    import google.auth.transport.requests

    credentials, _ = google.auth.default(scopes=list(IAP_SCOPES))
    credentials.refresh(google.auth.transport.requests.Request())
    return credentials.token


def _id_token(audience: str) -> str:
    import google.auth.transport.requests
    import google.oauth2.id_token

    return google.oauth2.id_token.fetch_id_token(google.auth.transport.requests.Request(), audience)


def _urlopen(request: urllib.request.Request, timeout: float):
    """Tests replace this."""
    return urllib.request.urlopen(request, timeout=timeout)


def wake(url: str, auth: str | None, timeout: float = 60.0) -> int:
    request = urllib.request.Request(url, method="GET")
    if auth == "access_token":
        request.add_header("Authorization", f"Bearer {_access_token()}")
    elif auth == "id_token":
        parts = urllib.parse.urlsplit(url)
        request.add_header("Authorization", f"Bearer {_id_token(f'{parts.scheme}://{parts.netloc}')}")
    elif auth:
        raise TickError(f"{WAKE_AUTH_ENV} must be access_token or id_token, not {auth!r}")
    with _urlopen(request, timeout) as response:
        return response.status


def _uses_queued_coordinator(instance: DagsterInstance) -> bool:
    from dagster._core.run_coordinator import QueuedRunCoordinator

    return isinstance(instance.run_coordinator, QueuedRunCoordinator)


def _queued_run_ids(instance: DagsterInstance, code_location: str, schedule_name: str) -> list[str]:
    """Runs this schedule launched that are still waiting in the queue for a daemon."""
    from dagster._core.storage.dagster_run import DagsterRunStatus, RunsFilter
    from dagster._core.storage.tags import CODE_LOCATION_TAG, SCHEDULE_NAME_TAG

    return list(
        instance.get_run_ids(
            RunsFilter(
                statuses=[DagsterRunStatus.QUEUED],
                tags={SCHEDULE_NAME_TAG: schedule_name, CODE_LOCATION_TAG: code_location},
            ),
            limit=1,
        )
    )


def tick(
    module_name: str,
    code_location: str,
    schedule_name: str,
    instance: DagsterInstance | None = None,
    now: datetime.datetime | None = None,
) -> TickResult:
    """The tick command: fire, then wake a queued instance. Raises TickError."""
    if instance is None:
        with DagsterInstance.get() as owned:
            return tick(module_name, code_location, schedule_name, owned, now)
    if os.environ.get(NO_DAEMON_ENV) and _uses_queued_coordinator(instance):
        # The module sets this when the deployment runs no daemon at all: a run
        # queued now would never start, so fire nothing and fail loudly.
        raise TickError(
            "the instance uses the queued run coordinator but this deployment runs no daemon"
            " (ondemand_daemon = \"none\"), so a queued run would never start; set Dagster's"
            " default run coordinator in dagster.yaml"
        )
    result = fire(instance, module_name, code_location, schedule_name, now)
    if result.errors:
        raise TickError(
            f"schedule {schedule_name!r} failed: " + "; ".join(_describe(e) for e in result.errors)
        )
    url = os.environ.get(WAKE_URL_ENV)
    if not (result.fired and url and _uses_queued_coordinator(instance)):
        return result
    # Wake only when a run waits for a daemon: one this call submitted, or one
    # an earlier attempt queued (a retry after a failed wake is deduplicated
    # and submits nothing). A skipped or already-fired tick wakes nothing.
    if not result.run_ids and not _queued_run_ids(instance, code_location, schedule_name):
        log.info("schedule %s: no run is waiting in the queue; not waking", schedule_name)
        return result
    try:
        status = wake(url, os.environ.get(WAKE_AUTH_ENV) or None)
    except TickError:
        raise
    except Exception as exc:
        raise TickError(f"the run is queued but the wake request failed: {exc!r}") from exc
    log.info("woke %s: HTTP %s", url, status)
    result.woke = True
    return result


# --- The export --------------------------------------------------------------------


class ExportError(Exception):
    pass


MACROS = {
    "@yearly": "0 0 1 1 *",
    "@annually": "0 0 1 1 *",
    "@monthly": "0 0 1 * *",
    "@weekly": "0 0 * * 0",
    "@daily": "0 0 * * *",
    "@midnight": "0 0 * * *",
    "@hourly": "0 * * * *",
}
_NAMES = {
    "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    "sun", "mon", "tue", "wed", "thu", "fri", "sat",
}  # fmt: skip
_FIELD = re.compile(r"^[0-9A-Za-z*,/-]+$")


def cloud_scheduler_crons(schedule_name: str, cron_schedule: Any) -> list[str]:
    """The schedule's crons as Cloud Scheduler (unix-cron) runs them, or ExportError."""
    if isinstance(cron_schedule, str):
        crons = [cron_schedule]
    elif isinstance(cron_schedule, Sequence) and cron_schedule:
        crons = list(cron_schedule)
    else:
        crons = []
    if not crons or not all(isinstance(c, str) and c.strip() for c in crons):
        raise ExportError(
            f"schedule {schedule_name!r} has no cron string; Cloud Scheduler can only run"
            " cron schedules"
        )
    out = []
    for cron in crons:
        expression = MACROS.get(cron.strip().lower(), cron.strip())
        if expression.startswith("@"):
            raise ExportError(f"schedule {schedule_name!r}: cron macro {cron!r} is not supported")
        fields = expression.split()
        if len(fields) != 5:
            raise ExportError(
                f"schedule {schedule_name!r}: cron {cron!r} has {len(fields)} fields; Cloud"
                " Scheduler runs five (minute hour day-of-month month day-of-week), no seconds"
            )
        for value in fields:
            words = {w.lower() for w in re.findall(r"[A-Za-z]+", value)}
            if not _FIELD.match(value) or not words <= _NAMES:
                raise ExportError(
                    f"schedule {schedule_name!r}: cron {cron!r} uses {value!r}, which Cloud"
                    " Scheduler's unix-cron format does not support"
                )
        out.append(" ".join(fields))
    return sorted(set(out))


def load_definitions(module_name: str) -> dg.Definitions:
    if os.getcwd() not in sys.path:
        sys.path.insert(0, os.getcwd())
    try:
        module = importlib.import_module(module_name)
    except Exception as exc:
        raise ExportError(f"could not import {module_name}: {exc!r}") from exc
    found = [v for v in vars(module).values() if isinstance(v, dg.Definitions)]
    if len(found) != 1:
        raise ExportError(
            f"{module_name} must define exactly one dagster.Definitions object at module"
            f" level; found {len(found)}"
        )
    return found[0]


def collect(defs: dg.Definitions, code_location: str) -> dict[str, dict[str, Any]]:
    schedules = list(defs.schedules or [])
    names = [s.name for s in schedules]
    duplicates = sorted(n for n, c in Counter(names).items() if c > 1)
    if duplicates:
        raise ExportError(f"schedule names are not unique: {duplicates}")
    try:
        dg.Definitions.validate_loadable(defs)
    except Exception as exc:
        raise ExportError(f"definitions do not load: {exc}") from exc
    out: dict[str, dict[str, Any]] = {}
    for schedule in schedules:
        out[schedule.name] = {
            "crons": cloud_scheduler_crons(schedule.name, schedule.cron_schedule),
            "time_zone": schedule.execution_timezone or "Etc/UTC",
            "code_location": code_location,
        }
    return out


def render(schedules: dict[str, dict[str, Any]]) -> str:
    return json.dumps({"schedules": schedules}, indent=2, sort_keys=True) + "\n"


EXPORT_FILE_MODE = 0o644


def export(module_name: str, code_location: str, out_path: str) -> dict[str, dict[str, Any]]:
    schedules = collect(load_definitions(module_name), code_location)
    directory = os.path.dirname(os.path.abspath(out_path))
    with tempfile.NamedTemporaryFile("w", dir=directory, prefix=".schedules.", delete=False) as tmp:
        tmp.write(render(schedules))
    # A temp file is created 0600; the generated file is read by tofu, CI and
    # people, often as another user than the container that wrote it.
    os.chmod(tmp.name, EXPORT_FILE_MODE)
    os.replace(tmp.name, out_path)
    return schedules


# --- Command line ---------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m cloud_scheduler")
    commands = parser.add_subparsers(dest="command", required=True)
    exp = commands.add_parser("export", help="write the module's schedules map from the definitions")
    exp.add_argument("--module", required=True, help="definitions module, e.g. my_pipeline.definitions")
    exp.add_argument("--code-location", required=True, help="the code_locations key of this location")
    exp.add_argument("--out", default="schedules.auto.tfvars.json")
    tck = commands.add_parser("tick", help="fire one schedule for the cron time due now")
    tck.add_argument("--module", required=True, help="definitions module, e.g. my_pipeline.definitions")
    tck.add_argument(
        "--code-location",
        required=True,
        help="the code_locations key, which is the workspace's location_name",
    )
    tck.add_argument("--schedule", required=True, help="the Dagster schedule's name")
    args = parser.parse_args(argv)

    if args.command == "export":
        try:
            schedules = export(args.module, args.code_location, args.out)
        except ExportError as exc:
            print(f"cloud_scheduler export: {exc}", file=sys.stderr)
            return 1
        print(f"wrote {len(schedules)} schedule(s) to {args.out}", file=sys.stderr)
        return 0

    if not logging.getLogger().handlers:
        logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    # Dagster's storage imports alembic, whose plugin setup logs several INFO
    # lines on every tick before any line of ours.
    logging.getLogger("alembic").setLevel(logging.WARNING)
    if os.getcwd() not in sys.path:
        sys.path.insert(0, os.getcwd())
    try:
        result = tick(args.module, args.code_location, args.schedule)
    except TickError as exc:
        print(f"cloud_scheduler tick: {exc}", file=sys.stderr)
        return 1
    if not result.fired:
        print(
            f"schedule {args.schedule} is off; nothing fired; jobs paused:"
            f" {result.paused_jobs or 'none'}",
            file=sys.stderr,
        )
    else:
        print(f"schedule {args.schedule}: runs {result.run_ids or 'none'}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    # Run the importable module's main, not __main__'s copy: the instance loads
    # CloudSchedulerScheduler from `cloud_scheduler`, and the tick's isinstance
    # check must see that same class.
    from cloud_scheduler import main as _main

    sys.exit(_main())
