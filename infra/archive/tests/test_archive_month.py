import json
import os
import sys
from datetime import datetime, timezone

import pyarrow.parquet as pq
import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import archive_month as am  # noqa: E402

NOW = datetime(2026, 12, 3, 4, 0, tzinfo=timezone.utc)
PREFIX = "weather_data"


class PreconditionFailed(Exception):
    code = 412


class FakeBlob:
    def __init__(self, bucket, name, generation=None):
        self.bucket, self.name, self._generation = bucket, name, generation

    def _stored(self):
        return self.bucket.objects[self.name]

    @property
    def generation(self):
        return self._stored()["generation"]

    @property
    def size(self):
        return len(self._stored()["data"])

    @property
    def crc32c(self):
        return am.crc32c_b64(self._stored()["data"])

    @property
    def time_created(self):
        return datetime(2026, 11, 1, tzinfo=timezone.utc)

    @property
    def content_type(self):
        return "application/json"

    @property
    def metadata(self):
        return self._stored().get("metadata")

    def download_as_bytes(self):
        stored = self._stored()
        if self._generation is not None and self._generation != stored["generation"]:
            raise KeyError(f"generation {self._generation} of {self.name} is gone")
        self.bucket.downloads += 1
        return stored["data"]

    def download_to_filename(self, path):
        with open(path, "wb") as fh:
            fh.write(self.download_as_bytes())

    def _create(self, data, if_generation_match):
        assert if_generation_match == 0, "every write must be create-only"
        if self.name in self.bucket.objects:
            raise PreconditionFailed(self.name)
        self.bucket.put(self.name, data)

    def upload_from_filename(self, path, content_type=None, if_generation_match=None, checksum=None):
        with open(path, "rb") as fh:
            self._create(fh.read(), if_generation_match)

    def upload_from_string(self, data, content_type=None, if_generation_match=None, checksum=None):
        self._create(data.encode() if isinstance(data, str) else data, if_generation_match)


class FakeBucket:
    def __init__(self):
        self.objects, self.downloads, self._gen = {}, 0, 0

    def put(self, name, data, metadata=None):
        self._gen += 1
        self.objects[name] = {"data": data, "generation": self._gen, "metadata": metadata}

    def blob(self, name, generation=None):
        return FakeBlob(self, name, generation)

    def get_blob(self, name):
        return FakeBlob(self, name) if name in self.objects else None

    def list_blobs(self, prefix=""):
        return [FakeBlob(self, n) for n in sorted(self.objects) if n.startswith(prefix)]


def payload(day, tick):
    return json.dumps({"records": {"day": day, "tick": tick, "名稱": "臺北"}}, ensure_ascii=False).encode()


@pytest.fixture
def source():
    bucket = FakeBucket()
    for day in ("2026-11-01", "2026-11-02", "2026-11-30"):
        for tick in ("00_00", "00_10", "00_20"):
            bucket.put(f"{PREFIX}/{day}/{tick}.json", payload(day, tick))
    bucket.put(
        f"{PREFIX}/2026-11-02/00_10.rev-1a2b3c4d.json",
        payload("2026-11-02", "rev"),
        metadata={"records_sha256": "1a2b3c4d"},
    )
    bucket.put(f"{PREFIX}/2026-11-02/", b"")  # folder placeholder
    bucket.put(f"{PREFIX}/2026-10-31/23_50.json", payload("2026-10-31", "23_50"))
    bucket.put(f"{PREFIX}/2026-12-01/00_00.json", payload("2026-12-01", "00_00"))
    return bucket


def run(source, backup, month="2026-11", **kwargs):
    return am.archive_month(source, backup, month, PREFIX, source_bucket_name="src", now=NOW, **kwargs)


def read_archive(backup, month="2026-11"):
    import io

    return pq.read_table(io.BytesIO(backup.objects[am.archive_name(PREFIX, month)]["data"]))


