"""Lakehouse smoke test: Iceberg + Delta tables through the Polaris catalog.

Proves, end to end, the platform contract every Spark job relies on:
  * the `lakehouse` Spark catalog (Polaris Iceberg REST, Keycloak-authenticated)
    can create a namespace and an Iceberg table and commit appends;
  * a Delta table registered in Polaris as a generic table (explicit LOCATION,
    which Polaris requires for Delta) can be written by path and read by name;
  * both table formats expose history (Iceberg snapshots, Delta versions).

Environment (set by the platform defaults, see platforms/spark/README.md):
  LAKEHOUSE_CATALOG  Spark catalog name bound to Polaris (default: lakehouse)
  LAKEHOUSE_URI      storage root for Delta tables/checkpoints
                     (file:///lakehouse on kind, s3a://<bucket> on EKS)

Usage: lakehouse_smoke.py [namespace] [rows]
Exit code 0 only if every check passes.
"""
import os
import sys
import uuid

from pyspark.sql import SparkSession, functions as F


def main(argv):
    catalog = os.environ.get("LAKEHOUSE_CATALOG", "lakehouse")
    base = os.environ["LAKEHOUSE_URI"].rstrip("/")
    namespace = argv[1] if len(argv) > 1 else "platform_smoke"
    rows = int(argv[2]) if len(argv) > 2 else 100
    run_id = uuid.uuid4().hex[:12]

    spark = SparkSession.builder.appName("lakehouse-smoke").getOrCreate()
    ns = f"{catalog}.{namespace}"
    batch = (spark.range(rows)
             .withColumn("run_id", F.lit(run_id))
             .withColumn("ts", F.current_timestamp()))

    spark.sql(f"CREATE NAMESPACE IF NOT EXISTS {ns}")

    # --- Iceberg (native Polaris table) -------------------------------------
    iceberg = f"{ns}.iceberg_events"
    spark.sql(f"CREATE TABLE IF NOT EXISTS {iceberg} "
              "(id BIGINT, run_id STRING, ts TIMESTAMP) USING iceberg")
    batch.writeTo(iceberg).append()
    got = spark.table(iceberg).where(F.col("run_id") == run_id).count()
    check(got == rows, f"iceberg rows for run {run_id}: {got} != {rows}")
    snapshots = spark.sql(f"SELECT count(*) AS n FROM {iceberg}.snapshots").first()["n"]
    check(snapshots >= 1, "iceberg table has no snapshots")

    # --- Delta (Polaris generic table; explicit LOCATION, no CTAS) ----------
    delta = f"{ns}.delta_events"
    location = f"{base}/delta/{namespace}/delta_events"
    batch.limit(0).write.format("delta").mode("append").save(location)
    spark.sql(f"CREATE TABLE IF NOT EXISTS {delta} "
              f"(id BIGINT, run_id STRING, ts TIMESTAMP) USING delta LOCATION '{location}'")
    batch.write.format("delta").mode("append").save(location)
    got = spark.table(delta).where(F.col("run_id") == run_id).count()
    check(got == rows, f"delta rows for run {run_id}: {got} != {rows}")
    versions = spark.sql(f"DESCRIBE HISTORY delta.`{location}`").count()
    check(versions >= 1, "delta table has no history")

    print(f"LAKEHOUSE SMOKE OK run={run_id} iceberg={iceberg} "
          f"(snapshots={snapshots}) delta={delta} (versions={versions}) @ {location}")
    spark.stop()


def check(ok, message):
    if not ok:
        print(f"LAKEHOUSE SMOKE FAILED: {message}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv)
