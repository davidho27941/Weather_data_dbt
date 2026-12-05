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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_FILE="${SCRIPT_DIR}/daily_load.sql"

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
for TARGET_DATE in "${TARGET_DATES[@]}"; do
  echo "==> loading ${TARGET_DATE}"
  bq query \
    --project_id="${PROJECT}" \
    --location="${LOCATION}" \
    --use_legacy_sql=false \
    --max_rows=0 \
    --parameter="target_date:STRING:${TARGET_DATE}" \
    < "${SQL_FILE}"
done

echo "Daily load complete."