def test_names_use_hive_layout_and_a_separate_manifest_tree():
    assert am.archive_name(PREFIX, "2026-11") == "weather_data/year=2026/month=11/2026-11.parquet"
    assert am.manifest_name(PREFIX, "2026-03") == "manifests/weather_data/2026-03.json"


def test_previous_month_wraps_the_year():
    assert am.previous_month(datetime(2026, 1, 3, tzinfo=timezone.utc)) == "2025-12"
    assert am.previous_month(NOW) == "2026-11"


def test_archives_only_the_month_with_payloads_unchanged(source):
    backup = FakeBucket()
    assert run(source, backup) == "archived"

    table = read_archive(backup)
    names = table["object_name"].to_pylist()
    assert len(names) == 10
    assert all(n.startswith(f"{PREFIX}/2026-11-") and not n.endswith("/") for n in names)
    assert f"{PREFIX}/2026-11-02/00_10.rev-1a2b3c4d.json" in names
    for name, data in zip(names, table["payload"].to_pylist()):
        assert data == source.objects[name]["data"]


def test_object_metadata_and_content_type_are_archived(source):
    backup = FakeBucket()
    run(source, backup)
    rows = {r["object_name"]: r for r in read_archive(backup).drop_columns(["payload"]).to_pylist()}

    revised = rows[f"{PREFIX}/2026-11-02/00_10.rev-1a2b3c4d.json"]
    assert json.loads(revised["metadata"]) == {"records_sha256": "1a2b3c4d"}
    assert revised["content_type"] == "application/json"
    assert rows[f"{PREFIX}/2026-11-01/00_00.json"]["metadata"] == "{}"

    manifest = json.loads(backup.objects[am.manifest_name(PREFIX, "2026-11")]["data"])
    assert {o["name"]: o["metadata"] for o in manifest["objects"]}[revised["object_name"]] == revised["metadata"]


def test_days_are_split_into_bounded_row_groups(source, monkeypatch):
    import io

    monkeypatch.setattr(am, "ROW_GROUP_OBJECTS", 2)
    backup = FakeBucket()
    run(source, backup)
    parquet = pq.ParquetFile(io.BytesIO(backup.objects[am.archive_name(PREFIX, "2026-11")]["data"]))
    # 3 + 4 + 3 objects over three days, at most 2 per group
    assert [parquet.metadata.row_group(i).num_rows for i in range(parquet.num_row_groups)] == [2, 1, 2, 2, 2, 1]


def test_manifest_describes_the_archive(source):
    backup = FakeBucket()
    run(source, backup)
    manifest = json.loads(backup.objects[am.manifest_name(PREFIX, "2026-11")]["data"])
    archive = backup.objects[manifest["archive_object"]]["data"]

    assert manifest["month"] == "2026-11" and manifest["source_bucket"] == "src"
    assert manifest["object_count"] == 10 == len(manifest["objects"])
    assert manifest["archive_size"] == len(archive)
    assert manifest["archive_crc32c"] == am.crc32c_b64(archive)
    assert manifest["total_bytes"] == sum(o["size"] for o in manifest["objects"])


def test_rerun_of_an_archived_month_does_nothing(source):
    backup = FakeBucket()
    run(source, backup)
    before, downloads = dict(backup.objects), source.downloads

    assert run(source, backup) == "already-archived"
    assert backup.objects == before
    assert source.downloads == downloads


def test_source_change_after_archiving_is_reported_not_overwritten(source):
    backup = FakeBucket()
    run(source, backup)
    before = dict(backup.objects)
    source.put(f"{PREFIX}/2026-11-30/00_30.json", payload("2026-11-30", "late"))

    with pytest.raises(am.ArchiveError) as exc:
        run(source, backup)
    assert exc.value.exit_code == 2 and "1 added" in str(exc.value)
    assert backup.objects == before


def test_archive_without_manifest_is_adopted_when_it_verifies(source):
    backup = FakeBucket()
    run(source, backup)
    del backup.objects[am.manifest_name(PREFIX, "2026-11")]
    archive_before = backup.objects[am.archive_name(PREFIX, "2026-11")]

    assert run(source, backup) == "manifest-restored"
    assert backup.objects[am.archive_name(PREFIX, "2026-11")] == archive_before
    assert am.manifest_name(PREFIX, "2026-11") in backup.objects


