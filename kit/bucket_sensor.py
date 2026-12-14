"""Bucket sensors for Dagster on Cloud Run.

Copy this file into your build context beside your code location's package
(so ``import bucket_sensor`` works in the code-server image). It has two parts:

The decorator, ``bucket_sensor``, is the one place a bucket sensor is declared::

    from bucket_sensor import BucketEvent, bucket_sensor

    @bucket_sensor(bucket="my-landing-bucket", prefix="incoming/", job=ingest_file)
    def landing_files(context, event: BucketEvent):
        return dg.RunRequest(run_config={...})  # run_key is filled for you

It builds an ordinary Dagster sensor that reads the Pub/Sub pull subscription
named in ``DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_<UPPERCASED_SENSOR_NAME>`` (set by
the Terraform module). The decorated function is called once per object event.
With ``DAGSTER_BUCKET_SENSOR_POLL=1`` instead (local development, no Pub/Sub) it
lists the bucket and keeps a cursor.

The export command writes every bucket sensor in a code location's definitions
as the module's ``bucket_sensors`` map, for the same ``tofu apply`` that moves
the images::

    python -m bucket_sensor export --module my_pipeline.definitions \\
        --code-location pipeline --out bucket_sensors.auto.tfvars.json

Depends on ``dagster`` and ``google-cloud-pubsub`` (``google-cloud-storage``
for the polling fallback); the Google clients are imported only when used.
"""

from __future__ import annotations

import argparse
import importlib
import json
import os
import re
import sys
import tempfile
from collections import Counter
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from datetime import timezone
from typing import Any

import dagster as dg

METADATA_KEY = "dagster_cloud_run/bucket_sensor"
SUBSCRIPTION_ENV_PREFIX = "DAGSTER_BUCKET_SENSOR_SUBSCRIPTION_"
POLL_ENV = "DAGSTER_BUCKET_SENSOR_POLL"

# Must match the module's validation on var.bucket_sensors keys: the name
# becomes part of Pub/Sub resource names and of an env var name.
NAME_PATTERN = re.compile(r"^[a-z][a-z0-9_]{0,62}$")
EVENT_TYPES = (
    "OBJECT_FINALIZE",
    "OBJECT_METADATA_UPDATE",
    "OBJECT_DELETE",
    "OBJECT_ARCHIVE",
)
DEFAULT_EVENT_TYPES = ("OBJECT_FINALIZE",)


@dataclass(frozen=True)
class BucketEvent:
    """One object change, as announced by the bucket's notification."""

    bucket: str
    name: str
    generation: str
    event_type: str


def subscription_env_var(sensor_name: str) -> str:
    return SUBSCRIPTION_ENV_PREFIX + sensor_name.upper()


def default_run_key(event: BucketEvent) -> str:
    """A run key from the object's name and generation.

    A redelivered event maps to the same key, so Dagster launches no second
    run. Events other than OBJECT_FINALIZE carry their type so that, for
    example, deleting an object does not collide with its creation.
    """
    key = f"{event.name}#{event.generation}"
    if event.event_type != "OBJECT_FINALIZE":
        key += f":{event.event_type}"
    return key


# Client factories: tests replace these with fakes.
def _pubsub_client():
    from google.cloud import pubsub_v1

    return pubsub_v1.SubscriberClient()


def _storage_client():
    from google.cloud import storage

    return storage.Client()


def _is_deadline_exceeded(exc: BaseException) -> bool:
    try:
        from google.api_core import exceptions
    except ImportError:  # pragma: no cover - google-api-core ships with pubsub
        return False
    return isinstance(exc, exceptions.DeadlineExceeded)


def _results(value: Any) -> list[Any]:
    if value is None:
        return []
    if isinstance(value, (dg.RunRequest, dg.SkipReason)):
        return [value]
    if isinstance(value, Iterable) and not isinstance(value, (str, bytes, dict)):
        return [item for item in value if item is not None]
    raise TypeError(
        "a bucket sensor function must return or yield RunRequest, SkipReason or"
        f" None; got {type(value).__name__}"
    )


def _handle(fn: Callable[..., Any], context, event: BucketEvent) -> tuple[list, list]:
    run_requests, skips = [], []
    for item in _results(fn(context, event)):
        if isinstance(item, dg.RunRequest):
            if item.run_key is None:
                item = item._replace(run_key=default_run_key(event))
            run_requests.append(item)
        elif isinstance(item, dg.SkipReason):
            skips.append(item)
        else:
            raise TypeError(
                "a bucket sensor function must return or yield RunRequest,"
                f" SkipReason or None; got {type(item).__name__}"
            )
    return run_requests, skips


