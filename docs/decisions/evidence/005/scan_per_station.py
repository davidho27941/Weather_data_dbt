"""Second pass: per-station share of special values, value x flag presence."""
import collections, glob, json, os, sys
root = sys.argv[1]
F = [("Precipitation","Accumulation"),("PrecipitationDuration","Total"),("SunshineDuration","Total")]
per = collections.defaultdict(lambda: collections.Counter())  # (field, station, stn_type) -> kind counts
xt = collections.Counter()  # (field, stn_type, value kind, flag kind)
grp_absent = collections.Counter()
valid_flag = collections.Counter()
def vk(g, key):
    if g is None: return "group_absent"
    if key not in g: return "key_absent"
    v = g[key]
    if v is None: return "json_null"
    if v < 0: return str(v)
    return "valid"
def fk(g, key):
    if g is None or (key+"f") not in g: return "f_absent"
    f = g[key+"f"]
    if f is None: return "f_null"
    return "f0" if f == 0 else "f>0"
for path in sorted(glob.glob(os.path.join(root, "*", "*.json"))):
    doc = json.load(open(path)); r = doc["response"]
    r = json.loads(r) if isinstance(r, str) else r
    st = doc["stn_type"]; sid = doc["station_id"]
    for row in r["data"][0]["dts"]:
        for grp, key in F:
            name = grp + "." + key
            g = row.get(grp) if grp in row else None
            if grp not in row: grp_absent[(name, st)] += 1
            a = vk(g, key); b = fk(g, key)
            per[(name, sid, st)][a] += 1
            xt[(name, st, a, b)] += 1
print("group absent", dict(grp_absent))
print("\nvalue kind x flag kind")
for k, v in sorted(xt.items()): print(" ", k, v)
print("\nper-station share of days that are a negative code")
for name in ("SunshineDuration.Total", "PrecipitationDuration.Total", "Precipitation.Accumulation"):
    code = {"SunshineDuration.Total": "-99.5", "PrecipitationDuration.Total": "-99.5", "Precipitation.Accumulation": "-9999.5"}[name]
    b = collections.Counter(); ex = collections.defaultdict(list)
    for (n, sid, st), c in per.items():
        if n != name: continue
        tot = sum(c.values()); sh = c[code] / tot
        valid = c["valid"]
        bucket = "all days" if sh == 1 else "none" if sh == 0 else ">=90%" if sh >= .9 else "10-90%" if sh >= .1 else "<10%"
        b[(st, bucket, "has valid" if valid else "no valid")] += 1
        if bucket in (">=90%", "10-90%") and len(ex[(st, bucket)]) < 4: ex[(st, bucket)].append((sid, c[code], tot, valid))
    print(name, code)
    for k, v in sorted(b.items()): print("  ", k, v)
    print("   examples", dict(ex))
