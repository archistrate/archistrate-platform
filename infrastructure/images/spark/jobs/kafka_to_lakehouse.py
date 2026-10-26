"""Kafka -> Iceberg structured streaming pipeline (platform reference job).

Reads a Kafka topic from the platform-shared Strimzi cluster (`internal`
listener, SASL_SSL + OAuth-over-PLAIN: the Keycloak `spark` client id/secret
are exchanged for a Keycloak token BY THE BROKER; ACLs = KafkaUser `spark`) and
appends every record to an Iceberg table in the Polaris `lakehouse` catalog,
with exactly-once checkpointing under LAKEHOUSE_URI/checkpoints/.

Trigger modes:
  available-now (default)  drain everything new since the last checkpoint and
                           exit — a batch-incremental step for Argo Workflows.
  processing-time=<dur>    run continuously (e.g. a long-lived SparkApplication
                           with restartPolicy Always), micro-batch every <dur>.

Environment (platform defaults; secrets come from the spark-platform-credentials
Secret, never from the SparkApplication):
  LAKEHOUSE_CATALOG, LAKEHOUSE_URI
  KAFKA_BOOTSTRAP_SERVERS, KAFKA_SASL_USERNAME, KAFKA_SASL_PASSWORD,
  KAFKA_TRUSTSTORE_LOCATION, KAFKA_TRUSTSTORE_PASSWORD

Usage:
  kafka_to_lakehouse.py --topic app-events --table streaming.app_events
                        [--trigger available-now|processing-time=30 seconds]
                        [--starting-offsets earliest|latest]
"""
import argparse
import os

from pyspark.sql import SparkSession, functions as F


def kafka_options(env=os.environ):
    jaas = ('org.apache.kafka.common.security.plain.PlainLoginModule required '
            f'username="{env["KAFKA_SASL_USERNAME"]}" password="{env["KAFKA_SASL_PASSWORD"]}";')
    return {
        "kafka.bootstrap.servers": env["KAFKA_BOOTSTRAP_SERVERS"],
        "kafka.security.protocol": "SASL_SSL",
        "kafka.sasl.mechanism": "PLAIN",
        "kafka.sasl.jaas.config": jaas,
        "kafka.ssl.truststore.type": "PKCS12",
        "kafka.ssl.truststore.location": env["KAFKA_TRUSTSTORE_LOCATION"],
        "kafka.ssl.truststore.password": env["KAFKA_TRUSTSTORE_PASSWORD"],
    }


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--topic", required=True)
    p.add_argument("--table", required=True, help="<namespace>.<table> in the lakehouse catalog")
    p.add_argument("--trigger", default="available-now")
    p.add_argument("--starting-offsets", default="earliest")
    p.add_argument("--consumer-group-prefix", default="spark")
    args = p.parse_args()

    catalog = os.environ.get("LAKEHOUSE_CATALOG", "lakehouse")
    base = os.environ["LAKEHOUSE_URI"].rstrip("/")
    table = f"{catalog}.{args.table}"
    namespace = table.rsplit(".", 1)[0]
    checkpoint = f"{base}/checkpoints/kafka_to_lakehouse/{args.table}"

    spark = SparkSession.builder.appName(f"kafka-to-lakehouse-{args.topic}").getOrCreate()
    spark.sql(f"CREATE NAMESPACE IF NOT EXISTS {namespace}")
    spark.sql(f"CREATE TABLE IF NOT EXISTS {table} ("
              "topic STRING, kafka_partition INT, kafka_offset BIGINT, "
              "kafka_timestamp TIMESTAMP, kafka_date DATE, key STRING, value STRING, "
              "ingested_at TIMESTAMP) USING iceberg PARTITIONED BY (kafka_date)")

    source = (spark.readStream.format("kafka")
              .options(**kafka_options())
              .option("subscribe", args.topic)
              .option("startingOffsets", args.starting_offsets)
              .option("groupIdPrefix", args.consumer_group_prefix)
              .option("failOnDataLoss", "false")
              .load()
              .select(F.col("topic"),
                      F.col("partition").alias("kafka_partition"),
                      F.col("offset").alias("kafka_offset"),
                      F.col("timestamp").alias("kafka_timestamp"),
                      F.to_date("timestamp").alias("kafka_date"),
                      F.col("key").cast("string").alias("key"),
                      F.col("value").cast("string").alias("value"),
                      F.current_timestamp().alias("ingested_at")))

    # Identity partitioning on kafka_date (not days(kafka_timestamp)): a
    # streaming write must cluster by the partition spec, and Spark cannot
    # resolve Iceberg transform functions through the Polaris catalog wrapper
    # ("days(kafka_timestamp) is not currently supported" — verified).
    # fanout-enabled avoids a per-batch sort by partition.
    writer = (source.writeStream.format("iceberg")
              .outputMode("append")
              .option("fanout-enabled", "true")
              .option("checkpointLocation", checkpoint))
    if args.trigger == "available-now":
        writer = writer.trigger(availableNow=True)
    elif args.trigger.startswith("processing-time="):
        writer = writer.trigger(processingTime=args.trigger.split("=", 1)[1])
    else:
        raise SystemExit(f"unsupported --trigger {args.trigger!r}")

    query = writer.toTable(table)
    query.awaitTermination()
    print(f"KAFKA->LAKEHOUSE done topic={args.topic} table={table} "
          f"rows={spark.table(table).count()}")
    spark.stop()


if __name__ == "__main__":
    main()
