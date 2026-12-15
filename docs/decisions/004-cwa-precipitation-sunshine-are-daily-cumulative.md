# CWA `Precipitation` and `SunShine` are daily-cumulative, not 10-min windows

## Status

Proposed

## Date

2026-05-26 (PR #11)

## Context

The weekly `dbt-weekly-build` Cloud Run Job started failing with three `dbt_utils.accepted_range` test errors:

- `precipitation ∈ [0, 200] mm` — 18,497 rows out of range
- `sunshine_duration_10min ∈ [0, 24] h` — 2,693 rows out of range
- `uv_index ∈ [0, 20]` — 12 rows out of range

The thresholds were chosen on the assumption — encoded across the staging macro, the marts column descriptions, and the `_models.yml` test rationales — that O-A0003-001's `Precipitation` and `SunShine` fields report **the amount observed within the past 10-minute bucket** (10-min window). At those volumes 18k rows beyond 200 mm / 10 min is physically impossible (10-min world record ~38 mm; the values we see extend to 660+ mm), so the assumption had to be wrong.

The actual semantics are different. Per the CWA O-A0003-001 spec, the relevant JSON paths are:

```
//Station/WeatherElement/Now/Precipitation       — 當日累計降水量 (mm)
//Station/WeatherElement/Now/SunshineDuration    — 當日累計日照時數 (hour)
```

These are **cumulative since local (Asia/Taipei) midnight**. They reset at 00:00 Asia/Taipei, monotonically increase across the day, and the value snapshotted at any 10-min observation is the running daily total at that moment — not the increment within that bucket.

### Reconciliation evidence

Station `72S590` (賓朗果園, 農業雨量站), Asia/Taipei date 2025-09-24:

| Source | Trajectory | Daily total |
|---|---|---|
| BigQuery `fct_measurements_10min.precipitation`, ordered by `measure_at` | 175.5 at 00:00 UTC (= 08:00 Taipei) → monotone ↑ → 343.0 at 16:00 UTC (= 24:00 Taipei) → 0.0 at 16:10 UTC (= 00:10 Taipei next day) | 343.0 mm |
| CWA web-portal hourly CSV for the same station/day, `Precp` column summed across 24 hours | 27.0 + 25.5 + ... + 0.0 | **343.0 mm** |

The two datasets reconcile **exactly to the 0.1 mm**. The intra-day BigQuery trajectory is the running cumulative; the post-midnight drop to 0.0 is the next Taipei day starting from zero. The same pattern holds for `SunShine` (CSV hourly sunshine sums to BigQuery daily cumulative endpoint).

CWA's `RainfallElement/Past10Min/Precipitation` field — which *would* be a true 10-min window — exists in `O-A0002` (自動雨量站), but is not in `O-A0003-001`. The crawler ([`weather-crawler/weather_crawler/api.py`](../../weather-crawler/weather_crawler/api.py)) only consumes `O-A0003-001`, so 10-min window values are not available from the source. They have to be **derived**.

### Reset boundary: Taipei 00:00 carries previous day's leftover

A second empirical observation during PR #11's verification, confirmed by reading the GCS raw JSONs directly: CWA's cumulative reset does NOT happen at Taipei 00:00 sharp. It happens between 00:00 and 00:10. The 00:00 sample STILL carries the previous Taipei day's daily total verbatim; the reset is visible in the 00:10 sample.

Station `467571` (新竹) across the 04-26 → 04-27 Taipei boundary (verified from GCS files `2026-04-26/15_53.json` and onward):

| Taipei timestamp | UTC | sunshine cumulative |
|---|---|---|
| 04-26 23:50 | 04-26 15:50 | 13.0 (end of Taipei 04-26) |
| **04-27 00:00** | **04-26 16:00** | **13.0 (CWA leftover, NOT reset yet)** |
| 04-27 00:10 | 04-26 16:10 | 0.0 (reset done) |

The Taipei 04-27 partition's first row therefore has a cumulative value belonging semantically to Taipei 04-26. Without a correction, the downstream LAG-diff window derivation would either return NULL (lose information) or attribute the carryover to a 10-min window (producing 12h+ sunshine values, which is the exact symptom that originally failed the weekly job's `accepted_range` tests).

### Source verification (no duplicates, native CWA values)

To rule out duplicate-row / dedup bugs in the load pipeline, PR #11 verified directly against the GCS source for `467571` on `2026-04-26`:

