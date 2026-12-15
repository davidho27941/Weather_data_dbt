#!/usr/bin/env bash
#
# Rebuilds the bronze table of CODiS daily reports (ADR-005).
#
#   1. bq load every object under gs://<bucket>/codis_daily/ into the
#      transient table codis_reports_staging, one row per object (= one
#      station and month), the response in a JSON column.
#   2. codis_load.sql splits them into one row per station and day and
#      replaces <dataset>.codis_daily.
#
# Called at the end of daily_load.sh, so it runs in the bronze-daily-load
# job. The reports change once a month; rebuilding daily costs a load job
# (free) and one scan of about 1 GB, and means a new month needs no extra
# step.
#
# Usage:
#   ./codis_load.sh
#   BQ_DATASET=weather_dev_staging ./codis_load.sh    # a copy outside bronze
#
set -euo pipefail

PROJECT="${GCP_PROJECT_ID:-side-project-staging}"
LOCATION="${BQ_LOCATION:-asia-east1}"
DATASET="${BQ_DATASET:-weather_raw}"
BUCKET="${GCS_BUCKET:-side-project-weather-data}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_FILE="${SCRIPT_DIR}/codis_load.sql"
SCHEMA_FILE="${SCRIPT_DIR}/schemas/codis_reports.json"
STAGING_TABLE="${DATASET}.codis_reports_staging"

if [ ! -f "${SCHEMA_FILE}" ]; then
  echo "Error: schema file not found: ${SCHEMA_FILE}" >&2
  exit 1
fi

echo "CODiS load — project=${PROJECT}  location=${LOCATION}  dataset=${DATASET}"

# Explicit schema, never autodetect: `response` must stay one JSON value so
# that bronze holds what CODiS sent. --max_bad_records=0: an object that does
# not parse stops the load instead of being skipped.
echo "==> loading gs://${BUCKET}/codis_daily/*"
bq load \
  --project_id="${PROJECT}" \
  --location="${LOCATION}" \
  --source_format=NEWLINE_DELIMITED_JSON \
  --schema="${SCHEMA_FILE}" \
  --replace \
  --max_bad_records=0 \
  "${STAGING_TABLE}" \
  "gs://${BUCKET}/codis_daily/*"

echo "==> rebuilding ${DATASET}.codis_daily"
bq query \
  --project_id="${PROJECT}" \
  --location="${LOCATION}" \
  --use_legacy_sql=false \
  --parameter="dataset:STRING:${DATASET}" \
  --parameter="bucket:STRING:${BUCKET}" \
  < "${SQL_FILE}"

echo "CODiS load complete."
