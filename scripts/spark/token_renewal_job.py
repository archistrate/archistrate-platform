"""Commit to an Iceberg table, wait until the Polaris token has expired, commit again.

The job of check-token-renewal.sh; not meant to be run on its own.

  token_renewal_job.py commit <seconds,seconds,...>  append at each offset after the first commit.
                                                     SPARK_REMOTE set: through Spark Connect
  token_renewal_job.py lifetime <token endpoint>     print how long the catalog's token lives
                                                     (needs POLARIS_CREDENTIAL: a driver pod)
"""
import json
import os
import sys
import time
import urllib.parse
import urllib.request
import uuid

TABLE = "lakehouse.platform_smoke.token_renewal"
ROWS = 10


def log(message):
    print(f"[token-renewal] {time.strftime('%H:%M:%S')} {message}", flush=True)


def lifetime(endpoint):
    client_id, secret = os.environ["POLARIS_CREDENTIAL"].split(":", 1)
    form = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": client_id,
                                   "client_secret": secret, "scope": "microprofile-jwt"})
    with urllib.request.urlopen(endpoint, form.encode(), timeout=30) as response:
        print(json.load(response)["expires_in"])


def commit(offsets):
    from pyspark.sql import SparkSession, functions as F

    spark = SparkSession.builder.getOrCreate()
    app = spark.conf.get("spark.app.id")
    run = uuid.uuid4().hex[:12]
    log(f"app={app} run={run} table={TABLE}")
    start = None
    for n, offset in enumerate([0, *offsets], start=1):
        if start is not None:
            time.sleep(max(0, start + offset - time.monotonic()))
        try:
            if start is None:
                spark.sql("CREATE NAMESPACE IF NOT EXISTS lakehouse.platform_smoke")
                spark.sql(f"CREATE TABLE IF NOT EXISTS {TABLE} (id BIGINT, run_id STRING) USING iceberg")
            spark.range(ROWS).withColumn("run_id", F.lit(run)).writeTo(TABLE).append()
            rows = spark.table(TABLE).where(F.col("run_id") == run).count()
            now = spark.conf.get("spark.app.id")
        except Exception as e:
            log(f"COMMIT {n} FAILED at +{offset}s: {type(e).__name__}: {' '.join(str(e).split())[:400]}")
            return 1
        if start is None:
            start = time.monotonic()
        if rows != n * ROWS or now != app:
            log(f"COMMIT {n} WRONG at +{offset}s: {rows} rows, expected {n * ROWS}; app {now}, expected {app}")
            return 1
        log(f"commit {n} ok at +{offset}s ({rows} rows)")
    log("OK")
    return 0


if __name__ == "__main__":
    if sys.argv[1] == "lifetime":
        lifetime(sys.argv[2])
    else:
        sys.exit(commit([int(s) for s in sys.argv[2].split(",")]))
