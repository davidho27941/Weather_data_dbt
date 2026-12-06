"""Unpack a monthly archive back into the original files.

    python restore_month.py <archive.parquet> <output dir> [--only PREFIX]

`<archive.parquet>` is a local file: download it from the backup bucket
first. Each row is written to `<output dir>/<object_name>` and checked
against the CRC32C stored in the archive. Existing files are not
overwritten unless their content already matches.

Exit codes: 0 restored, 1 bad arguments, 3 a payload failed its checksum.
"""

from __future__ import annotations

import argparse
import os
import sys

import pyarrow.parquet as pq

from archive_month import crc32c_b64


def restore(archive_path: str, out_dir: str, only: str = "") -> tuple[int, int]:
    """Returns (files written, files already present with the same content)."""
    written = unchanged = 0
    parquet = pq.ParquetFile(archive_path)
    for index in range(parquet.num_row_groups):
        group = parquet.read_row_group(index, columns=["object_name", "size", "crc32c", "payload"])
        for row in range(group.num_rows):
            name = group["object_name"][row].as_py()
            if only and not name.startswith(only):
                continue
            payload = group["payload"][row].as_py()
            if len(payload) != group["size"][row].as_py() or crc32c_b64(payload) != group["crc32c"][row].as_py():
                raise ValueError(f"{name}: payload does not match the checksum stored in the archive")

            target = os.path.normpath(os.path.join(out_dir, name))
            if not target.startswith(os.path.normpath(out_dir) + os.sep):
                raise ValueError(f"{name}: refuses to write outside {out_dir}")
            if os.path.exists(target):
                with open(target, "rb") as fh:
                    if fh.read() == payload:
                        unchanged += 1
                        continue
                raise ValueError(f"{target} exists with different content; not overwritten")
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as fh:
                fh.write(payload)
            written += 1
    return written, unchanged


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("archive")
    parser.add_argument("out_dir")
    parser.add_argument("--only", default="", help="restore only objects whose name starts with this, e.g. weather_data/2026-11-19/")
    args = parser.parse_args(argv)
    if not os.path.isfile(args.archive):
        print(f"no such file: {args.archive}", file=sys.stderr)
        return 1
    try:
        written, unchanged = restore(args.archive, args.out_dir, args.only)
    except ValueError as exc:
        print(f"ERROR {exc}", file=sys.stderr)
        return 3
    print(f"restored {written} files to {args.out_dir} ({unchanged} already present and identical)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