def test_archive_without_manifest_that_does_not_verify_is_refused(source):
    backup = FakeBucket()
    run(source, backup)
    del backup.objects[am.manifest_name(PREFIX, "2026-11")]
    source.put(f"{PREFIX}/2026-11-30/00_30.json", payload("2026-11-30", "late"))

    with pytest.raises(am.ArchiveError) as exc:
        run(source, backup)
    assert exc.value.exit_code == 3
    assert am.manifest_name(PREFIX, "2026-11") not in backup.objects


def test_corrupt_download_commits_nothing(source, monkeypatch):
    backup = FakeBucket()
    monkeypatch.setattr(FakeBlob, "download_as_bytes", lambda self: b"corrupt")

    with pytest.raises(am.ArchiveError) as exc:
        run(source, backup)
    assert exc.value.exit_code == 3
    assert backup.objects == {}


def test_empty_month_fails_unless_allowed(source):
    backup = FakeBucket()
    with pytest.raises(am.ArchiveError) as exc:
        run(source, backup, month="2026-07")
    assert exc.value.exit_code == 1

    assert run(source, backup, month="2026-07", allow_empty=True) == "empty"
    assert backup.objects == {}


@pytest.mark.parametrize("month", ["2026-12", "2027-01"])
def test_unfinished_month_is_refused(source, month):
    with pytest.raises(am.ArchiveError) as exc:
        run(source, FakeBucket(), month=month)
    assert exc.value.exit_code == 1


@pytest.mark.parametrize("month", ["2026-13", "2026-1", "202611", "2026-11-01"])
def test_bad_month_is_refused(month):
    with pytest.raises(am.ArchiveError):
        am.parse_month(month)


def test_dry_run_writes_locally_and_leaves_the_backup_bucket_alone(source, tmp_path):
    assert run(source, None, local_out=str(tmp_path)) == "archived"

    table = pq.read_table(tmp_path / "2026-11.parquet")
    manifest = json.loads((tmp_path / "2026-11.manifest.json").read_text())
    assert table.num_rows == 10 == manifest["object_count"]


def test_restore_round_trip(source, tmp_path):
    import restore_month

    run(source, None, local_out=str(tmp_path / "archive"))
    archive = str(tmp_path / "archive" / "2026-11.parquet")
    out = tmp_path / "restored"

    assert restore_month.restore(archive, str(out)) == (10, 0)
    for name, stored in source.objects.items():
        if name.startswith(f"{PREFIX}/2026-11-") and not name.endswith("/"):
            assert (out / name).read_bytes() == stored["data"]
    # a second run changes nothing
    assert restore_month.restore(archive, str(out)) == (0, 10)


def test_restore_only_a_prefix_and_never_overwrites_different_content(source, tmp_path):
    import restore_month

    run(source, None, local_out=str(tmp_path / "archive"))
    archive = str(tmp_path / "archive" / "2026-11.parquet")
    out = tmp_path / "restored"

    assert restore_month.restore(archive, str(out), only=f"{PREFIX}/2026-11-01/") == (3, 0)
    (out / PREFIX / "2026-11-01" / "00_00.json").write_bytes(b"edited")
    with pytest.raises(ValueError, match="different content"):
        restore_month.restore(archive, str(out), only=f"{PREFIX}/2026-11-01/")
    assert (out / PREFIX / "2026-11-01" / "00_00.json").read_bytes() == b"edited"


def test_cli_rejects_bad_arguments_before_touching_gcs(capsys):
    assert am.main(["--month", "2026-13", "--source-bucket", "x", "--local-out", "/tmp/unused"]) == 1
    assert am.main(["--month", "2026-11"]) == 1
    assert am.main(["--month", "2026-11", "--source-bucket", "x"]) == 1
