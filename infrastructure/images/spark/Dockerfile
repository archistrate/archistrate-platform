# syntax=docker/dockerfile:1
# ---------------------------------------------------------------------------
# Platform Spark runtime image = official apache/spark + the lakehouse/streaming
# jars the stock image does not ship, BAKED IN so drivers/executors never
# download dependencies at runtime (no spark.jars.packages, no Ivy cache, no
# internet egress — same rule as the platform OpenSearch image).
#
# Used by every SparkApplication (Argo Workflows `spark-submit`, Spark Connect)
# and by the Spark History Server Deployment.
#
#   Delta Lake        delta-spark_4.0_2.13 + delta-storage 4.2.0 — PINNED to the
#                     version the Polaris 1.8.0 Spark client is built/tested
#                     with. Delta >= 4.3 NPEs in AbstractDeltaCatalogClient
#                     when Polaris delegates CREATE TABLE (verified); bump Delta
#                     only together with Polaris (UPGRADING.md "Spark").
#   Iceberg + Polaris polaris-spark-4.0_2.13 1.8.0 BUNDLE — contains the
#                     (shaded) Iceberg 1.11.0 Spark runtime + the Polaris
#                     catalog client (Iceberg tables AND Delta generic tables).
#                     Do NOT add a separate iceberg-spark-runtime jar.
#   AWS (S3)          hadoop-aws 3.4.1 (== the image's hadoop-client 3.4.1) +
#                     iceberg-aws-bundle 1.11.0 (AWS SDK v2 2.44.4, used by
#                     BOTH S3A and Iceberg S3FileIO — one SDK on the classpath)
#                     + the matching s3-transfer-manager (S3A needs it; the
#                     bundle omits it) + spark-hadoop-cloud (S3A committers).
#                     The SDK honours EKS Pod Identity via the default chain.
#   Kafka streaming   spark-sql-kafka-0-10 + token provider 4.0.4,
#                     kafka-clients 3.9.1, commons-pool2 2.12.0 (Spark's pins)
#   Formats/JDBC      spark-avro 4.0.4, PostgreSQL JDBC 42.7.14
#   Spark Connect     already in the base image (jars/spark-connect_2.13)
#
# Every jar is fetched from Maven Central and verified against a pinned SHA-1,
# so a rebuild of the same tag is byte-for-byte reproducible (prod ECR tags are
# immutable). Built + pushed by scripts/staging/build-images.sh (CI:
# build-images.yml); tracked in ./images.yaml (`build:` block).
# ---------------------------------------------------------------------------
ARG SPARK_BASE_TAG=4.0.4-scala2.13-java21-python3-ubuntu
FROM docker.io/apache/spark:${SPARK_BASE_TAG}
ARG SPARK_BASE_TAG

USER root

# "<sha1>  <maven path>" — keep versions in sync with the header above and
# platforms/spark/README.md "Version matrix".
RUN set -eux; \
    cd /opt/spark/jars; \
    while read -r sha path; do \
      [ -n "$sha" ] || continue; \
      f="$(basename "$path")"; \
      curl -fsSL --retry 5 -o "$f" "https://repo1.maven.org/maven2/$path"; \
      echo "$sha  $f" | sha1sum -c -; \
      chmod 0644 "$f"; \
    done <<'EOF'
27bacf82a8f30e5f415fe0c925569434c0e427f1 io/delta/delta-spark_4.0_2.13/4.2.0/delta-spark_4.0_2.13-4.2.0.jar
424127a2900ddb3ca0e5bf47e6ef7ce05c898399 io/delta/delta-storage/4.2.0/delta-storage-4.2.0.jar
2e16bb385f89d95bf3beae43d84293d302e800bf org/apache/polaris/polaris-spark-4.0_2.13/1.8.0/polaris-spark-4.0_2.13-1.8.0-bundle.jar
afe5b22dd5bc2d2c0639049b06a92dae2545cac7 org/apache/iceberg/iceberg-aws-bundle/1.11.0/iceberg-aws-bundle-1.11.0.jar
3ee1934ac45ab9642d12a4ca6b68f687fc40c6a6 software/amazon/awssdk/s3-transfer-manager/2.44.4/s3-transfer-manager-2.44.4.jar
641d8fe1d7683cdcc05cc3a794c0374553f6bd6a org/apache/hadoop/hadoop-aws/3.4.1/hadoop-aws-3.4.1.jar
659dc0831dbe6d1ca5aee8b9cdd6d68a29a62c6a org/apache/spark/spark-hadoop-cloud_2.13/4.0.4/spark-hadoop-cloud_2.13-4.0.4.jar
46e103f857d5c0240a93a5d6f42b170b782422b2 org/apache/spark/spark-sql-kafka-0-10_2.13/4.0.4/spark-sql-kafka-0-10_2.13-4.0.4.jar
4f36a3f0132d7976e3eb183f42a157a71c81b7e9 org/apache/spark/spark-token-provider-kafka-0-10_2.13/4.0.4/spark-token-provider-kafka-0-10_2.13-4.0.4.jar
86ca079953ed5606257ff298c24666b26da6985b org/apache/kafka/kafka-clients/3.9.1/kafka-clients-3.9.1.jar
458563f69fbdaebf7daadfe10dc3a22e42a7de50 org/apache/commons/commons-pool2/2.12.0/commons-pool2-2.12.0.jar
2b6f8ca976725b8bcbbfaed1ad03c7303fca4c8c org/apache/spark/spark-avro_2.13/4.0.4/spark-avro_2.13-4.0.4.jar
0e7c94ce80cb1dd9875ff44ffe6a40a8aaa3eefd org/postgresql/postgresql/42.7.14/postgresql-42.7.14.jar
EOF

# Platform jobs (smoke tests + reference pipelines), referenced as
# local:///opt/spark/platform/jobs/<job>.py by SparkApplications.
COPY --chown=185:185 jobs/ /opt/spark/platform/jobs/

USER 185

LABEL org.opencontainers.image.source="https://github.com/archistrate/archistrate-platform" \
      org.opencontainers.image.description="Apache Spark ${SPARK_BASE_TAG} + Delta 4.2.0 + Iceberg 1.11/Polaris 1.8 client + S3A + Kafka (archistrate-platform build)"