def _outcome(run_requests: list, skips: list, default: str):
    if run_requests:
        return run_requests
    return skips[0] if skips else dg.SkipReason(default)


def _event_from_attributes(attributes: dict[str, str]) -> BucketEvent | None:
    name = attributes.get("objectId")
    if not name:
        return None
    return BucketEvent(
        bucket=attributes.get("bucketId", ""),
        name=name,
        generation=str(attributes.get("objectGeneration", "")),
        event_type=attributes.get("eventType", ""),
    )


def bucket_sensor(
    *,
    bucket: str,
    job: Any = None,
    prefix: str | None = None,
    event_types: Iterable[str] | None = None,
    bucket_project: str | None = None,
    name: str | None = None,
    max_messages: int = 100,
    pull_timeout_seconds: float = 10.0,
    default_status: dg.DefaultSensorStatus = dg.DefaultSensorStatus.RUNNING,
    **sensor_kwargs: Any,
):
    """Declare a sensor fed by a Cloud Storage bucket's notifications.

    The decorated function takes ``(context, event)`` and returns or yields
    ``RunRequest`` / ``SkipReason`` / ``None`` for that one event. A
    ``RunRequest`` without a ``run_key`` gets one from the object's name and
    generation. Events are acknowledged only after the whole batch has been
    handled without error; on error nothing is acknowledged and the events are
    redelivered.

    ``bucket_project`` names the bucket's project when it is not the
    deployment's. The sensor starts RUNNING by default, so a deploy alone
    turns it on; pass ``default_status`` to change that. Other keyword
    arguments (``jobs``, ``asset_selection``, ``minimum_interval_seconds``,
    ``description``...) go to ``dagster.sensor``.
    """
    types = tuple(event_types) if event_types is not None else DEFAULT_EVENT_TYPES
    if not types:
        raise ValueError("event_types must not be empty")
    unknown = sorted(set(types) - set(EVENT_TYPES))
    if unknown:
        raise ValueError(f"unknown event_types {unknown}; expected some of {list(EVENT_TYPES)}")
    if "metadata" in sensor_kwargs:
        raise ValueError("bucket_sensor sets the sensor's metadata itself")

    spec = {
        "bucket": bucket,
        "bucket_project": bucket_project,
        "event_types": sorted(set(types)),
        "object_name_prefix": prefix,
    }

    def decorator(fn: Callable[..., Any]) -> dg.SensorDefinition:
        sensor_name = name or fn.__name__
        if not NAME_PATTERN.match(sensor_name):
            raise ValueError(
                f"bucket sensor name {sensor_name!r} must be 1-63 characters: a lowercase"
                " letter, then lowercase letters, digits or underscores (it becomes part"
                " of Pub/Sub resource names and of an env var name)"
            )
        env_var = subscription_env_var(sensor_name)

        def evaluate_pubsub(context, subscription: str):
            client = _pubsub_client()
            try:
                try:
                    response = client.pull(
                        request={"subscription": subscription, "max_messages": max_messages},
                        timeout=pull_timeout_seconds,
                    )
                except Exception as exc:
                    if _is_deadline_exceeded(exc):
                        return dg.SkipReason("No new bucket events")
                    raise
                received = list(response.received_messages)
                if not received:
                    return dg.SkipReason("No new bucket events")
                ack_ids = [m.ack_id for m in received]
                run_requests, skips = [], []
                try:
                    for m in received:
                        event = _event_from_attributes(dict(m.message.attributes))
                        # Messages that are not object events, or of a type this
                        # sensor does not handle, are acknowledged and dropped.
                        if event is None or event.event_type not in types:
                            continue
                        handled = _handle(fn, context, event)
                        run_requests += handled[0]
                        skips += handled[1]
                except Exception:
                    # Hand the batch back now rather than at the ack deadline.
                    try:
                        client.modify_ack_deadline(
                            request={
                                "subscription": subscription,
                                "ack_ids": ack_ids,
                                "ack_deadline_seconds": 0,
                            }
                        )
                    except Exception as nack_error:  # the deadline still applies
                        context.log.warning(f"could not return messages: {nack_error}")
                    raise
                client.acknowledge(request={"subscription": subscription, "ack_ids": ack_ids})
                return _outcome(run_requests, skips, "No matching bucket events")
            finally:
                close = getattr(client, "close", None)
                if callable(close):
                    close()

        def evaluate_poll(context):
            if "OBJECT_FINALIZE" not in types:
                return dg.SkipReason(
                    f"{POLL_ENV}=1 only sees new objects; this sensor handles {list(types)}"
                )
            state = json.loads(context.cursor) if context.cursor else {}
            since = state.get("updated")
            seen = set(state.get("seen", []))
            events = []
            for blob in _storage_client().list_blobs(bucket, prefix=prefix):
                updated = blob.updated.astimezone(timezone.utc).isoformat()
                key = f"{blob.name}#{blob.generation}"
                if since is not None and (updated < since or (updated == since and key in seen)):
                    continue
                events.append((updated, key, blob))
            if not events:
                return dg.SkipReason("No new objects")
            events.sort(key=lambda e: (e[0], e[1]))
            run_requests, skips = [], []
            for _, _, blob in events:
                event = BucketEvent(bucket, blob.name, str(blob.generation), "OBJECT_FINALIZE")
                handled = _handle(fn, context, event)
                run_requests += handled[0]
                skips += handled[1]
            newest = events[-1][0]
            same_time = {key for updated, key, _ in events if updated == newest}
            if newest == since:
                same_time |= seen
            context.update_cursor(json.dumps({"updated": newest, "seen": sorted(same_time)}))
            return _outcome(run_requests, skips, "No matching objects")

        def evaluate(context):
            if os.environ.get(POLL_ENV) == "1":
                return evaluate_poll(context)
            subscription = os.environ.get(env_var)
            if not subscription:
                raise RuntimeError(
                    f"bucket sensor {sensor_name!r}: {env_var} is not set. The Terraform"
                    " module sets it on the code server from the bucket_sensors map; run"
                    " the kit's export before tofu apply, or set"
                    f" {POLL_ENV}=1 to list the bucket instead (local development)."
                )
            return evaluate_pubsub(context, subscription)

        evaluate.__doc__ = fn.__doc__
        return dg.sensor(
            name=sensor_name,
            job=job,
            default_status=default_status,
            metadata={METADATA_KEY: spec},
            **sensor_kwargs,
        )(evaluate)

    return decorator


