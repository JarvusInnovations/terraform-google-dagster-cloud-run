"""Fakes for the Google clients: no credentials, no network."""

from __future__ import annotations

import sys
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

import pytest

KIT = Path(__file__).resolve().parents[1]
EXAMPLE = KIT.parent / "examples" / "ondemand-no-sql"
sys.path.insert(0, str(KIT))

import bucket_sensor  # noqa: E402


def message(ack_id: str, name: str | None, generation: str = "1", event_type="OBJECT_FINALIZE", bucket="b"):
    attributes = {"bucketId": bucket, "objectGeneration": generation, "eventType": event_type}
    if name is not None:
        attributes["objectId"] = name
    return SimpleNamespace(ack_id=ack_id, message=SimpleNamespace(attributes=attributes, data=b"{}"))


class FakeSubscriber:
    def __init__(self, messages=(), pull_error: Exception | None = None):
        self.messages = list(messages)
        self.pull_error = pull_error
        self.pulls: list[dict] = []
        self.acked: list[str] = []
        self.returned: list[str] = []
        self.closed = False

    def pull(self, request, timeout=None):
        self.pulls.append(request)
        if self.pull_error is not None:
            raise self.pull_error
        batch = self.messages[: request["max_messages"]]
        return SimpleNamespace(received_messages=batch)

    def acknowledge(self, request):
        self.acked.extend(request["ack_ids"])

    def modify_ack_deadline(self, request):
        assert request["ack_deadline_seconds"] == 0
        self.returned.extend(request["ack_ids"])

    def close(self):
        self.closed = True


class FakeStorage:
    def __init__(self, blobs=()):
        self.blobs = list(blobs)
        self.calls: list[tuple] = []

    def list_blobs(self, bucket, prefix=None):
        self.calls.append((bucket, prefix))
        return [b for b in self.blobs if prefix is None or b.name.startswith(prefix)]


def blob(name: str, generation: int, minute: int):
    return SimpleNamespace(
        name=name,
        generation=generation,
        updated=datetime(2026, 12, 11, 12, minute, tzinfo=timezone.utc),
    )


@pytest.fixture
def subscriber(monkeypatch):
    fake = FakeSubscriber()
    monkeypatch.setattr(bucket_sensor, "_pubsub_client", lambda: fake)
    return fake


@pytest.fixture
def storage(monkeypatch):
    fake = FakeStorage()
    monkeypatch.setattr(bucket_sensor, "_storage_client", lambda: fake)
    return fake


@pytest.fixture(autouse=True)
def no_google_env(monkeypatch):
    for key in list(__import__("os").environ):
        if key.startswith(bucket_sensor.SUBSCRIPTION_ENV_PREFIX) or key == bucket_sensor.POLL_ENV:
            monkeypatch.delenv(key)
    # Any accidental real client would need credentials; make sure none exist.
    monkeypatch.setenv("GOOGLE_APPLICATION_CREDENTIALS", "/nonexistent")
