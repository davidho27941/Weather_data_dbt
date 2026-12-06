"""Pack one UTC month of raw crawler objects into a single Parquet archive.

Source   gs://<source bucket>/<prefix>/<YYYY-MM-DD>/<object>
Archive  gs://<backup bucket>/<prefix>/year=YYYY/month=MM/<YYYY-MM>.parquet
Manifest gs://<backup bucket>/manifests/<prefix>/<YYYY-MM>.json

The archive holds one row per source object with the payload bytes
unchanged. The manifest is written last and is the commit marker: a month
counts as archived only when its manifest exists.

The job never overwrites or deletes anything. Every write is create-only
(`if_generation_match=0`); the source bucket is only read.

Exit codes
    0  archived, or already archived with the same content, or an empty
       month with --allow-empty
    1  empty month (without --allow-empty), or bad arguments
    2  the month is archived but the source no longer matches the manifest
    3  verification failed; nothing was committed
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import logging
import os
import re
import sys
import tempfile
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from typing import Iterable, Optional

import google_crc32c
import pyarrow as pa
import pyarrow.parquet as pq

logger = logging.getLogger("archive_month")

MANIFEST_VERSION = 1
DOWNLOAD_THREADS = 8  # below urllib3's default pool of 10 connections
# Objects per Parquet row group. A day is about 144 objects of ~480 KB; a
# row group of 36 keeps peak memory near 100 MB of payloads while similar
# consecutive payloads still compress against each other.
ROW_GROUP_OBJECTS = 36

# One row per source object. `payload` is BYTES, not STRING: the archive must
# hold exactly what the crawler stored, whatever it turns out to contain.
SCHEMA = pa.schema(
    [
        ("object_name", pa.string()),
        ("generation", pa.int64()),
        ("size", pa.int64()),
        ("crc32c", pa.string()),
        ("time_created", pa.timestamp("us", tz="UTC")),
        ("content_type", pa.string()),
        # Custom object metadata as a JSON object (e.g. the crawler's
        # `records_sha256`); "{}" when the object has none.
        ("metadata", pa.string()),
        ("payload", pa.binary()),
    ]
)


class ArchiveError(Exception):
    """Raised with the exit code the process should end with."""

    def __init__(self, message: str, exit_code: int):
        super().__init__(message)
        self.exit_code = exit_code


@dataclass(frozen=True)
class SourceObject:
    name: str
    generation: int
    size: int
    crc32c: str
    time_created: str  # ISO 8601, UTC
    content_type: str = ""
    metadata: str = "{}"  # custom object metadata, JSON

    @property
    def identity(self) -> tuple:
        # Generation is left out on purpose: it is recorded, but a rerun must
        # compare content, not the incarnation of the object.
        return (self.name, self.size, self.crc32c)


def crc32c_b64(data: bytes) -> str:
    """CRC32C in the base64 form GCS reports on object metadata."""
    return base64.b64encode(google_crc32c.Checksum(data).digest()).decode("ascii")


def file_checksums(path: str) -> tuple[str, str, int]:
    """(crc32c base64, sha256 hex, size) of a local file, read in chunks."""
    crc = google_crc32c.Checksum()
    sha = hashlib.sha256()
    size = 0
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            crc.update(chunk)
            sha.update(chunk)
            size += len(chunk)
    return base64.b64encode(crc.digest()).decode("ascii"), sha.hexdigest(), size


def parse_month(value: str) -> tuple[int, int]:
    if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])", value):
        raise ArchiveError(f"month must look like YYYY-MM, got {value!r}", 1)
    return int(value[:4]), int(value[5:])


def previous_month(now: datetime) -> str:
    year, month = now.year, now.month - 1
    if month == 0:
        year, month = year - 1, 12
    return f"{year:04d}-{month:02d}"


def archive_name(prefix: str, month: str) -> str:
    year, mon = parse_month(month)
    return f"{prefix}/year={year:04d}/month={mon:02d}/{month}.parquet"


def manifest_name(prefix: str, month: str) -> str:
    return f"manifests/{prefix}/{month}.json"


def list_source(bucket, prefix: str, month: str) -> list[SourceObject]:
    """Every object of the month, sorted by name. Folder placeholders
    (zero-byte objects whose name ends in "/") are not data and are skipped."""
    objects = []
    for blob in bucket.list_blobs(prefix=f"{prefix}/{month}-"):
        if blob.name.endswith("/"):
            continue
        objects.append(
            SourceObject(
                name=blob.name,
                generation=int(blob.generation),
                size=int(blob.size),
                crc32c=blob.crc32c,
                time_created=blob.time_created.astimezone(timezone.utc).isoformat(),
                content_type=blob.content_type or "",
                metadata=json.dumps(blob.metadata or {}, sort_keys=True, ensure_ascii=False),
            )
        )
    return sorted(objects, key=lambda o: o.name)


def group_by_day(objects: Iterable[SourceObject], prefix: str) -> dict[str, list[SourceObject]]:
    """Objects grouped by their date folder, in name order."""
    days: dict[str, list[SourceObject]] = defaultdict(list)
    for obj in objects:
        days[obj.name[len(prefix) + 1 :].split("/", 1)[0]].append(obj)
    return dict(sorted(days.items()))


def download(bucket, obj: SourceObject) -> bytes:
    """Payload of exactly the listed generation, checked against the CRC32C
    the listing reported."""
    data = bucket.blob(obj.name, generation=obj.generation).download_as_bytes()
    if len(data) != obj.size or crc32c_b64(data) != obj.crc32c:
        raise ArchiveError(f"download of {obj.name} does not match its listed checksum", 3)
    return data


def write_archive(bucket, objects: list[SourceObject], prefix: str, path: str) -> None:
    """Stream the month into a local Parquet file, a few dozen objects per
    row group, so memory holds only one row group of payloads at a time."""
    with pq.ParquetWriter(path, SCHEMA, compression="zstd", compression_level=9) as writer:
        for day, day_objects in group_by_day(objects, prefix).items():
            for start in range(0, len(day_objects), ROW_GROUP_OBJECTS):
                chunk = day_objects[start : start + ROW_GROUP_OBJECTS]
                with ThreadPoolExecutor(max_workers=DOWNLOAD_THREADS) as pool:
                    payloads = list(pool.map(lambda o: download(bucket, o), chunk))
                table = pa.table(
                    {
                        "object_name": [o.name for o in chunk],
                        "generation": [o.generation for o in chunk],
                        "size": [o.size for o in chunk],
                        "crc32c": [o.crc32c for o in chunk],
                        "time_created": [datetime.fromisoformat(o.time_created) for o in chunk],
                        "content_type": [o.content_type for o in chunk],
                        "metadata": [o.metadata for o in chunk],
                        "payload": payloads,
                    },
                    schema=SCHEMA,
                )
                writer.write_table(table)
                del table, payloads
            logger.info("packed %s: %d objects", day, len(day_objects))


def verify_archive(path: str, objects: list[SourceObject]) -> None:
    """Read the archive back and check it against the listing: same object
    names, and every payload still has the checksum the source reported."""
    expected = {o.name: o for o in objects}
    seen = set()
    parquet = pq.ParquetFile(path)
    for index in range(parquet.num_row_groups):
        group = parquet.read_row_group(index, columns=["object_name", "payload"])
        names, payloads = group["object_name"], group["payload"]
        for row in range(group.num_rows):
            name, payload = names[row].as_py(), payloads[row].as_py()
            obj = expected.get(name)
            if obj is None:
                raise ArchiveError(f"archive holds {name}, which is not in the source listing", 3)
            if name in seen:
                raise ArchiveError(f"archive holds {name} more than once", 3)
            if len(payload) != obj.size or crc32c_b64(payload) != obj.crc32c:
                raise ArchiveError(f"archived payload of {name} does not match the source checksum", 3)
            seen.add(name)
        del group, names, payloads
    missing = set(expected) - seen
    if missing:
        raise ArchiveError(f"archive is missing {len(missing)} objects, e.g. {sorted(missing)[0]}", 3)


def build_manifest(
    month: str, source_bucket: str, prefix: str, archive: str, path: str, objects: list[SourceObject]
) -> dict:
    crc, sha, size = file_checksums(path)
    return {
        "manifest_version": MANIFEST_VERSION,
        "month": month,
        "source_bucket": source_bucket,
        "source_prefix": prefix,
        "archive_object": archive,
        "archive_size": size,
        "archive_crc32c": crc,
        "archive_sha256": sha,
        "object_count": len(objects),
        "total_bytes": sum(o.size for o in objects),
        "created_at": datetime.now(timezone.utc).isoformat(),
        "objects": [asdict(o) for o in objects],
    }


def describe_difference(objects: list[SourceObject], manifest: dict) -> str:
    current = {o.identity for o in objects}
    archived = {(o["name"], o["size"], o["crc32c"]) for o in manifest["objects"]}
    current_names = {i[0] for i in current}
    archived_names = {i[0] for i in archived}
    added = current_names - archived_names
    removed = archived_names - current_names
    changed = {i[0] for i in current ^ archived} - added - removed
    return f"{len(added)} added, {len(removed)} removed, {len(changed)} changed since the archive was made"


def is_precondition_failed(exc: Exception) -> bool:
    return getattr(exc, "code", None) == 412


def create_only_from_file(bucket, name: str, path: str, content_type: str) -> None:
    try:
        bucket.blob(name).upload_from_filename(
            path, content_type=content_type, if_generation_match=0, checksum="crc32c"
        )
    except Exception as exc:
        if is_precondition_failed(exc):
            raise ArchiveError(f"{name} was created by another run; rerun to reconcile", 3) from exc
        raise


def create_only_from_string(bucket, name: str, data: str, content_type: str) -> None:
    try:
        bucket.blob(name).upload_from_string(
            data, content_type=content_type, if_generation_match=0, checksum="crc32c"
        )
    except Exception as exc:
        if is_precondition_failed(exc):
            raise ArchiveError(f"{name} was created by another run; rerun to reconcile", 3) from exc
        raise


def archive_month(
    source,
    backup,
    month: str,
    prefix: str,
    *,
    source_bucket_name: str = "",
    allow_empty: bool = False,
    local_out: Optional[str] = None,
    now: Optional[datetime] = None,
) -> str:
    """Archive one month. Returns "archived", "already-archived",
    "manifest-restored" or "empty". Raises ArchiveError otherwise.

    With `local_out`, the archive and manifest are written to that directory
    and the backup bucket is not touched (`backup` may be None).
    """
    now = now or datetime.now(timezone.utc)
    year, mon = parse_month(month)
    if (year, mon) >= (now.year, now.month):
        raise ArchiveError(f"{month} is not over yet (UTC); only finished months are archived", 1)

    objects = list_source(source, prefix, month)
    archive = archive_name(prefix, month)
    manifest_object = manifest_name(prefix, month)
    logger.info("%s: %d source objects, %d bytes", month, len(objects), sum(o.size for o in objects))

    if backup is not None and local_out is None:
        existing = backup.get_blob(manifest_object)
        if existing is not None:
            manifest = json.loads(existing.download_as_bytes())
            archived = {(o["name"], o["size"], o["crc32c"]) for o in manifest["objects"]}
            if archived == {o.identity for o in objects}:
                logger.info("%s is already archived with the same %d objects; nothing to do", month, len(objects))
                return "already-archived"
            raise ArchiveError(
                f"{month} is archived, but the source has changed: {describe_difference(objects, manifest)}. "
                "The archive was left as it is.",
                2,
            )

    if not objects:
        if allow_empty:
            logger.info("%s has no source objects; skipped (--allow-empty)", month)
            return "empty"
        raise ArchiveError(f"{month} has no source objects under {prefix}/", 1)

    with tempfile.TemporaryDirectory() as workdir:
        path = os.path.join(workdir, f"{month}.parquet")
        outcome = "archived"

        orphan = None if (backup is None or local_out is not None) else backup.get_blob(archive)
        if orphan is not None:
            # A previous run uploaded the archive and stopped before the
            # manifest. Adopt it only if it verifies against today's source.
            logger.warning("%s exists without a manifest; verifying it instead of rebuilding", archive)
            orphan.download_to_filename(path)
            verify_archive(path, objects)
            outcome = "manifest-restored"
        else:
            write_archive(source, objects, prefix, path)
            verify_archive(path, objects)

        manifest = build_manifest(month, source_bucket_name, prefix, archive, path, objects)
        manifest_json = json.dumps(manifest, ensure_ascii=False, indent=1)
        logger.info(
            "%s verified: %d objects, %d bytes -> %d bytes (%.1fx)",
            month,
            manifest["object_count"],
            manifest["total_bytes"],
            manifest["archive_size"],
            manifest["total_bytes"] / max(manifest["archive_size"], 1),
        )

        if local_out is not None:
            os.makedirs(local_out, exist_ok=True)
            os.replace(path, os.path.join(local_out, f"{month}.parquet"))
            with open(os.path.join(local_out, f"{month}.manifest.json"), "w", encoding="utf-8") as fh:
                fh.write(manifest_json)
            logger.info("dry run: wrote %s.parquet and its manifest to %s", month, local_out)
            return outcome

        if orphan is None:
            create_only_from_file(backup, archive, path, "application/vnd.apache.parquet")
        stored = backup.get_blob(archive)
        if stored is None or stored.crc32c != manifest["archive_crc32c"] or int(stored.size) != manifest["archive_size"]:
            raise ArchiveError(f"{archive} in the backup bucket does not match the verified local file", 3)

        # Written last: the manifest is what marks the month as archived.
        create_only_from_string(backup, manifest_object, manifest_json, "application/json")
        logger.info("%s committed: %s + %s", month, archive, manifest_object)
        return outcome


def env_flag(name: str) -> bool:
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes")


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--month", default=os.environ.get("MONTH", ""), help="YYYY-MM (UTC). Default: last month.")
    parser.add_argument("--source-bucket", default=os.environ.get("SOURCE_BUCKET", ""))
    parser.add_argument("--backup-bucket", default=os.environ.get("BACKUP_BUCKET", ""))
    parser.add_argument("--prefix", default=os.environ.get("SOURCE_PREFIX", "weather_data"))
    parser.add_argument("--allow-empty", action="store_true", default=env_flag("ALLOW_EMPTY"))
    parser.add_argument(
        "--local-out",
        default=os.environ.get("LOCAL_OUT", ""),
        help="Dry run: write the archive and manifest to this directory; the backup bucket is not used.",
    )
    args = parser.parse_args(argv)

    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s", stream=sys.stdout)

    try:
        month = args.month or previous_month(datetime.now(timezone.utc))
        parse_month(month)
        if not args.source_bucket:
            raise ArchiveError("SOURCE_BUCKET is required", 1)
        if not args.local_out and not args.backup_bucket:
            raise ArchiveError("BACKUP_BUCKET is required (or use --local-out for a dry run)", 1)

        from google.cloud import storage  # imported here so tests need no credentials

        client = storage.Client()
        source = client.bucket(args.source_bucket)
        backup = client.bucket(args.backup_bucket) if not args.local_out else None
        outcome = archive_month(
            source,
            backup,
            month,
            args.prefix.strip("/"),
            source_bucket_name=args.source_bucket,
            allow_empty=args.allow_empty,
            local_out=args.local_out or None,
        )
    except ArchiveError as exc:
        logger.error("%s", exc)
        return exc.exit_code

    logger.info("result: %s", outcome)
    return 0


if __name__ == "__main__":
    sys.exit(main())