# --- Export -------------------------------------------------------------------


class ExportError(Exception):
    pass


def _bucket_spec(sensor: Any) -> dict[str, Any] | None:
    metadata = getattr(sensor, "metadata", None) or {}
    value = metadata.get(METADATA_KEY)
    if value is None:
        return None
    return dict(getattr(value, "value", value))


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
    sensors = list(defs.sensors or [])
    duplicates = sorted(n for n, c in Counter(s.name for s in sensors).items() if c > 1)
    if duplicates:
        raise ExportError(f"sensor names are not unique: {duplicates}")
    try:
        dg.Definitions.validate_loadable(defs)
    except Exception as exc:
        raise ExportError(f"definitions do not load: {exc}") from exc
    out: dict[str, dict[str, Any]] = {}
    for sensor in sensors:
        spec = _bucket_spec(sensor)
        if spec is None:
            continue
        if not NAME_PATTERN.match(sensor.name):
            raise ExportError(f"bucket sensor name {sensor.name!r} is not a valid key")
        entry = {k: v for k, v in spec.items() if v is not None}
        entry["code_location"] = code_location
        out[sensor.name] = entry
    return out


def render(sensors: dict[str, dict[str, Any]]) -> str:
    return json.dumps({"bucket_sensors": sensors}, indent=2, sort_keys=True) + "\n"


EXPORT_FILE_MODE = 0o644


def export(module_name: str, code_location: str, out_path: str) -> dict[str, dict[str, Any]]:
    sensors = collect(load_definitions(module_name), code_location)
    directory = os.path.dirname(os.path.abspath(out_path))
    with tempfile.NamedTemporaryFile(
        "w", dir=directory, prefix=".bucket_sensors.", delete=False
    ) as tmp:
        tmp.write(render(sensors))
    # A temp file is created 0600; the generated file is read by tofu, CI and
    # people, often as another user than the container that wrote it.
    os.chmod(tmp.name, EXPORT_FILE_MODE)
    os.replace(tmp.name, out_path)
    return sensors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m bucket_sensor")
    commands = parser.add_subparsers(dest="command", required=True)
    exp = commands.add_parser(
        "export", help="write the module's bucket_sensors map from the definitions"
    )
    exp.add_argument("--module", required=True, help="definitions module, e.g. my_pipeline.definitions")
    exp.add_argument("--code-location", required=True, help="the code_locations key of this location")
    exp.add_argument("--out", default="bucket_sensors.auto.tfvars.json")
    args = parser.parse_args(argv)

    try:
        sensors = export(args.module, args.code_location, args.out)
    except ExportError as exc:
        print(f"bucket_sensor export: {exc}", file=sys.stderr)
        return 1
    print(f"wrote {len(sensors)} bucket sensor(s) to {args.out}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
