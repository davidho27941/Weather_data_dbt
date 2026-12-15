"""Scan stored CODiS monthly reports: special values and flags in rain and sunshine."""
import collections
import glob
import json
import os
import sys

root = sys.argv[1]
FIELDS = [
    ("Precipitation", "Accumulation"),
    ("PrecipitationDuration", "Total"),
    ("SunshineDuration", "Total"),
]
neg = collections.Counter()      # (field, stn_type, value) -> days
flag = collections.Counter()     # (field, stn_type, flag) -> days
flag_neg = collections.Counter()  # (field, value, flag)
missing_key = collections.Counter()
nulls = collections.Counter()
days = collections.Counter()
files = 0
bad = []
dates_bad = 0
examples = {}
for path in sorted(glob.glob(os.path.join(root, "*", "*.json"))):
    try:
        doc = json.load(open(path))
        resp = doc["response"]
        if isinstance(resp, str):
            resp = json.loads(resp)
        data = resp["data"]
    except Exception as exc:  # noqa: BLE001
        bad.append((path, repr(exc)[:80]))
        continue
    files += 1
    st = doc["stn_type"]
    month = doc["month"]
    if len(data) != 1:
        bad.append((path, f"data len {len(data)}"))
        continue
    for row in data[0]["dts"]:
        days[st] += 1
        if not row["DataDate"].startswith(month):
            dates_bad += 1
        for grp, key in FIELDS:
            name = f"{grp}.{key}"
            g = row.get(grp)
            if g is None or key not in g:
                missing_key[(name, st)] += 1
                continue
            v = g[key]
            f = g.get(key + "f")
            flag[(name, st, f)] += 1
            if v is None:
                nulls[(name, st)] += 1
            elif v < 0:
                neg[(name, st, v)] += 1
                flag_neg[(name, v, f)] += 1
                examples.setdefault((name, v), (doc["station_id"], row["DataDate"][:10]))

print("files", files, "bad", len(bad), bad[:5])
print("station-days", dict(days), "dates outside month", dates_bad)
print("\nmissing keys", dict(missing_key))
print("nulls", dict(nulls))
print("\nnegative values (field, stn_type, value) -> days")
for k, v in sorted(neg.items(), key=str):
    print(" ", k, v)
print("\nnegative value x flag")
for k, v in sorted(flag_neg.items(), key=str):
    print(" ", k, v)
print("\nexamples", examples)
print("\nflags (field, stn_type, flag) -> days")
for k, v in sorted(flag.items(), key=str):
    print(" ", k, v)