- 144 / 144 GCS JSON files present for the Taipei-day window (file names are UTC-based; one file per 10-min cadence) — no missing crawler runs
- Each file has 362 stations and station `467571` appears exactly once per file — no in-file duplicates
- The 2 records missing from bronze for Taipei `03:40` and `04:10` are CWA-side gaps (CWA's API responses for those snapshots simply did not include the corresponding `ObsTime` values); both are nighttime so cumulative was 0 — they do not affect any daily endpoint
- The boundary value of 13.0 is **CWA's literal API value** at Taipei 04-26 23:40 onward (verified by reading `15_53.json`); the bronze pipeline transports it faithfully

This rules out the bronze-load layer; the discrepancies discussed below are upstream of where this project's pipeline begins.

### Known caveat: O-A0003-001 vs CODiS daily totals

CWA publishes the same observations through (at least) two products:

- The **O-A0003-001 Open Data API** — what this crawler consumes; 10-min snapshots with the cumulative columns described above
- The **CODiS web portal hourly CSV** — post-processed hourly aggregates available for download from <https://codis.cwa.gov.tw/>

For station `467571` on Taipei 2026-04-26 the two products disagree on the daily endpoint:

| Source | Daily sunshine total |
|---|---|
| BQ `sunshine_duration_daily_cumulative` at Taipei 23:50 (from O-A0003-001) | 13.0 h |
| CODiS hourly CSV, `SunShine` column summed across hours 01-24 | 11.8 h |

Same direction (API > CODiS) and similar magnitude (~1-2 h/day for sunshine, ~1-2 mm/day for precipitation in spot checks) appears consistently. CODiS caps hourly `SunShine` at 1.0 h/h whereas the O-A0003-001 minute-level cumulative does not; CWA's internal post-processing produces the difference.

This is a CWA-internal inconsistency we cannot resolve from outside. We pin O-A0003-001 as the project's data contract and disclose the discrepancy:

- This ADR documents it (you are reading the disclosure)
- The marts column descriptions in [`_models.yml`](../../weather_data_dbt/models/marts/_models.yml) link back here
- Any future open-data release MUST surface this caveat in the data card / README so consumers comparing this dataset against CODiS CSVs are not confused

### CODiS reconciliation (2026-12-06): the caveat above does not generalise

> How the CODiS daily reports are loaded, and what their special values (`-9.8`, `-9999.5`, `-99.5`) mean, is in [ADR-005](005-codis-daily-reports-keep-source-values.md) (2026-12-15).

The caveat above rests on one station-day. A wider comparison shows it is
an exception, not the rule: **the API's daily totals agree with CODiS.**

Method: all 31 manned stations that CODiS serves, five months
(2025-09, 2025-11, 2026-01, 2026-04, 2026-11; 4,681 station-days), CODiS
monthly report (one value per station per day) against three numbers
from `fct_measurements_10min` for the same Asia/Taipei day:

- **API end of day**: the raw cumulative carried by the next day's 00:00
  sample, i.e. CWA's own total for the day;
- **model cumulative**: `max(*_daily_cumulative)` within the day (the
  00:00 sample is forced to 0, so the last ten minutes are not counted);
- **rollup**: the sum of `*_10min_window`, which is what the daily,
  weekly and monthly facts report.

Totals as a share of the CODiS total. Each row uses only station-days
where all three numbers and the CODiS value exist, so the columns are
comparable:

| Month | Observation times per day | Rain: station-days | Rain: API end of day | Rain: model cumulative | Rain: rollup | Sunshine: station-days | Sunshine: API end of day | Sunshine: model cumulative | Sunshine: rollup |
|---|---|---|---|---|---|---|---|---|---|
| 2025-09 | 143.2 | 804 | 99.8% | 99.3% | 96.7% | 913 | 99.3% | 99.3% | 98.2% |
| 2025-11 | 143.7 | 766 | 100.0% | 99.5% | 97.7% | 929 | 99.6% | 99.6% | 99.1% |
| 2026-01 | 143.7 | 784 | 100.1% | 99.6% | 95.0% | 959 | 99.4% | 99.7% | 98.7% |
| 2026-04 | 140.6 | 795 | 100.0% | 99.3% | 92.6% | 899 | 99.7% | 99.7% | 94.3% |
| 2026-11 | 125.1 | 464 | 100.0% | 99.0% | 76.9% | 588 | 99.3% | 99.3% | 83.5% |

2026-11 has fewer comparable station-days because the next day's 00:00
sample was often one of the observations the crawler missed. Over every
2026-11 station-day that has a CODiS value (754 for rain, 930 for
sunshine) the rollup recovers 69.8% of rain and 76.6% of sunshine, and
the model cumulative 98.1% of rain.

Excluded: 701 station-days where CODiS reports a trace of rain (code
-9.8) rather than an amount. On 3 of them this dataset's cumulative
shows more than 0.5 mm.

What this shows:

- **Rain.** The API's end-of-day total is within 0.5 mm of CODiS on 98.9%
  to 100% of station-days. There is no systematic 1-2 mm/day excess.
- **Sunshine.** The API total is 0.3% to 0.7% *below* CODiS overall, and
  within 0.1 h on 91% to 95% of station-days. Days where the API exceeds
  CODiS by an hour or more: 3 of 4,288, all at station `467571` in
  2026-04 (04-21, 04-26, 04-27). The 13.0 h vs 11.8 h example above is
  real, but it is specific to that station in that month. (The opposite,
  API an hour or more below CODiS, occurs on 5 station-days.)
- **The rollup is what falls short, for two reasons, both on our side.**
  A window value is NULL when the previous observation is missing, is a
  sentinel, or breaks monotonicity, and at the first observation of the
  day. Splitting station-days by whether all 144 observations are there:

  | Month | Rain rollup, complete days | Rain rollup, incomplete days | Sunshine rollup, complete days | Sunshine rollup, incomplete days |
  |---|---|---|---|---|
  | 2025-09 | 97.2% | 95.8% | 98.6% | 97.8% |
  | 2025-11 | 98.5% | 95.7% | 99.2% | 98.8% |
  | 2026-01 | 95.0% | 94.8% | 99.0% | 97.2% |
  | 2026-04 | 97.7% | 85.7% | 99.6% | 92.2% |
  | 2026-11 | no complete days | 69.8% | no complete days | 76.6% |

  So the model's own NULL rules cost 1.5% to 5% of rain even when no
  observation is missing, and missed observations cost far more: 14% of
  rain on incomplete days in 2026-04 and 30% in 2026-11. The cumulative
  column is not affected in the same way, because one surviving late
  observation carries the whole day's total.
- Daily mean temperature agrees with CODiS to within 0.1 °C (standard
  deviation), which confirms the two sides are aligned on the same days.

Consequences:

- Do not describe O-A0003-001 as running higher than CODiS. For daily
  totals the two agree. The same claim was repeated in a comment in
  `stg_observations.sql` and in a mart column description; both were
  corrected on 2026-12-06.
- For daily and coarser rain or sunshine totals, the cumulative column is
  the more accurate source. The window-sum rollup understates: by a few
  percent in months with near-complete data, by a quarter to a third in
  2026-11. Other months with many missed observations were not measured.
  Decided on 2026-12-06: the daily, weekly and monthly facts now use the
  cumulative. See "Amendment (2026-12-06)" below.
- The "00:00 carries the previous day's total" rule holds almost always
  but not always (e.g. `467420` on 2026-01-05: 9.9 h at 23:50, 0.4 h at
  the next 00:00).
- Source: the comparison data came from the CODiS website's own data
  endpoint (about 170 requests), not from a documented API. Its terms of
  use were not reviewed.

### Downstream impact

The mis-modeling has propagated to two places that matter:

1. **`_models.yml` accepted_range tests.** Testing the cumulative value against a 10-min threshold produces noisy `severity: error` failures on every typhoon day. This is the immediate alert source.
2. **The rollup facts** (`fct_measurements_hourly` / `daily` / `weekly` / `monthly`) `SUM` the cumulative column when computing per-bucket precipitation. Summing a running daily total across 10-min snapshots produces nonsense — the rollup `precipitation` numbers are systematically wrong, by a factor that grows quadratically through each day. This is silent and worse than the alert.

## Decision

Treat `Precipitation` and `SunShine` from O-A0003-001 as **daily-cumulative** in staging, and **derive** true 10-min window values via LAG-diff within each Asia/Taipei day. Expose both as dual columns per [ADR-002](002-dual-column-raw-cleaned-staging.md):

```
precipitation_daily_cumulative_raw         STRING    raw CWA value (rename of precipitation_raw)
precipitation_daily_cumulative             FLOAT64   cleaned cumulative (rename of precipitation)
precipitation_10min_window                 FLOAT64   derived: current - previous within Taipei day

sunshine_duration_daily_cumulative_raw     STRING
sunshine_duration_daily_cumulative         FLOAT64
sunshine_duration_10min_window             FLOAT64   derived
```

Derivation rules:

- **Strict 00:00 reset enforcement (new in PR #11).** In an `enforced_reset` staging CTE, at Taipei 00:00 sharp (UTC equivalent: H=0, M=0 in `Asia/Taipei` timezone) the **cleaned** cumulative column is overridden to `0.0` when non-null. The `*_raw` column is NOT touched and continues to carry CWA's literal value (e.g. 13.0 for `467571` 04-27). This enforces the project's contract that "Taipei 00:00 IS the daily reset point" against CWA's actual behavior of resetting between 00:00 and 00:10. Same dual-column principle as sentinel translation (per ADR-001 / ADR-002): bronze + `*_raw` mirror CWA, `*_cleaned` reflects our consumption model.
- **Window**: `PARTITION BY station_id, DATE(measure_at, 'Asia/Taipei') ORDER BY measure_at`.
- **Plain `LAG`** (NOT `IGNORE NULLS`, which BigQuery does not support on `LAG` anyway): if the previous physical row's cleaned cumulative is NULL (sentinel) or the current row's is NULL, the derived window is NULL. We sacrifice the "preserve total across sentinel gaps" property for per-bucket correctness — bridging a gap would attribute multiple buckets' worth of increment to one bucket and produce physically-impossible values.
- **Timestamp-gap guard**: if `TIMESTAMP_DIFF(measure_at, _prev_measure_at, MINUTE) > 15`, the derived window is NULL. A station that went offline for hours and came back with a fresh cumulative reading cannot have its multi-hour increment attributed to a single 10-min bucket.
- **First observation of each Taipei day (no LAG row in partition) → NULL.** Even with the strict-reset override providing a clean `0.0` at 00:00, we still do not know the cumulative at 23:59:59 of the previous Taipei day (which lives in the prior partition and we explicitly do not read across partition boundaries to keep the LAG-diff a daily-local computation). One observation per station per day forgone — 0.7% of the per-station daily samples; acceptable trade for the partition-isolation property.
- **Monotonicity violation** (`current < previous`, e.g. a rare CWA mid-day correction) → derived value = NULL. With strict 00:00 reset enforced upstream, this branch should not fire at the 00:10 boundary in normal operation; if it ever does fire it indicates a real upstream anomaly worth flagging via `accepted_range` rather than smoothing over.
- **Rebound after a violation** (`previous < the one before it`) → derived value = NULL. Found when the fix was first built against full bronze (2026-12-05): a transient dip such as `3.4 → 1.5 → 3.7` (station `467420`, 2025-09-08) has its dip row NULLed by the rule above, but the recovery row then diffs against the bad `1.5` and reports 2.2 h of sunshine in ten minutes. The row immediately after a monotonicity violation therefore has no trustworthy baseline and is NULLed too. For a genuine downward correction this costs one extra bucket.
- **Sunshine-only sentinel `-10`.** Manned stations occasionally report `SunshineDuration = -10.0` in runs of consecutive snapshots (2,914 bronze rows across 5 stations as of 2026-05). It is not in the CWA spec, but a negative duration cannot be a measurement, so staging translates it to NULL (`cwa_string_to_float(..., extra_null_numeric=[-10])`) and `sentinel_translation_invariant` lists it. Left untranslated, the first valid row after such a run produced a +10 h window.

The bronze layer **does not change**. The bronze column is still named `precipitation` (because it mirrors the CWA payload field name, per [ADR-001](001-string-typed-bronze-sentinels.md)); the rename happens only at the staging boundary where semantic naming starts to matter for downstream consumers.

Tests in `_models.yml` are rebased onto the derived columns:

- `precipitation_10min_window ∈ [0, 200] mm` — `severity: error`. The original 200 mm 10-min threshold is *now* the right one for this column.
- `precipitation_daily_cumulative ∈ [0, 2500] mm` — `severity: warn`. Taiwan typhoon daily station record is ~1825 mm (Morakot 2009 at 阿里山); 2500 leaves enough headroom for a climate-shifted future where the historical record gets exceeded without re-tuning the alert.
- `sunshine_duration_10min_window ∈ [0, 1.5] h` — `severity: error`. Physical max is 1.0 h per hour; 1.5 catches scale-of-10 bugs without false-alarming on a slightly-late tick.
- `sunshine_duration_daily_cumulative ∈ [0, 14] h` — `severity: warn`. Solstice physical max in Taiwan ~14 h.

Rollup facts switch from `SUM(precipitation_daily_cumulative)` to `SUM(precipitation_10min_window)` — the only correct way to total precipitation across a bucket. `SUM(sunshine_duration_10min_window)` likewise.

> Superseded for the daily, weekly and monthly facts by the "Amendment (2026-12-06)" below. Summing the cumulative is still wrong; summing the windows turned out to lose too much. The hourly fact followed on 2026-12-07 (third amendment).

## Alternatives considered

- **Widen the test thresholds, leave the column as-is.** Smallest diff. Stops the alert. Does not fix the silent rollup bug — `SUM(cumulative)` is still wrong regardless of the test threshold. Rejected: the alert is the symptom, the SUM is the disease.

- **Crawl O-A0002 separately and join in `Past10Min/Precipitation`.** Gets the "correct" 10-min value from CWA directly without derivation, for the subset of stations O-A0002 covers (自動雨量站 only). Even with O-A0002 in hand, the manned and automatic CWA weather stations in O-A0003 would still need the LAG-diff derivation — so this only saves work for a subset of stations while adding a second source feed, a second parsing path, and overlap-reconciliation logic for stations that appear in both. Rejected: out of scope for the current build, and the derivation is unavoidable for the O-A0003-only stations anyway. If O-A0002 ingestion becomes desirable later for an independent reason (e.g. 自動雨量站 stations that aren't in O-A0003, or a need for sub-10-min cadence), revisit then.

- **Rename in bronze too.** Bronze column becomes `precipitation_daily_cumulative` literally. Matches semantics end-to-end. Rejected: [ADR-001](001-string-typed-bronze-sentinels.md) commits bronze to being a faithful CWA payload mirror; renaming the column there breaks that invariant for a single field's convenience. Semantic naming belongs at the staging boundary.

- **Compute the 10-min window only at the consumer.** Hand consumers the cumulative and let ML pipelines compute their own LAG-diff. Pushes the logic — and the responsibility for getting Asia/Taipei date partitioning and `IGNORE NULLS` and the monotonicity-violation handling right — onto every downstream user. Rejected: this is exactly the "translate sentinels at every consumer" anti-pattern [ADR-001](001-string-typed-bronze-sentinels.md) and [ADR-002](002-dual-column-raw-cleaned-staging.md) rejected.

- **Drop the cumulative columns from `fct_measurements_10min`, expose only the derived 10-min value.** Smallest schema. Rejected: violates [ADR-002](002-dual-column-raw-cleaned-staging.md) dual-column principle. The cumulative value is non-derivable from the 10-min value alone (mid-day NULL gaps lose information), so discarding it means governance/debug cannot answer "what was the running total at this snapshot?" without re-querying bronze. Keep both.

## Consequences

- **Easier:** `accepted_range` tests test what they claim to test (10-min values against 10-min thresholds); rollup `precipitation` and sunshine totals are correct; downstream ML pipelines that want per-bucket precipitation get a single, clearly-named column; the dual-column pattern lets governance reconstruct the cumulative trajectory from `fct_measurements_10min` alone without re-querying bronze.

- **Harder:** staging gains a window function and a CTE around it; the `_10min` fact widens by two columns; consumers reading the old `precipitation` / `sunshine_duration_10min` columns must update to the renamed/derived columns (the rename is breaking on purpose — leaving the old name behind silently changing semantics would be worse).

- **Watch out for:**
  - **Incremental MERGE windows must cover at least one Taipei day** so LAG within partition has its previous row. The current `measurements_lookback_days = 5` is comfortably enough; if it ever drops below 1 the derivation at the partition boundary breaks.
  - **Asia/Taipei date partitioning is mandatory.** Using UTC date instead would put the reset at 08:00 Taipei (the wrong moment) and corrupt the entire derivation. Reviewers should check the `DATE(measure_at, 'Asia/Taipei')` is present and explicit.
  - **Backfill behavior on `--full-refresh`.** Because the derivation needs the full partition to compute, a full-refresh recomputes correctly from bronze without any extra state. No `_state` table needed. But a *partial* refresh (e.g. selecting just the last 6 hours) will produce a NULL at the first row of that partial window because LAG has nothing to look back at — this is fine for re-running the full incremental window, surprising for ad-hoc partial selects. Documented at the model level rather than worked around.
  - **A new field with similar semantics** (e.g. CWA adds a new "cumulative" weather element in a future spec revision) needs the same LAG treatment, not just a column-list change. The `sentinel_translation_invariant` test catches sentinel-mapping mistakes but not semantics-mapping mistakes; reviewers of CWA-spec-driven changes need to ask "is this a window value or a running total?" explicitly.
  - **Rollup precipitation totals are approximate, and mostly low.** Every NULL window (00:00 row, sentinel neighbours, > 15 min gaps, violations) drops that bucket's increment from `SUM`. Measured on full bronze (2024-08-31 → 2026-05-26, dev build of 2026-12-05): summed windows recover 838,349 mm of the 939,962 mm implied by end-of-day cumulatives (89%); 14,784 of 51,741 rainy station-days under-count. Consumers needing an exact daily total should take `MAX(precipitation_daily_cumulative)` over the Taipei day from `fct_measurements_10min`; `precipitation_obs_count` on the rollups shows how many buckets contributed. Switching the daily rollup itself to the cumulative endpoint is a candidate follow-up. The reverse also occurs on 57 station-days (+297 mm in total): the cumulative drops mid-day and then climbs steadily again (e.g. `CAF030`, 2026-04-04: `48.0 → 1.0 → 15.0 → 31.0 → 41.0 → 50.5`), which looks like a gauge counter restart rather than a glitch. The windows after the drop are kept, so the summed windows exceed the end-of-day cumulative there; which of the two is closer to the true daily total is not determinable from this feed.

## Amendment (2026-12-06): daily, weekly and monthly totals use the cumulative

`precipitation_sum` and `sunshine_duration_sum` in `fct_measurements_daily`,
`fct_measurements_weekly` and `fct_measurements_monthly` no longer sum the
10-min window column. They come from a new model,
`int_measurements__daily_totals`, one row per station and Asia/Taipei day:

```
total(D) = greatest(
    max(*_daily_cumulative) over the observations of D,
    the value CWA reported at 00:00 of D+1
)                     -- whichever exists when the other is NULL
```

The 00:00 value is CWA's own end-of-day total. Staging forces the cleaned
cumulative to 0 on that row, so it now also keeps the value it replaced, in
`precipitation_previous_day_total` / `sunshine_duration_previous_day_total`
(NULL on every other row; not exposed in `fct_measurements_10min`). Weekly
and monthly sum the daily totals. Column names are unchanged.
`precipitation_max` and the `*_obs_count` columns still describe the window
column. `fct_measurements_hourly` was unchanged at this point; see the
third amendment.

Why: the window sum loses every interval that follows a missing or sentinel
observation, and the loss is concentrated on wet days with missed crawls.
Over the full table (204,181 station-days, 2024-08-31 to 2026-12-06):

| | Window sum (before) | Daily total (after) |
|---|---|---|
| Rain | 876,549 mm | 998,721 mm |
| Sunshine | 93,494 h | 100,445 h |

By month the window sum was 60% to 98% of the new rain total. The worst
are 2025-08 (60.3%), 2025-06 (60.4%), 2026-12 (61.2%, six days so far),
2026-10 (63.5%, data from the 15th), 2024-08 (74.7%, one day) and 2026-11
(76.6%). Example: station `467441`, 2025-06-13, 55 of 144 observations, the
first at 14:20 already reading 186.0 mm. Window sum 4.0 mm; cumulative
191.0 mm; CODiS 191.0 mm.

Checked against CODiS daily values for the 31 manned stations in the two
worst months (same method as the reconciliation above, station-days where
all values exist):

| Month | Rain station-days | New total | Window sum | Within 0.5 mm of CODiS | Sunshine: new total | Sunshine: window sum |
|---|---|---|---|---|---|---|
| 2025-06 | 519 | 96.9% | 53.0% | 98.8% | 99.5% | 92.2% |
| 2025-08 | 846 | 100.0% | 67.8% | 100.0% | 99.2% | 96.3% |

The other 344 stations and the remaining months were not compared with
CODiS.

Limits that remain:

- **Lower bound when the end of the day is missing.** If the late
  observations of D and the 00:00 sample of D+1 are all absent, the total
  is the cumulative at the last observation we have. This is the whole of
  the 2025-06 shortfall above: on 2025-06-11 only 29 observations exist,
  none late in the day (`467540`: 7.0 mm against CODiS 50.5 mm). The facts
  do not flag such days yet; `observation_count` is the only hint.
- **No usable 00:00 value: last ten minutes not counted.** 23,263
  station-days (11%, counted in the built model) fall back to the day
  maximum.
- **Suspect cumulative values are taken at face value.** (Counts from an
  ad-hoc query on the 10-minute fact before the change.) 96 station-days
  have a day maximum more than 0.5 mm above the day's last reading (1,885
  mm, 0.19% of the total; most are early resets, a few look like bad
  values, e.g. `72M360` on 2025-07-28), and on 25 station-days the 00:00
  value exceeds the day maximum by more than 10 mm (369 mm; `C2H9J0` on
  2026-04-04 jumps from 2.0 to 74.0).
- **Mid-day counter restarts.** Where the cumulative drops and climbs
  again, the maximum misses what fell before the drop (see the note on
  `CAF030` above). The window sum handled those days better.
- **Midnight attribution.** When CWA has already reset by 00:00, rain in
  the ten minutes around midnight can land on the previous day.

Operational note: `int_measurements__cleaned` is incremental with
`append_new_columns`, so the two new columns are NULL on existing rows
until that table is fully refreshed, and the daily fact only rewrites the
last 10 days. Deploying this change needs one `dbt build --full-refresh`.
The singular test `previous_day_total_populated` fails until that is done.

## Amendment (2026-12-06, second): lineage of the daily totals, and the -990 code

The daily totals above are only as good as the end of the day we captured,
and nothing in the facts said so. Added, per measure because rain and
sunshine have their own sentinels and gaps:

| Table | Columns |
|---|---|
| `fct_measurements_daily` | `measure_date` (DATE); for each of precipitation and sunshine_duration: `*_total_basis` (`api_end_of_day` / `api_day_max`), `*_last_valid_at`, `*_total_is_lower_bound` |
| `fct_measurements_weekly`, `_monthly` | `days_observed`, `precipitation_days_lower_bound`, `sunshine_days_lower_bound` |
| `fct_measurements_10min` | `precipitation_status` |

A total is flagged as a lower bound when it came from the day maximum, the
measure was not observed at 00:00 of the next day, and its last observation
is before 23:50 Asia/Taipei. The numbers themselves are not changed or
blanked: a lower bound is still information.

The basis values carry an `api_` prefix on purpose. These columns describe
the total derived from O-A0003-001 only. If daily values from another source
(CODiS) are added later, they go in columns of their own, joined in
`int_measurements__daily_totals` on station and Taipei date, with their own
basis value; nothing here is overwritten. The flagged rows are the ones such
a source is most needed for.

Full table, 204,181 station-days, rain (dev build of 2026-12-06; it
includes 355 flagged rows for the current day, which change once the next
day's 00:00 sample is loaded):

| Basis | Lower bound | Station-days |
|---|---|---|
| `api_end_of_day` | no | 180,817 |
| `api_day_max` | no | 13,379 |
| `api_day_max` | yes | 3,417 |
| no total | | 6,568 |

Of the 3,417 flagged rows, 2,079 fall on seven dates when every station
lost the end of the day (2024-10-10, 2025-03-25, 2025-05-30, 2025-06-11,
2026-03-06, 2026-06-01, and the current day). In 2,094 the station stopped
reporting before 23:50; in 1,323 the station kept reporting but the rain
reading was a missing code. 884 have a non-zero total.

Checked against CODiS daily rain for the 31 manned stations (7 months):

| | Station-days | Total as share of CODiS | Within 0.5 mm |
|---|---|---|---|
| `api_end_of_day` | 4,904 | 100.0% | 99.7% |
| `api_day_max`, not flagged | 400 | 98.7% | 99.8% |
| Flagged lower bound | 39 | 55.4% | 79.5% |

Limits of the flag: it is only checked against CODiS for manned stations.
Seven unflagged `api_end_of_day` days are still more than 0.5 mm short of
CODiS (largest 24.5 mm, `466881` on 2025-09-04). A day whose 00:00 value had
already been reset and whose late observations are missing is not flagged
(3 station-days).

### -990 in the precipitation field

`Now.Precipitation` carries `-990` / `-990.0` on 336,045 rows, all but 132
of them at the 31 manned stations (11.6% of their rows). It is a literal
value in the API payload. The CWA data standard (V1.05, 2025-07-17) lists
only `X`, `T`, `-99` and `-98` for this field; `-990` is not in it, and the
documented trace code `T` does not occur once in this dataset.

Observed behaviour (full table): the row before a `-990` is never a
positive value; it is `0`, `-990`, or a missing code (468 cases). The row after is `-990`, a small
positive value (2,537 of 3,026 are 0.5 mm or less), rarely `0`. No day has
a positive value followed later by `-990`, and no day with a non-zero total
has `-990` at the next 00:00. Against CODiS daily values for
the manned stations, days with `-990` and no measured rain are recorded as
trace on 834, as 0 on 465 and as a positive amount on 26 (36.1 mm in all,
mostly days with missed observations). So it behaves like "no measurable
rain so far today", close to but not the same as CODiS's trace flag.

Decision: the meaning is inferred, not documented, so the cleaned value
stays NULL (ADR-002: cleaned columns apply documented rules) and the code is
not labelled "trace". `precipitation_status` records what kind of value was
sent (`measured`, `code_990`, `trace`, `no_rain_6h`, `missing`,
`malfunction`, `unknown`), named after the code. The lower-bound flag goes
by status, so a station reporting `-990` until midnight counts as observed;
without that, about 3,000 manned station-days with a correct total would be
flagged. The totals never use `-990` as a number, and a day consisting only
of `-990` and missing readings has no total.

Costs accepted: 3,026 rain-onset windows stay NULL (a small low bias in the
hourly sums), and consumers who want 0 for these rows must apply it
themselves from the status. If CWA documents the code, map it in
`cwa_string_to_float`, record it here, and re-issue any shared extract as a
new version.

Operational note: `int_measurements__cleaned`, `fct_measurements_10min` and
`fct_measurements_daily` are incremental, so this again needs one
`dbt build --full-refresh`. Until then the test
`precipitation_status_populated` fails and `dbt build` skips everything
downstream of `int_measurements__cleaned`, the 10-minute fact included
(exercised in dev: 1 error, 77 skipped).

## Amendment (2026-12-07): hourly totals use the cumulative

`fct_measurements_hourly.precipitation_sum` and `sunshine_duration_sum` no
longer sum the 10-minute windows. They come from a new model,
`int_measurements__hourly_totals`. No rollup sums the windows any more, and
the `measurement_aggregates` macro no longer emits a total.

Rule, per station and Taipei day:

    amount(H) = running maximum of the cumulative through H
                - running maximum before H        (0 for the first hour)
                + carry                            (hour of the 00:00 sample only)

- The bucket for H holds the samples H:00 to H:50, so the amount covers
  (H-1):50 to H:50, as the window sum did. It is ten minutes off a clock
  hour and off CODiS, whose hour labelled H+1 covers H:00 to (H+1):00.
- The running maximum is used because the cleaned cumulative occasionally
  drops within a day. Amounts are never negative and a day's amounts add up
  to the day maximum.
- The carry is the previous day's last ten minutes: the 00:00 value minus
  the previous day's maximum, read from `int_measurements__daily_totals`.
  It goes to the hour holding the 00:00 sample, which is in the next Taipei
  day. So per day the hourly amounts are not the daily total:

      sum(hours of D) = total(D) - carry out of D + carry into D

  Over a station's history they are equal.
- An hour with only `-990` or missing readings has a NULL amount.

New columns `precipitation_sum_spans_gap` and
`sunshine_duration_sum_spans_gap`: true when the amount covers more than 60
minutes because earlier readings were missing. The rain is real; its timing
is not. Readings count by `precipitation_status` (`-990` counts), as for the
daily lower-bound flag.

Measured on the full history (dev target, 2026-12-07):

| | Window sum (before) | From cumulative |
|---|---|---|
| Rain, all hours | 876,554 mm | 998,727 mm |
| Sunshine, all hours | 93,498 h | 100,449 h |

- Equal to the daily fact for all 375 stations, rain and sunshine. The
  per-day identity above holds on all 204,544 station-days. 8,618
  station-days differ from the daily total because of the carry, 236 of them
  by more than 5 mm (the previous day's late observations were missed, so the
  carry is large).
- 61,985 rain hours are flagged (1.3% of hours with an amount), holding
  58,556 mm (5.9% of the rain). Sunshine: 5,255 hours, 2,235 h.
- `467441` on 2025-06-13: 186.5 mm lands in the 14:00 hour, flagged; the
  station had no valid reading from midnight until then.
- Against CODiS hourly rain on four complete wet station-days (`466910` and
  `466930` 2025-10-21, `467540` 2025-07-10, `466940` 2024-10-03; 24 hours
  each, none flagged): day sums within 0.6% of CODiS (window sum: 0.6 to
  2.0% low). Single hours differ by up to 13 mm in both versions, which is
  the ten-minute offset in heavy rain.

Not checked: flagged hours against CODiS; sunshine against CODiS hourly.

Deploying needs `--full-refresh`: the hourly fact is incremental, and rows
outside the lookback would keep the window sums under the same column names.
The test `hourly_totals_from_cumulative` fails until then.

## References

- Reconciliation evidence: BigQuery query result for station `72S590` on 2025-09-24 (captured in PR description) vs. CWA web-portal hourly CSV (`72S590-2025-09-24.csv`)
- CWA O-A0003-001 spec: `//Station/WeatherElement/Now/Precipitation` (daily cumulative), `//Station/WeatherElement/Now/SunshineDuration` (daily cumulative)
- Crawler source: [`weather-crawler/weather_crawler/api.py`](../../weather-crawler/weather_crawler/api.py) (consumes `O-A0003-001` only)
- Staging derivation lands in: [`weather_data_dbt/models/staging/stg_observations.sql`](../../weather_data_dbt/models/staging/stg_observations.sql)
- Test rebase lands in: [`weather_data_dbt/models/marts/_models.yml`](../../weather_data_dbt/models/marts/_models.yml)
- Rollup fix lands in: [`weather_data_dbt/models/marts/measurements/`](../../weather_data_dbt/models/marts/measurements/) (hourly / daily / weekly / monthly)
- Bronze stays a faithful CWA mirror per: [ADR-001](001-string-typed-bronze-sentinels.md)
- Dual-column pattern at staging per: [ADR-002](002-dual-column-raw-cleaned-staging.md)
- Marts contract enforcement (related, not blocked by): [ADR-003](003-enforce-dbt-contracts-on-marts.md)
