#!/usr/bin/env bash
#
# Thin wrapper around daily_load.sql for ad-hoc / backfill execution.
#
# In production this SQL is meant to run as a BigQuery Scheduled Query
# (see daily_load.sql header comment for deployment notes). This shell
# wrapper exists for:
#
#   - Local sanity testing before deploying the scheduled query.
#   - Manual backfills:  YESTERDAY=2026-05-08 ./daily_load.sh
#   - One-off CI / cron-style invocation if you prefer that over BQ schedules.
#
# Usage:
#   ./daily_load.sh                # loads the two most recent folders (see below)
#   YESTERDAY=2026-05-08 ./daily_load.sh    # loads exactly that one folder
#
# Why the default loads TWO days
# ------------------------------
# The crawler names GCS folders by UTC date, but the scheduled run is at
# 02:00 Asia/Taipei = 18:00 UTC of the previous day. At that moment
# "yesterday in Asia/Taipei" is a folder that is only 18 hours full, and a
# one-day load would never come back for its last 6 hours. So the default
# run loads yesterday (partial, keeps bronze fresh) AND the day before (now
# complete). The MERGE is idempotent on (station_id, measure_at), so the
# overlap costs one extra MERGE and nothing else. It also self-heals a
# single missed run.
#
set -euo pipefail

PROJECT="${GCP_PROJECT_ID:-side-project-staging}"
LOCATION="${BQ_LOCATION:-asia-east1}"
DATASET="${BQ_DATASET:-weather_raw}"
BUCKET="${GCS_BUCKET:-side-project-weather-data}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_FILE="${SCRIPT_DIR}/daily_load.sql"
SCHEMA_FILE="${SCRIPT_DIR}/schemas/observations.json"
STAGING_TABLE="${DATASET}.observations_daily_staging"

if [ ! -f "${SCHEMA_FILE}" ]; then
  echo "Error: schema file not found: ${SCHEMA_FILE}" >&2
  exit 1
fi

if [ -n "${YESTERDAY:-}" ]; then
  TARGET_DATES=("${YESTERDAY}")
  echo "Daily load — target_date=${YESTERDAY} (override)"
else
  # Oldest first, so the complete day lands before the partial one.
  #
  # Plain `date`, no python: the cloud-sdk:slim image has no python3 on
  # PATH. TZ is the POSIX form "UTC-8" (= UTC+8; Taiwan has no DST) so it
  # works without tzdata. GNU date (the image) takes -d, BSD date (macOS,
  # for local runs) takes -v.
  taipei_days_ago() {
    TZ=UTC-8 date -d "$1 days ago" +%F 2>/dev/null || TZ=UTC-8 date -v"-$1d" +%F
  }
  TARGET_DATES=("$(taipei_days_ago 2)" "$(taipei_days_ago 1)")
  for d in "${TARGET_DATES[@]}"; do
    if [[ ! "${d}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      echo "Error: could not compute default target dates (got '${d}')." >&2
      exit 1
    fi
  done
  echo "Daily load — target_dates=${TARGET_DATES[*]} (default: day before yesterday + yesterday, Asia/Taipei)"
fi
echo "             project=${PROJECT}  location=${LOCATION}"

# --location is mandatory: weather_raw is in asia-east1 but bq's default
# is US, so without it the query lands on the wrong region and errors
# out with "Dataset weather_raw was not found in location US".
#
# Two steps per day:
#   1. bq load the day's files into the staging table with the explicit
#      schema (every measurement and code is STRING). Never autodetect: it
#      turns "09007" into 9007 and "2.0" into 2. --ignore_unknown_values
#      because the schema lists only the fields bronze keeps.
#   2. daily_load.sql MERGEs the staging table into bronze and drops it.
for TARGET_DATE in "${TARGET_DATES[@]}"; do
  echo "==> loading ${TARGET_DATE}"
  bq load \
    --project_id="${PROJECT}" \
    --location="${LOCATION}" \
    --source_format=NEWLINE_DELIMITED_JSON \
    --schema="${SCHEMA_FILE}" \
    --replace \
    --max_bad_records=0 \
    --ignore_unknown_values \
    "${STAGING_TABLE}" \
    "gs://${BUCKET}/weather_data/${TARGET_DATE}/*.json"

  echo "==> merging ${TARGET_DATE}"
  bq query \
    --project_id="${PROJECT}" \
    --location="${LOCATION}" \
    --use_legacy_sql=false \
    --max_rows=0 \
    --parameter="target_date:STRING:${TARGET_DATE}" \
    < "${SQL_FILE}"
done

echo "Daily load complete."

# The CODiS daily reports (ADR-005) are rebuilt in the same job, after the
# observations so that a problem with CODiS cannot hold them back. A failure
# here still fails the job. Set SKIP_CODIS_LOAD=1 to leave them out, e.g.
# for an observations backfill.
if [ "${SKIP_CODIS_LOAD:-0}" != "1" ]; then
  "${SCRIPT_DIR}/codis_load.sh"
fi
