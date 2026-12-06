# Monthly raw archive

`raw-monthly-archive` is a Cloud Run Job that packs one UTC month of raw
crawler objects into a single Parquet file in a separate backup bucket.
Background and cost: issue #20.

## What it writes

| | Object |
|---|---|
| Source (read only) | `gs://side-project-weather-data/weather_data/<YYYY-MM-DD>/<object>` |
| Archive | `gs://<backup bucket>/weather_data/year=YYYY/month=MM/<YYYY-MM>.parquet` |
| Manifest | `gs://<backup bucket>/manifests/weather_data/<YYYY-MM>.json` |

The archive has one row per source object:

| Column | Type | |
|---|---|---|
| `object_name` | STRING | full source object name |
| `generation` | INT64 | source generation that was read |
| `size` | INT64 | payload size in bytes |
| `crc32c` | STRING | CRC32C of the payload, as GCS reports it |
| `time_created` | TIMESTAMP | when the crawler stored the object |
| `content_type` | STRING | the object's content type |
| `metadata` | STRING | custom object metadata as JSON (e.g. the crawler's `records_sha256`); `{}` if none |
| `payload` | BYTES | the object, byte for byte |

`payload` is BYTES rather than STRING so the archive holds exactly what was
stored, whatever it contains. In BigQuery, read it with
`SAFE_CONVERT_BYTES_TO_STRING(payload)`.

The manifest lists every source object (name, size, CRC32C, generation) and
the archive's own size, CRC32C and SHA-256. It is written last: **a month
counts as archived only when its manifest exists.**

## How a run goes

1. List the month in the source bucket.
2. If a manifest exists and lists the same objects: nothing to do.
   If it lists different objects: stop with exit code 2 and say what changed.
   The existing archive is never touched.
3. Download each object (pinned to the listed generation, checked against
   its CRC32C) and write the Parquet file locally, 36 objects per row group.
4. Read the file back and check every payload against the source checksums.
5. Upload the archive, check the stored object against the local file, then
   upload the manifest.

Every write is create-only. The job's service account has
`objectCreator` + `objectViewer` on the backup bucket, so it cannot
overwrite or delete an archive.

If a run dies between the archive and the manifest, the next run finds the
archive without a manifest, verifies it against the source and, if it
matches, only adds the manifest.

## Running it

Scheduled: 3rd of each month, 10:00 Asia/Taipei, for the previous UTC month.

Another month (backfill), one execution per month:

```bash
gcloud run jobs execute raw-monthly-archive --region=asia-east1 \
  --update-env-vars=MONTH=2026-03
```

A month with no source files fails (exit 1): on the schedule that means the
crawler stored nothing for a whole month. When backfilling across the
2026-06 to 2026-10 outage, add `ALLOW_EMPTY=true` to skip empty months.

| Variable | Default | |
|---|---|---|
| `MONTH` | previous UTC month | `YYYY-MM`; the current month is refused |
| `SOURCE_BUCKET` | set by Terraform | |
| `BACKUP_BUCKET` | set by Terraform | |
| `SOURCE_PREFIX` | `weather_data` | |
| `ALLOW_EMPTY` | unset | `true` to exit 0 on a month with no files |
| `LOCAL_OUT` | unset | dry run: write to this directory, do not use the backup bucket |

Exit codes: 0 done or nothing to do, 1 empty month or bad arguments,
2 archived but the source has changed, 3 verification failed.

## Local dry run

Reads the source bucket, writes nothing to GCS:

```bash
pip install -r infra/archive/requirements.txt
python infra/archive/archive_month.py --month 2026-11 \
  --source-bucket side-project-weather-data --local-out /tmp/archive-out
```

Downloading a month to a workstation is about 2 GiB of internet egress; for
anything more than a spot check, run the job on Cloud Run.

## Measured (2026-11, 4,309 objects)

| | |
|---|---|
| Source | 1.94 GiB |
| Archive | 29.8 MiB (67x) |
| Peak memory | 340 MB |
| Run time from a laptop | 6 min (network bound) |

## What a restore does not bring back

`restore_month.py` writes the payloads as files. Object metadata (content
type, the crawler's `records_sha256`) is in the archive's `content_type` and
`metadata` columns but is not re-applied automatically; set it when copying
back if it matters. The crawler's duplicate check reads `records_sha256`, so
a restored object without it is treated as "different content" and the next
fetch of the same observation would store a `.rev-` copy. That only matters
for the observation currently being served by CWA.

## Tests

```bash
cd infra/archive && python -m pytest -q tests
```
