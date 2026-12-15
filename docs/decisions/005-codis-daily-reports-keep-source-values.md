# CODiS daily reports are stored whole, and their special values are kept next to the cleaned ones

## Status

Accepted for points 1 to 7 and 9 (project owner, 2026-12-15).

Points 8 and 10, and the dependency described under "Not decided", were worked out while building and are **proposed**: they have not been confirmed by the project owner. Point 8 replaces a rule the owner had approved.

## Date

2026-12-15

## Context

CODiS (<https://codis.cwa.gov.tw/>, Central Weather Administration) publishes one daily report per station and month. The crawler stores each report as `gs://side-project-weather-data/codis_daily/<YYYY-MM>/<station_id>.json` (weather-crawler PR #23). The 2026-12-14 backfill stored 5,525 reports: 243 stations, 2024-08 to 2026-12, 161,575 station-days. Their purpose is to cross-check the daily rain and sunshine totals this project derives from the O-A0003-001 API ([ADR-004](004-cwa-precipitation-sunshine-are-daily-cumulative.md)).

A report carries about 23 element groups per day (pressure, temperature, wind, rain, sunshine, radiation, soil temperature and more). The cross-check needs three numbers: `Precipitation.Accumulation`, `PrecipitationDuration.Total` and `SunshineDuration.Total`.

Those three fields do not hold only measurements.

- **Negative numbers that are codes.** A value such as `-9.8` means "trace", not minus 9.8 mm. Summing Taipei's rain for 2026-11 without knowing this gives -39.4 mm.
- **JSON `null`.**
- **Absent keys.** `auto_C0` reports have no `PrecipitationDuration` group at all.
- **A companion field per value**, named with a trailing `f` (`Accumulationf`, `Totalf`), holding an integer or `null`.

### What the first proposal would have lost

The first proposal for loading these reports was:

1. bronze holds three columns per station-day (rain, rain duration, sunshine);
2. every negative code other than trace, every `null` and every absent key becomes NULL with one status, `missing`;
3. rain duration is dropped, because only 署屬 stations report it;
4. the comparison with the API runs only on days whose companion field is 0.

The project owner approved the translation rules and objected to the design on data-management grounds (DMBOK): it destroys information that costs almost nothing to keep. Concretely:

| Lost | Why it matters |
|---|---|
| The value CODiS sent | "Instrument fault", "station does not measure this", "CODiS sent nothing" and "the field is not in this report type" all end up as the same NULL. They call for different actions and cannot be told apart afterwards. |
| The meaning of each code, and how sure we are of it | The rules would live only in a `CASE` expression. Nothing would record which meanings CODiS states and which we inferred. |
| The other elements of the report, and where a row came from | They would remain in GCS only. A BigQuery row could not be traced to its file, and using another element later would mean a new load. |
| Codes we have not seen yet | A new negative code would silently become NULL. |

This is the same concern that led to [ADR-001](001-string-typed-bronze-sentinels.md) (bronze keeps CWA's sentinels) and [ADR-002](002-dual-column-raw-cleaned-staging.md) (staging carries raw and cleaned columns side by side) for the O-A0003-001 feed. This ADR applies those two decisions to a second source.

### Evidence: what the fields contain

All 5,525 stored reports were scanned on 2026-12-15. Scripts and full output are in [`evidence/005/`](evidence/005/). Station-days by station type: `agr` 133,084, `cwb` 26,760, `auto_C0` 1,731. No file failed to parse, and no row is dated outside its file's month.

Negative values found:

| Field | Value | Station-days | `cwb` | `agr` | `auto_C0` |
|---|---|---|---|---|---|
| `Precipitation.Accumulation` | `-9.8` | 3,832 | 3,832 | 0 | 0 |
| `Precipitation.Accumulation` | `-9999.5` | 472 | 1 | 422 | 49 |
| `PrecipitationDuration.Total` | `-99.5` | 121,228 | 638 | 120,590 | (no field) |
| `SunshineDuration.Total` | `-99.5` | 48,084 | 79 | 46,434 | 1,571 |

No other negative value occurs in these three fields.

JSON `null`: rain 2,703 station-days, rain duration 12,516, sunshine 6,189. Absent: `PrecipitationDuration` in all 1,731 `auto_C0` station-days, and nowhere else.

### Evidence: what the values mean

CODiS publishes no description of these values. Its operation manual (`https://codis.cwa.gov.tw/pdf_data/Instruction.pdf`, read 2026-12-15) covers how to use the site and does not mention them. The only statement of meaning found is in the site's own code: the function `SpecialVal()` in `https://codis.cwa.gov.tw/Common/global.js` (asset version `?06231715`, retrieved 2026-12-15), which turns stored values into the symbols the site displays. The relevant part is kept in [`evidence/005/codis_global_js_SpecialVal.js`](evidence/005/codis_global_js_SpecialVal.js).

That function has two mechanisms.

**An explicit table per element type.** `Precipitation` and `PrecipitationDuration` share one table; `SunshineDuration` has its own.

| Element | Value | Symbol shown | Comment in the code |
|---|---|---|---|
| rain, rain duration | `-9.8` | `T` | 雨跡 (trace) |
| rain, rain duration | `-9.5` | `X` | 故障 (fault) |
| rain, rain duration | `-999.9` | `/` | 降水時數 PrecpHour |
| sunshine | `-9.7` | `/` | 不明 (unknown) |
| sunshine | `-9.6` | `&` | 累積於後 (accumulated into a later value) |
| sunshine | `-9.5` | `X` | 故障 (fault) |

**A general rule for values not in the table.** Any value below -90 is replaced according to its last digit: 1, 5 or 9 gives `X` (故障), 7 gives `/` (不明), 6 gives `&` (累積於後).

How the values found in the data map onto this:

| Value found | Covered by | Symbol | Confidence |
|---|---|---|---|
| `-9.8` (rain) | explicit table | `T` 雨跡 | Stated by CODiS. |
| `-9999.5` (rain) | general rule, last digit 5 | `X` 故障 | Stated by CODiS as a display rule. |
| `-99.5` (rain duration, sunshine) | general rule, last digit 5 | `X` 故障 | Stated as a display rule, but see below. |

**`-99.5` does not always mean a fault.** Three observations:

- The same function shows `-99.5` as `/` with the comment 缺值 (missing value) for soil temperature. So the code itself gives `-99.5` two meanings depending on the element.
- For sunshine, 66 of the 210 `agr` stations and both `auto_C0` stations have no valid value on any day of the 29 months: every day is `-99.5` or `null`. A fault lasting 29 months at 68 stations is not plausible. These stations most likely have no sunshine recorder.
- For rain duration, no `agr` station has a valid value on any day.

So the label 故障 is what CODiS displays, and "this station does not measure the element" is our inference from the data. Both are recorded, separately (Decision, points 3 and 4).

**The companion `f` field has no stated meaning.** The site's code does one thing with it: when the user ticks an option named `mark-empty`, a value whose `f` is greater than 0 is shown with an asterisk. What we observed:

- It is an integer from 0 to 24, or `null`. `PrecipitationDuration.Totalf` is always `null`.
- Of the 472 station-days with rain `-9999.5`, 454 have `f` > 0 and 182 have `f` = 24.
- A valid value often has `f` > 0: 8,442 station-days for rain, and 16,320 of the 26,659 valid `cwb` sunshine days.

The range 0 to 24 and the name suggest "number of hours of the day without a value". That is an inference. For sunshine it cannot mean the total is unreliable: 61% of valid `cwb` sunshine days carry `f` > 0 (night hours have no sunshine reading, which would fit), and the 2026-12-06 reconciliation found 91% to 95% of those station-days within 0.1 hour of the API (ADR-004, "CODiS reconciliation").

## Decision

1. **Bronze keeps each station-day whole.** `weather_raw.codis_daily` has one row per station and day. The day's object from the report is stored unchanged in a `JSON` column, `payload`. The other columns say where the row came from: `station_id`, `stn_type`, `report_month`, `data_date`, `ingested_at` (when the crawler fetched the report) and `source_object` (the GCS object). Bronze selects no fields and translates no values.

2. **Staging carries the source value, the cleaned value and a status for every measure.** `stg_codis_daily` has, for each of rain, rain duration and sunshine:

   ```
   <measure>_raw      STRING    the value as CODiS sent it, e.g. '-9.8'; NULL only when CODiS sent no value
   <measure>          FLOAT64   the measurement; NULL unless status is 'valid'
   <measure>_status   STRING    why the cleaned value is what it is
   <measure>_flag     INT64     the companion 'f' field, unchanged
   ```

   This is the pattern of ADR-002, plus the status column that `precipitation_status` introduced in ADR-004.

3. **Statuses are specific.** One status per distinguishable situation, none merged:

   | Status | When | Cleaned value |
   |---|---|---|
   | `valid` | a number of 0 or more | the number |
   | `trace` | CODiS symbol `T` | NULL |
   | `fault` | CODiS symbol `X` | NULL |
   | `unknown` | CODiS symbol `/` | NULL |
   | `accumulated_later` | CODiS symbol `&` | NULL |
   | `json_null` | the key is present and its value is JSON `null` | NULL |
   | `not_reported` | the key is absent from the report | NULL |

   `fault`, `unknown` and `accumulated_later` are CODiS's own labels, taken from the symbol it displays. Trace stays NULL rather than 0, as `-990` does for the API (ADR-004, "-990 in the precipitation field"): the status carries the meaning, and a consumer chooses its own number.

4. **What the station measures is a separate, derived column.** `stg_codis_daily` adds `<measure>_station_ever_valid`: true when the station has at least one `valid` day for that measure in all stored reports. A `fault` at a station where this is false reads as "not measured here". It is kept apart from the status because it is our inference, and because it can change when more months are loaded.

5. **The codes are reference data, in a seed.** `seeds/codis_special_values.csv` has one row per element and code: the value, the symbol CODiS shows, CODiS's wording, the status it maps to, and a `basis` column saying whether the row comes from CODiS's explicit table (`explicit_table`) or from its general rule (`general_rule`). Staging translates by joining to this seed. The seed lists every code in CODiS's explicit tables for these elements, including the ones not yet seen in the data.

6. **A code that is not in the seed fails the build.** A test fails when a negative source value has no seed row. Such a value is given the status `unmapped` so that the row is still loaded and can be inspected.

7. **Rain duration is kept in staging.** It takes no part in the cross-check, since only `cwb` stations report it.

8. **(Proposed) The companion field does not gate the comparison.** The comparison with the API covers every day where both sources have a value, and the flag is carried alongside so that results can be split by it. This replaces point 4 of the first proposal ("compare only days whose flag is 0"), which the owner had approved before the per-station scan; the evidence above does not support it.

9. **CODiS values go into columns of their own.** In `int_measurements__daily_totals` they are added as `codis_*` columns. The API-derived totals and their `*_total_basis` are not changed, as ADR-004's second amendment of 2026-12-06 already planned.

10. **(Proposed) What "agrees" means.** `int_measurements__daily_totals` has, per measure, `<measure>_codis_difference` (API total minus CODiS value) and `<measure>_agrees_with_codis`:

    | CODiS status | Agrees when | Otherwise |
    |---|---|---|
    | `valid` | the two are within 0.5 mm (rain) or 0.1 hour (sunshine) | false |
    | `trace` (rain) | the API total is at most 0.5 mm | false |
    | any other, or no CODiS report | not compared: NULL | |

    - The tolerances are those of the 2026-12-06 reconciliation (ADR-004).
    - A trace is less than 0.1 mm, so an API total of several millimetres on a day CODiS calls a trace is a disagreement. The first proposal said a trace would never count as a difference.
    - A day is not compared when it was not over at the time its report was fetched (`measure_date` on or after the Asia/Taipei date of `ingested_at`). CODiS's value for such a day covers part of the day.
    - `*_total_is_lower_bound` does not exclude a day. A lower-bound total that disagrees with CODiS is what the check is meant to find.
    - A test warns when fewer than 98% of a month's comparable station-days agree on rain, for months with at least 1,000 comparable station-days.

## Not decided

Three questions are not settled by this decision. For the first two, the option that changes nothing is in effect.

- **CODiS columns in the marts.** They stay in the intermediate layer. CODiS values were collected for internal verification; putting them in a table shared outside the project needs a separate decision.
- **A record of empty reports.** When CODiS answers with no rows for a station and month, the crawler stores nothing, so the data cannot tell "CODiS had nothing" from "never fetched". The 1,522 such station-months of the backfill are listed in [`evidence/005/empty_reports.csv`](evidence/005/empty_reports.csv), which is the only durable record of them. Making the crawler record them is on the backlog.
- **Whether the marts may depend on CODiS.** Point 9 puts the CODiS columns in `int_measurements__daily_totals`, which feeds `int_measurements__hourly_totals` and the hourly, daily, weekly and monthly facts. So a new CODiS code (which fails the build by design, point 6), or any other failure of `stg_codis_daily` or its tests, would stop those five models from being rebuilt until it is dealt with. A failed CODiS load does not have this effect: the load replaces `codis_daily` only after its checks pass, so the previous table stays in place. The alternative is a separate model for the comparison, which the marts do not read: the same columns, one more join for whoever uses them, and a CODiS problem then stops only the comparison. The implementation follows point 9 as approved; this consequence was not part of what was approved and is put to the owner with the pull request.

## First results

Built on the development datasets on 2026-12-15, over the whole history (API observations to 2026-12-07). Status counts in `stg_codis_daily` equal the scan's counts for every measure and station type.

| | Comparable station-days | Agree | Share |
|---|---|---|---|
| Rain, 署屬 stations | 20,995 | 20,872 | 99.4% |
| Rain, 農業 stations | 93,946 | 93,688 | 99.7% |
| Rain, all | 116,136 | 115,754 | 99.7% |
| Sunshine, 署屬 stations | 20,943 | 19,428 | 92.8% |

- By month, rain agreement is between 98.95% (2025-07) and 100%.
- Of the 382 station-days where rain disagrees, 130 have an API total flagged as a lower bound.
- Sunshine cannot be compared at 農業 and 自動 stations: the API-derived totals have no sunshine value for any of them (0 of 97,244 station-days at 農業 stations), although CODiS has a valid sunshine value on 57,077 of those days.
- The rule for days that were not over when fetched could not be exercised on these datasets, which end before the fetch date.

## Alternatives considered

- **The first proposal: three bronze columns, one `missing` status.** Rejected for the losses listed under Context. Its translation rules for trace and for the codes are kept; what changed is what is stored next to the result.
- **One bronze column per field, typed STRING, as ADR-001 does for observations.** ADR-001 rejected a JSON payload for the observation feed because every downstream query would pay to parse it. The balance is different here. A report has about 23 groups and roughly 270 fields per day, and the set differs by station type. The table is small: 161,575 rows after 29 months, about 5,600 a month. One staging model reads the payload, once per build. Naming every one of them as a column, to keep the few hundred we do not use, would be the larger cost, and a field CODiS adds later would be dropped without notice.
- **One bronze row per file (station-month).** Closest to the stored object, but every reader would have to unnest the days. The day is the grain everything joins on. No information is lost by splitting: the envelope fields are repeated on each row, and the response's `code`, `message` and `metadata` are the same for every stored report (the crawler stores only successful, non-empty ones).
- **Translate with a macro, as `cwa_string_to_float` does.** A macro keeps the rules in one place but cannot record, per code, where the meaning comes from, and it cannot be joined to. The seed is the code list as data: it can be tested, queried and shown to a reader who does not read SQL.
- **Call every `-99.5` a fault, or call every `-99.5` "not measured".** Either would state as fact something only partly supported. Keeping CODiS's label in the status and our inference in a separate column keeps the two apart.
- **Compare only days whose flag is 0.** Rejected on the evidence: it would discard 61% of the `cwb` sunshine days, which are known to agree with the API.

## Consequences

- **Easier:** any question of the form "why is this CODiS value NULL" is answered from one row. A new element of the report can be used by editing the staging model; no reload is needed. The code list can be reviewed and corrected without reading SQL. A new CODiS code stops the build.
- **Harder:** bronze is about 1 GB where three columns would have been a few tens of MB. It is rebuilt whole at the end of every run of the `bronze-daily-load` job, though the reports change once a month: one free load job and one scan of about 1 GB a day, in exchange for a new month needing no extra step. Staging has four columns per measure. The staging model is materialised as a table, unlike the other staging models, so that the payload is parsed once per build.
- **Watch out for:**
  - The crawler parses and re-serialises the response before storing it (`json.loads` then `json.dumps`). Values and structure are preserved; the exact text of a number is not guaranteed (a `0.10` would be stored as `0.1`). `_raw` holds the value as stored, not CODiS's bytes.
  - A report that is fetched again overwrites its GCS object, and the bronze table is rebuilt from the objects. Earlier versions of a report are not kept.
  - Reports for the current month are partial, and nothing fetches them again yet: the monthly schedule is not built. The 2026-12 reports were fetched on 2026-12-14. Whether CODiS revises the most recent days after the fact is not known.
  - Merging to `main` deploys: the bronze job and the dbt jobs roll onto the new image on push. `weather_raw.codis_daily` must exist before the dbt build that includes `stg_codis_daily` runs.
  - `<measure>_station_ever_valid` is computed over the reports loaded so far. A station that starts measuring an element later flips from false to true for all its rows.
  - The meanings of `-99.5` and of the companion field rest on a display routine and on inference. If CWA publishes a description, check the seed against it and write a new ADR if anything changes.
  - CWA's terms allow reuse with attribution and discourage automated retrieval. The CODiS-derived columns must name CWA as the source wherever they are documented.

## References

- Evidence: [`evidence/005/`](evidence/005/)
  - `scan_values_and_flags.py`, `scan_values_and_flags.out.txt`: every negative value and flag, by field and station type
  - `scan_per_station.py`, `scan_per_station.out.txt`: value kind by flag kind, and the share of coded days per station
  - `codis_global_js_SpecialVal.js`: the CODiS display routine
  - `empty_reports.csv`: station-months for which CODiS returned no rows
  - `backfill_2026-12-14.sh`, `backfill_2026-12-14.log`: the backfill and its result per call
- Crawler: `weather-crawler` PR #23, `weather_crawler/codis.py`
- Bronze load: [`infra/bq/codis_load.sh`](../../infra/bq/codis_load.sh), [`infra/bq/codis_load.sql`](../../infra/bq/codis_load.sql)
- Code list: [`weather_data_dbt/seeds/codis_special_values.csv`](../../weather_data_dbt/seeds/codis_special_values.csv)
- Staging: [`weather_data_dbt/models/staging/stg_codis_daily.sql`](../../weather_data_dbt/models/staging/stg_codis_daily.sql)
- Upstream decisions: [001](001-string-typed-bronze-sentinels.md), [002](002-dual-column-raw-cleaned-staging.md), [004](004-cwa-precipitation-sunshine-are-daily-cumulative.md)
