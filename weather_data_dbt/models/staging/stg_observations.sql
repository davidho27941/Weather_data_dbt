{{ config(materialized='view') }}

{#
    stg_observations
    ----------------

    Bronze observations are flat (one row per (station_id, measure_at)) with
    measurement fields stored as STRING — preserving CWA's raw sentinel
    encoding ('X', 'T', '-99', '-98', '990'). Staging produces TWO columns
    per measurement:

        <field>_raw    STRING   the original CWA value (auditable, unchanged)
        <field>        FLOAT64  cleaned: sentinels translated, real values cast

    This dual-column pattern lets downstream choose:
      - ML pipelines: use the cleaned column.
      - Data-quality / governance / debugging: use the raw column.
      - "Was this 0 because of trace rain, or because there was no rain in
        6 hours?" — answerable from the raw column.

    Sentinel translation rules (per CWA O-A0003-001 spec V1.05):

        Default numeric:
            'X' / -99 / -999            → NULL

        Wind direction (extra 990):
            'X' / -99 / -999 / 990      → NULL  (990 = calm wind, undefined dir)

        Precipitation (T and -98 mean "no rain"):
            'X' / -99 / -999            → NULL
            'T'                         → 0   (trace amount, semantically no rain)
            -98                         → 0   (no rain in past 6 hours)
            -990                        → NULL (undocumented; see below)

        -990 is not in the CWA data standard (V1.05, 2025-07-17) but the API
        still sends it, almost only for manned stations, where it behaves
        like "no measurable rain so far today": it follows 0, never a
        positive value, and is followed by -990 or a small positive value.
        The documented trace code 'T' never occurs. Because the meaning is
        inferred, the cleaned value stays NULL; `precipitation_status`
        records that an observation was made (`code_990`). ADR-004.

        Strings (weather_status, visibility):
            '-99' / 'X'                 → NULL
            (Note: 'X' not in spec for these two but kept defensively)

    Numeric sentinels are matched via SAFE_CAST(...) so '-99' and '-99.0'
    (legacy decimal form) are caught equivalently.

    Capability flags
    ----------------
    About 90% of air_pressure / sunshine_duration / uv_index values are
    sentinels. Those are NOT missing data: most stations in this feed never
    report those fields. The `has_*_sensor` flags that let downstream tell
    "never reported by this station" from "missing at this snapshot" are
    per-station facts, so they live in int_station_capabilities (computed
    from the data) and are joined in dim_stations and fct_measurements_10min,
    not here.

    Daily-cumulative semantics (precipitation / sunshine_duration)
    --------------------------------------------------------------
    Per ADR-004: O-A0003-001's `WeatherElement.Now.Precipitation` and
    `WeatherElement.Now.SunshineDuration` are **daily-cumulative since
    Asia/Taipei midnight**, not 10-min windows. Bronze stores them
    verbatim (still named `precipitation` / `sunshine_duration_10min`
    there, per ADR-001); staging exposes them as
    `*_daily_cumulative` AND derives a true 10-min window column via
    LAG-diff partitioned by (station_id, Asia/Taipei date):

        precipitation_daily_cumulative_raw      / precipitation_daily_cumulative
        precipitation_10min_window              (derived)
        sunshine_duration_daily_cumulative_raw  / sunshine_duration_daily_cumulative
        sunshine_duration_10min_window          (derived)

    Derivation rules (details next to the CTEs below, and in ADR-004):
      - Taipei 00:00 sample: cleaned cumulative forced to 0 (strict reset).
      - Plain LAG within (station_id, Asia/Taipei date). The window is NULL
        when there is no previous row, the previous row is a sentinel, the
        gap to the previous row is > 15 minutes, the cumulative decreased
        (monotonicity violation), or the previous row was itself a
        monotonicity violation (rebound after a transient dip).

    Sunshine-only sentinel: -10
    ---------------------------
    Manned stations occasionally report `SunshineDuration = -10.0` for a
    run of consecutive snapshots (2,914 bronze rows across 5 stations as
    of 2026-05). It is not in the CWA spec; a negative duration cannot be
    a measurement, and the series resumes from a normal value afterwards,
    so it is treated as a missing-value sentinel → NULL. Left untranslated
    it produced a +10 h "10-minute" window on the recovery row.
#}

{# Numeric measurement fields where only -99/-999/X are sentinels. #}
{%- set numeric_columns = [
    'air_temperature',
    'air_pressure',
    'relative_humidity',
    'wind_speed',
    'peak_gust_speed',
    'uv_index',
] -%}

{# Wind direction columns get an extra 990 sentinel ("calm wind"). #}
{%- set wind_direction_columns = [
    'wind_direction',
    'wind_direction_gust',
] -%}

with bronze as (
    select * from {{ source('weather_raw', 'observations') }}
    {%- if var('ci_sample_days', 0) | int > 0 %}
    -- CI subsample: keep build under a minute on the most recent N days of bronze.
    -- Set via --vars '{ci_sample_days: 7}' from the GHA workflow; default 0 = full.
    -- Anchored on bronze's own max(measure_at), NOT current_timestamp(): when
    -- bronze is stale (loader paused, crawler outage) a wall-clock anchor
    -- selects zero rows and every test passes vacuously.
    where measure_at >= timestamp_sub(
        (select max(measure_at) from {{ source('weather_raw', 'observations') }}),
        interval {{ var('ci_sample_days') | int }} day
    )
    {%- endif %}
),

codis as (
    select station_id, codis_attribute from {{ ref('codis_station_attributes') }}
),

translated as (
    select
        -- ids and station context
        station_id,
        station_name,
        -- CODiS category first; stations CODiS does not list are '其他'.
        -- Bronze's own station_type (station_id prefix rule) is not exposed.
        {{ station_type_label('codis.codis_attribute', 'station_id') }} as station_type,

        -- ----- numeric measurements: raw + cleaned ---------------------------
        {% for col in numeric_columns -%}
        {{ col }} as {{ col }}_raw,
        {{ cwa_string_to_float(col) }} as {{ col }},
        {% endfor %}

        -- ----- sunshine: raw + cleaned (extra undocumented -10 sentinel) -----
        sunshine_duration_10min as sunshine_duration_10min_raw,
        {{ cwa_string_to_float('sunshine_duration_10min', extra_null_numeric=[-10]) }} as sunshine_duration_10min,

        -- ----- wind direction: raw + cleaned (extra 990 sentinel) ------------
        {% for col in wind_direction_columns -%}
        {{ col }} as {{ col }}_raw,
        {{ cwa_string_to_float(col, extra_null_numeric=[990]) }} as {{ col }},
        {% endfor %}

        -- ----- precipitation: raw + cleaned ('T' / -98 → 0; rest → NULL) -----
        -- -990 is undocumented and still sent by the API; the cleaned value
        -- stays NULL and precipitation_status says `code_990`.
        precipitation as precipitation_raw,
        {{ cwa_string_to_float(
            'precipitation',
            zero_strings=['T'],
            zero_numerics=[-98],
            extra_null_numeric=[-990]
        ) }} as precipitation,
        -- What kind of value CWA sent, named after the code rather than an
        -- interpretation. Lets consumers tell "no observation" (missing,
        -- malfunction) from "observed, but not a number" (code_990, trace,
        -- no_rain_6h) without knowing the sentinel values.
        case
            when precipitation is null then null
            when precipitation = 'X' then 'malfunction'
            when precipitation = 'T' then 'trace'
            when safe_cast(precipitation as float64) = -990 then 'code_990'
            when safe_cast(precipitation as float64) = -98 then 'no_rain_6h'
            when safe_cast(precipitation as float64) in (-99, -999) then 'missing'
            when safe_cast(precipitation as float64) >= 0 then 'measured'
            else 'unknown'
        end as precipitation_status,

        -- ----- string measurements: raw + cleaned ----------------------------
        weather_status as weather_status_raw,
        {{ cwa_string_sentinel_to_null('weather_status') }} as weather_status,
        visibility as visibility_raw,
        {{ cwa_string_sentinel_to_null('visibility') }} as visibility,

        -- ----- geo + time + provenance ---------------------------------------
        county_name,
        county_code,
        town_name,
        town_code,
        station_altitude,

        measure_at,
        measure_date,
        ingest_at,
        ingest_source
    from bronze
    left join codis using (station_id)
),

{# Strict 00:00 reset enforcement (per ADR-004 §X).

   Empirical observation (verified against GCS raw JSON, see ADR-004
   "Reconciliation evidence" and "GCS verification" sections):
   CWA O-A0003-001's `Now.Precipitation` and `Now.SunshineDuration`
   cumulatives do NOT reset exactly at Taipei 00:00. The 00:00 sample
   still carries the *previous* Taipei day's daily total verbatim; the
   reset happens between 00:00 and 00:10 (the 00:10 sample reads 0.0).
   For station 467571 (新竹) on Taipei 2026-04-27 the BQ trajectory is:
       23:50 of 04-26 → 13.0
       00:00 of 04-27 → 13.0   ← carryover, raw value
       00:10 of 04-27 → 0.0    ← reset done

   Our contract (this project's model) is: "Taipei 00:00 IS the daily
   reset boundary; the cumulative restarts at 0 there". To enforce that
   contract on the cleaned column we override the 00:00 sample's
   cleaned cumulative to 0.0 here. The `*_raw` column is NOT touched,
   so governance / audit can still recover CWA's literal value (13.0
   in the example above). This is the same dual-column principle as
   sentinel translation (per ADR-001 / ADR-002): bronze + *_raw stay
   faithful to CWA, *_cleaned reflects our consumption model.

   The value overridden here is CWA's own end-of-day total for the
   previous day, and it agrees with CODiS daily values (ADR-004, "CODiS
   reconciliation": rain 99.8% to 100.1% of CODiS, sunshine 99.3% to
   99.7%). An earlier version of this comment said the API runs 1-2 h
   or 1-2 mm per day above CODiS; that came from one station in one
   month (467571, 2026-04) and does not hold in general. Because the
   cleaned cumulative loses that value at 00:00, it is kept separately
   as `*_previous_day_total` for the daily rollups.
#}
enforced_reset as (
    select * replace(
        case
            when extract(hour from measure_at at time zone 'Asia/Taipei') = 0
             and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
             and precipitation is not null
            then 0.0
            else precipitation
        end as precipitation,
        case
            when extract(hour from measure_at at time zone 'Asia/Taipei') = 0
             and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
             and sunshine_duration_10min is not null
            then 0.0
            else sunshine_duration_10min
        end as sunshine_duration_10min
    ),
        -- The value the override above discards. At Taipei 00:00 CWA still
        -- reports the PREVIOUS Taipei day's total, which is CWA's own
        -- end-of-day figure and includes the last ten minutes of that day.
        -- Kept (NULL on every other row) so the daily, weekly and monthly
        -- rollups can use it; see int_measurements__daily_totals.
        case
            when extract(hour from measure_at at time zone 'Asia/Taipei') = 0
             and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
            then precipitation
        end as precipitation_previous_day_total,
        case
            when extract(hour from measure_at at time zone 'Asia/Taipei') = 0
             and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
            then sunshine_duration_10min
        end as sunshine_duration_previous_day_total
    from translated
),

{# Window-diff stage: turn the (now strict-00:00-reset-enforced)
   daily-cumulative columns into true 10-min window values.
     - Partition by Taipei date so the boundary aligns with the reset
       we just enforced.
     - Plain LAG (NOT IGNORE NULLS): a single sentinel observation
       blanks out the window value at that row AND the next row. This
       sacrifices the "preserve total across sentinel gaps" property
       for per-bucket correctness — bridging a gap would attribute
       multiple buckets' worth of increment to one bucket and produce
       physically-impossible window values.
     - Timestamp-gap guard: if measure_at jumps > 15 minutes between
       two rows (a real observation gap, not a sentinel), the window
       value is NULL — the difference is not a 10-min quantity.
     - First row of partition (Taipei 00:00): LAG returns NULL,
       window is NULL. Even though we overrode the cumulative to 0,
       we don't know what cum was at 23:59:59 of the previous Taipei
       day (it would have been the prev day's daily total, in a
       different partition). One observation per station per day
       forgone; 0.7% of the per-station daily samples.
     - Monotonicity violation (`current < previous` within partition):
       with strict 00:00 reset enforced, this should not occur on the
       00:10 boundary anymore. Mid-day violations would indicate a
       rare CWA correction; return NULL so accepted_range tests can
       surface the anomaly.
     - Rebound after a violation (`previous < the one before it`): the
       previous row is then a suspect baseline. The observed pattern is
       a transient dip (3.4 → 1.5 → 3.7): the dip row is NULLed by the
       rule above, but the recovery row would diff against the bad 1.5
       and report 2.2 h of sunshine in 10 minutes. NULL it as well. For
       a genuine downward correction this costs one extra bucket. #}
lagged as (
    select
        *,
        lag(precipitation) over (
            partition by station_id, date(measure_at, 'Asia/Taipei')
            order by measure_at
        ) as _prev_precip_cum,
        lag(sunshine_duration_10min) over (
            partition by station_id, date(measure_at, 'Asia/Taipei')
            order by measure_at
        ) as _prev_sunshine_cum,
        lag(precipitation, 2) over (
            partition by station_id, date(measure_at, 'Asia/Taipei')
            order by measure_at
        ) as _prev2_precip_cum,
        lag(sunshine_duration_10min, 2) over (
            partition by station_id, date(measure_at, 'Asia/Taipei')
            order by measure_at
        ) as _prev2_sunshine_cum,
        lag(measure_at) over (
            partition by station_id, date(measure_at, 'Asia/Taipei')
            order by measure_at
        ) as _prev_measure_at
    from enforced_reset
)

select
    -- ids and station context
    station_id,
    station_name,
    station_type,

    -- ----- numeric measurements unchanged --------------------------------
    air_temperature_raw,
    air_temperature,
    air_pressure_raw,
    air_pressure,
    relative_humidity_raw,
    relative_humidity,
    wind_speed_raw,
    wind_speed,
    peak_gust_speed_raw,
    peak_gust_speed,
    uv_index_raw,
    uv_index,

    -- ----- wind direction unchanged --------------------------------------
    wind_direction_raw,
    wind_direction,
    wind_direction_gust_raw,
    wind_direction_gust,

    -- ----- precipitation: cumulative + derived 10-min window -------------
    -- `precipitation_daily_cumulative` is the raw-ish CWA value (sentinels
    -- already translated by cwa_string_to_float). Per ADR-004 it is the
    -- running total since Asia/Taipei midnight, NOT the past 10 minutes.
    -- `precipitation_10min_window` is the LAG-diff derived true 10-min
    -- amount, NULL when we cannot reliably attribute the increment to a
    -- single 10-min window (first row of Taipei day, sentinel on previous
    -- row, > 15 min gap between consecutive observations, monotonicity
    -- violation, or the row right after one). Rollup facts SUM this column.
    precipitation_raw as precipitation_daily_cumulative_raw,
    precipitation     as precipitation_daily_cumulative,
    case
        when precipitation is null then null
        when _prev_precip_cum is null then null
        when timestamp_diff(measure_at, _prev_measure_at, minute) > 15 then null
        -- Previous row was itself a monotonicity violation: bad baseline.
        when _prev_precip_cum < _prev2_precip_cum then null
        when precipitation >= _prev_precip_cum then precipitation - _prev_precip_cum
        -- Monotonicity violation: a rare CWA mid-day correction. Don't
        -- fabricate negative rainfall; flag as NULL so accepted_range
        -- tests can surface the anomaly. With strict 00:00 reset
        -- enforcement (see enforced_reset CTE above), the reset boundary
        -- no longer triggers this branch in normal operation.
        else null
    end as precipitation_10min_window,
    -- Sentinel-translated value CWA reported at Taipei 00:00, i.e. the
    -- previous Taipei day's total. NULL on all other rows.
    precipitation_previous_day_total,
    precipitation_status,

    -- ----- sunshine duration: same dual-column treatment -----------------
    sunshine_duration_10min_raw as sunshine_duration_daily_cumulative_raw,
    sunshine_duration_10min     as sunshine_duration_daily_cumulative,
    case
        when sunshine_duration_10min is null then null
        when _prev_sunshine_cum is null then null
        when timestamp_diff(measure_at, _prev_measure_at, minute) > 15 then null
        when _prev_sunshine_cum < _prev2_sunshine_cum then null
        when sunshine_duration_10min >= _prev_sunshine_cum
            then sunshine_duration_10min - _prev_sunshine_cum
        -- Monotonicity violation: same rationale as precipitation above.
        else null
    end as sunshine_duration_10min_window,
    sunshine_duration_previous_day_total,

    -- ----- strings, geo, time, provenance --------------------------------
    weather_status_raw,
    weather_status,
    visibility_raw,
    visibility,

    county_name,
    county_code,
    town_name,
    town_code,
    station_altitude,

    measure_at,
    measure_date,
    ingest_at,
    ingest_source
from lagged
