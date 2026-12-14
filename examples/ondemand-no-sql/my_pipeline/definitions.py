"""Example code location with one bucket sensor and one schedule.

A file landing under ``incoming/`` in the landing bucket starts one run of
``ingest_file`` for that object, with nobody opening the UI. The sensor is
declared here and nowhere else: ``python -m bucket_sensor export`` turns it
into ``bucket_sensors.auto.tfvars.json`` for ``tofu apply`` (see README.md).

``nightly_report`` is an ordinary Dagster schedule. ``python -m cloud_scheduler
export`` turns it into ``schedules.auto.tfvars.json``, and Cloud Scheduler fires
it at 6:00 New York time with the instance at zero.

``bucket_sensor`` is ``kit/bucket_sensor.py``, copied to the build context root
beside this package.
"""

import dagster as dg
from bucket_sensor import BucketEvent, bucket_sensor

# Replace with your bucket: a new, globally unique name, which the example's
# main.tf creates (create_sensor_buckets), or one that exists. It is declared
# only here: changing it and re-running the export moves the notification.
# The example's plan refuses this placeholder.
LANDING_BUCKET = "my-landing-bucket"


@dg.op(config_schema={"bucket": str, "name": str, "generation": str})
def ingest(context: dg.OpExecutionContext) -> None:
    cfg = context.op_config
    context.log.info(f"ingesting gs://{cfg['bucket']}/{cfg['name']} (generation {cfg['generation']})")


@dg.job
def ingest_file():
    ingest()


@bucket_sensor(bucket=LANDING_BUCKET, prefix="incoming/", job=ingest_file)
def landing_files(context: dg.SensorEvaluationContext, event: BucketEvent):
    # run_key is left unset: the helper derives it from the object's name and
    # generation, so a redelivered event launches no second run.
    return dg.RunRequest(
        run_config={
            "ops": {
                "ingest": {
                    "config": {
                        "bucket": event.bucket,
                        "name": event.name,
                        "generation": event.generation,
                    }
                }
            }
        }
    )


@dg.op
def summarize(context: dg.OpExecutionContext) -> None:
    context.log.info("nightly report")


@dg.job
def report():
    summarize()


nightly_report = dg.ScheduleDefinition(
    name="nightly_report",
    job=report,
    cron_schedule="0 6 * * *",
    execution_timezone="America/New_York",
    default_status=dg.DefaultScheduleStatus.RUNNING,
)


defs = dg.Definitions(jobs=[ingest_file, report], sensors=[landing_files], schedules=[nightly_report])
