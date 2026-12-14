"""The complete example's code location: one schedule and one bucket sensor.

``daily_report`` is an ordinary Dagster schedule. ``python -m cloud_scheduler
export`` writes it into ``tf/schedules.auto.tfvars.json``, and Cloud Scheduler
fires it at 6:00 New York time with the instance at zero.

``landing_files`` starts one run of ``ingest_file`` for each object written
under ``incoming/`` in the landing bucket. ``python -m bucket_sensor export``
writes it into ``tf/bucket_sensors.auto.tfvars.json``; the bucket's
notification wakes the instance.

Both are declared here and nowhere else. Each job's one op logs a line and
does nothing more: replace them with your pipeline.

``bucket_sensor`` is ``kit/bucket_sensor.py``, copied to the repository root
beside this package (README, step 3).
"""

import os

import dagster as dg
from bucket_sensor import BucketEvent, bucket_sensor, subscription_env_var

# Replace with your bucket: a new, globally unique name, which tf/main.tf
# creates (create_sensor_buckets), or one that exists. It is typed only here:
# changing it and re-running the export moves the notification. The plan
# refuses this placeholder.
LANDING_BUCKET = "my-landing-bucket"


@dg.op(config_schema={"bucket": str, "name": str, "generation": str})
def ingest(context: dg.OpExecutionContext) -> None:
    cfg = context.op_config
    context.log.info(f"ingesting gs://{cfg['bucket']}/{cfg['name']} (generation {cfg['generation']})")


@dg.job(description="Launched by landing_files for one object; logs which one.")
def ingest_file():
    ingest()


# On where the module has set the sensor's subscription (the deployed code
# server), off elsewhere: a laptop's `dagster dev` or a local image check would
# otherwise fail a tick every 30 seconds for want of the variable. Turning it
# on in the UI still works anywhere (with DAGSTER_BUCKET_SENSOR_POLL=1 and
# Google credentials on a laptop).
_LANDING_STATUS = (
    dg.DefaultSensorStatus.RUNNING
    if os.environ.get(subscription_env_var("landing_files"))
    else dg.DefaultSensorStatus.STOPPED
)


@bucket_sensor(bucket=LANDING_BUCKET, prefix="incoming/", job=ingest_file, default_status=_LANDING_STATUS)
def landing_files(context: dg.SensorEvaluationContext, event: BucketEvent):
    # run_key is left unset: the kit derives it from the object's name and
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
def report(context: dg.OpExecutionContext) -> None:
    # Tags Dagster's scheduler writes on every scheduled run; absent when the
    # job is launched by hand, so the line then reads "none" for both.
    tags = context.run.tags
    schedule = tags.get("dagster/schedule_name", "none")
    scheduled_time = tags.get(".dagster/scheduled_execution_time", "none")
    context.log.info(f"daily report: launched by schedule {schedule} for {scheduled_time}")


@dg.job(description="Launched by daily_report; logs the scheduled time it ran for.")
def report_job():
    report()


daily_report = dg.ScheduleDefinition(
    name="daily_report",
    job=report_job,
    cron_schedule="0 6 * * *",
    execution_timezone="America/New_York",
    default_status=dg.DefaultScheduleStatus.RUNNING,
)


defs = dg.Definitions(jobs=[ingest_file, report_job], sensors=[landing_files], schedules=[daily_report])
