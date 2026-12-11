"""Example code location with one bucket sensor.

A file landing under ``incoming/`` in the landing bucket starts one run of
``ingest_file`` for that object, with nobody opening the UI. The sensor is
declared here and nowhere else: ``python -m bucket_sensor export`` turns it
into ``bucket_sensors.auto.tfvars.json`` for ``tofu apply`` (see README.md).

``bucket_sensor`` is ``kit/bucket_sensor.py``, copied to the build context root
beside this package.
"""

import dagster as dg
from bucket_sensor import BucketEvent, bucket_sensor

# Replace with your bucket. It is declared in code, so changing it here and
# re-running the export is how the notification moves.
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


defs = dg.Definitions(jobs=[ingest_file], sensors=[landing_files])
