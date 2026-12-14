import json
import sys
import textwrap

import pytest
from conftest import EXAMPLE, KIT

import bucket_sensor

HEADER = """
import dagster as dg
from bucket_sensor import bucket_sensor

@dg.op
def noop():
    pass

@dg.job
def ingest_file():
    noop()
"""


@pytest.fixture
def defs_module(tmp_path, monkeypatch):
    """Write a definitions module under a unique name and put it on sys.path."""
    monkeypatch.syspath_prepend(str(tmp_path))
    counter = iter(range(1000))

    def write(body: str) -> str:
        name = f"defs_{next(counter)}_{abs(hash(body)) % 10**8}"
        (tmp_path / f"{name}.py").write_text(HEADER + textwrap.dedent(body))
        return name

    yield write
    for name in [m for m in sys.modules if m.startswith("defs_")]:
        del sys.modules[name]


def run_export(module, out, location="pipeline"):
    return bucket_sensor.main(["export", "--module", module, "--code-location", location, "--out", str(out)])


def test_writes_a_sorted_stable_map(defs_module, tmp_path):
    module = defs_module(
        """
        @bucket_sensor(bucket="zeta", job=ingest_file, event_types=["OBJECT_DELETE", "OBJECT_FINALIZE"])
        def zeta_files(context, event):
            return None

        @bucket_sensor(bucket="alpha", prefix="in/", bucket_project="other-project", job=ingest_file)
        def alpha_files(context, event):
            return None

        @dg.sensor(job=ingest_file)
        def ordinary(context):
            return None

        defs = dg.Definitions(jobs=[ingest_file], sensors=[zeta_files, ordinary, alpha_files])
        """
    )
    out = tmp_path / "bucket_sensors.auto.tfvars.json"
    assert run_export(module, out) == 0
    first = out.read_bytes()
    assert json.loads(first) == {
        "bucket_sensors": {
            "alpha_files": {
                "bucket": "alpha",
                "bucket_project": "other-project",
                "code_location": "pipeline",
                "event_types": ["OBJECT_FINALIZE"],
                "object_name_prefix": "in/",
            },
            "zeta_files": {
                "bucket": "zeta",
                "code_location": "pipeline",
                "event_types": ["OBJECT_DELETE", "OBJECT_FINALIZE"],
            },
        }
    }
    assert first.decode().index("alpha_files") < first.decode().index("zeta_files")

    assert run_export(module, out) == 0
    assert out.read_bytes() == first


def test_no_bucket_sensors_writes_an_empty_map(defs_module, tmp_path):
    module = defs_module("defs = dg.Definitions(jobs=[ingest_file])\n")
    out = tmp_path / "out.json"
    assert run_export(module, out) == 0
    assert json.loads(out.read_text()) == {"bucket_sensors": {}}


def test_writes_a_file_others_can_read(defs_module, tmp_path):
    # Run in a container as root, a 0600 file would be unreadable by tofu and CI.
    module = defs_module("defs = dg.Definitions(jobs=[ingest_file])\n")
    out = tmp_path / "bucket_sensors.auto.tfvars.json"
    assert run_export(module, out) == 0
    assert out.stat().st_mode & 0o777 == 0o644
    out.chmod(0o600)
    assert run_export(module, out) == 0
    assert out.stat().st_mode & 0o777 == 0o644


def test_fails_when_the_module_does_not_import(defs_module, tmp_path, capsys):
    module = defs_module("raise RuntimeError('needs a secret at import')\n")
    out = tmp_path / "out.json"
    out.write_text("previous\n")
    assert run_export(module, out) == 1
    assert "needs a secret at import" in capsys.readouterr().err
    assert out.read_text() == "previous\n"  # the last good file is left alone


def test_fails_without_definitions(defs_module, tmp_path):
    module = defs_module("x = 1\n")
    assert run_export(module, tmp_path / "out.json") == 1
    assert not (tmp_path / "out.json").exists()


def test_fails_when_definitions_do_not_load(defs_module, tmp_path, capsys):
    module = defs_module(
        """
        @bucket_sensor(bucket="b", job_name="no_such_job")
        def files(context, event):
            return None

        defs = dg.Definitions(sensors=[files])
        """
    )
    assert run_export(module, tmp_path / "out.json") == 1
    assert "do not load" in capsys.readouterr().err


def test_fails_on_duplicate_sensor_names(defs_module, tmp_path, capsys):
    module = defs_module(
        """
        @bucket_sensor(bucket="one", job=ingest_file, name="files")
        def first(context, event):
            return None

        @bucket_sensor(bucket="two", job=ingest_file, name="files")
        def second(context, event):
            return None

        defs = dg.Definitions(jobs=[ingest_file], sensors=[first, second])
        """
    )
    assert run_export(module, tmp_path / "out.json") == 1
    assert "not unique" in capsys.readouterr().err


def test_example_export_matches_the_committed_file(monkeypatch, tmp_path):
    """The ondemand-no-sql example plans with the file its definitions export."""
    monkeypatch.syspath_prepend(str(EXAMPLE))
    monkeypatch.chdir(EXAMPLE)
    out = tmp_path / "bucket_sensors.auto.tfvars.json"
    try:
        assert run_export("my_pipeline.definitions", out) == 0
    finally:
        for name in [m for m in sys.modules if m.startswith("my_pipeline")]:
            del sys.modules[name]
    assert out.read_bytes() == (EXAMPLE / "bucket_sensors.auto.tfvars.json").read_bytes()


def test_runs_as_a_module(tmp_path):
    """`python -m bucket_sensor export` is the documented entry point."""
    import subprocess

    out = tmp_path / "out.json"
    result = subprocess.run(
        [sys.executable, "-m", "bucket_sensor", "export", "--module", "my_pipeline.definitions",
         "--code-location", "pipeline", "--out", str(out)],
        cwd=EXAMPLE,
        env={"PYTHONPATH": str(KIT), "PATH": "/usr/bin:/bin", "PYTHONDONTWRITEBYTECODE": "1"},
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr
    assert out.read_bytes() == (EXAMPLE / "bucket_sensors.auto.tfvars.json").read_bytes()
