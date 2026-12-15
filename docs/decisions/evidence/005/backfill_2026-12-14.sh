#!/bin/bash
# Backfill CODiS daily reports by calling /v1/codis_daily one call at a time.
# Usage: codis_backfill.sh <logfile>
LOG="$1"; P=side-project-staging
U=$(gcloud run services describe weather-crawler-service --region=asia-east1 --project=$P --format='value(status.url)')
SLICES="cwb:0 auto_C0:0 agr:0 agr:80 agr:160"
bad=0
for ym in $(python3 -I -c "
y,m=2024,8
while (y,m)<=(2026,12):
    print(f'{y}-{m:02d}'); m+=1
    if m==13: y,m=y+1,1"); do
  for s in $SLICES; do
    t=${s%%:*}; o=${s##*:}
    if [ "$ym" = "2026-11" ] && { [ "$s" = "cwb:0" ] || [ "$s" = "agr:0" ]; }; then echo "$(date -u +%FT%TZ) $ym $s SKIP already fetched" >> "$LOG"; continue; fi
    for try in 1 2; do
      T=$(gcloud auth print-identity-token)
      out=$(curl -s --max-time 310 -H "Authorization: Bearer $T" -w " HTTP=%{http_code} t=%{time_total}" "$U/v1/codis_daily?stn_type=$t&month=$ym&offset=$o&limit=80")
      echo "$(date -u +%FT%TZ) $ym $s try$try $out" >> "$LOG"
      case "$out" in *"HTTP=200"*) ok=1; break;; *) ok=0; sleep 60;; esac
    done
    if [ $ok = 1 ]; then bad=0; else bad=$((bad+1)); fi
    if [ $bad -ge 3 ]; then echo "$(date -u +%FT%TZ) ABORT: 3 calls failed in a row" >> "$LOG"; exit 1; fi
    sleep 5
  done
done
echo "$(date -u +%FT%TZ) DONE" >> "$LOG"
