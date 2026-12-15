{%- set rain_tolerance_mm = 0.5 -%}
{%- set sunshine_tolerance_h = 0.1 -%}

{#
    int_codis__daily_comparison
    ---------------------------
    The CODiS daily value next to the daily total derived from the
    O-A0003-001 API, one row per station and Asia/Taipei day for which CODiS
    has a report. CODiS data: Central Weather Administration,
    https://codis.cwa.gov.tw/. See ADR-005.

    A model of its own, which nothing in the marts reads. CODiS is a check on
    the API totals, not a source of them, so a problem with CODiS (a code the
    seed does not list fails the build on purpose) must stop this model and
    nothing else. int_measurements__daily_totals does not depend on CODiS.

    Rows come from stg_codis_daily, so a CODiS day with no API observation is
    here too, with NULL api_* columns: that is how the 2026-06 to 2026-10
    outage shows up. An API day at a station CODiS has no report for is not.

    Per measure:
        api_<measure>_total            the total in int_measurements__daily_totals
        codis_<measure>                CODiS's value; NULL unless the status
                                       is 'valid'
        codis_<measure>_status / _flag as in stg_codis_daily
        <measure>_codis_difference     API total minus CODiS value, whenever
                                       both are numbers
        <measure>_agrees_with_codis    true / false when the two are
                                       compared, NULL when they are not

    When a day is compared:
      - Both sides have something to compare: an API total, and a CODiS value
        that is 'valid' or (rain only) 'trace'.
      - The day was over when the CODiS report was fetched
        (codis_day_was_complete). CODiS's value for an unfinished day covers
        part of the day.
      - Rain only: CODiS's flag is not above 0. On the days with a flag above
        0 (5% of them) rain disagrees 3.4% of the time, against 0.16% on the
        days with flag 0: those disagreements mostly come from hours CODiS is
        missing, not from the API total. A NULL flag does not exclude a day.
        Sunshine is compared whatever the flag: it disagrees equally often
        (7.2%, at a 0.1 hour tolerance) with and without one.
    *_total_is_lower_bound never excludes a day. A lower-bound total that
    disagrees with CODiS is what this comparison is meant to find.

    What "agrees" means:
      - rain, CODiS 'valid': within 0.5 mm
      - rain, CODiS 'trace' (less than 0.1 mm): the API total is at most
        0.5 mm
      - sunshine: within 0.1 hour, the resolution of the values. Nine in
        ten of the disagreements are below 0.5 hour; use
        sunshine_duration_codis_difference to pick out the large ones.
    The tolerances are set at the top of this file.
#}

with codis as (
    select * from {{ ref('stg_codis_daily') }}
),

api as (
    select
        station_id,
        measure_date,
        precipitation_total,
        precipitation_total_basis,
        precipitation_total_is_lower_bound,
        sunshine_duration_total,
        sunshine_duration_total_basis,
        sunshine_duration_total_is_lower_bound
    from {{ ref('int_measurements__daily_totals') }}
),

joined as (
    select
        c.station_id,
        c.measure_date,
        c.stn_type,
        c.ingested_at as codis_ingested_at,
        c.measure_date < date(c.ingested_at, 'Asia/Taipei') as codis_day_was_complete,
        a.station_id is not null as has_api_observations,

        a.precipitation_total                   as api_precipitation_total,
        a.precipitation_total_basis             as api_precipitation_total_basis,
        a.precipitation_total_is_lower_bound    as api_precipitation_total_is_lower_bound,
        c.precipitation                         as codis_precipitation,
        c.precipitation_status                  as codis_precipitation_status,
        c.precipitation_flag                    as codis_precipitation_flag,

        a.sunshine_duration_total                   as api_sunshine_duration_total,
        a.sunshine_duration_total_basis             as api_sunshine_duration_total_basis,
        a.sunshine_duration_total_is_lower_bound    as api_sunshine_duration_total_is_lower_bound,
        c.sunshine_duration                         as codis_sunshine_duration,
        c.sunshine_duration_status                  as codis_sunshine_duration_status,
        c.sunshine_duration_flag                    as codis_sunshine_duration_flag
    from codis c
    left join api a using (station_id, measure_date)
)

select
    station_id,
    measure_date,
    stn_type,
    codis_ingested_at,
    codis_day_was_complete,
    has_api_observations,

    api_precipitation_total,
    api_precipitation_total_basis,
    api_precipitation_total_is_lower_bound,
    codis_precipitation,
    codis_precipitation_status,
    codis_precipitation_flag,
    round(api_precipitation_total - codis_precipitation, 2) as precipitation_codis_difference,
    case
        when api_precipitation_total is null
          or not codis_day_was_complete
          or coalesce(codis_precipitation_flag > 0, false) then null
        when codis_precipitation_status = 'valid'
            -- round(): FLOAT64 subtraction leaves 0.5000000000000004 and the like
            then round(abs(api_precipitation_total - codis_precipitation), 2) <= {{ rain_tolerance_mm }}
        when codis_precipitation_status = 'trace'
            then api_precipitation_total <= {{ rain_tolerance_mm }}
    end as precipitation_agrees_with_codis,

    api_sunshine_duration_total,
    api_sunshine_duration_total_basis,
    api_sunshine_duration_total_is_lower_bound,
    codis_sunshine_duration,
    codis_sunshine_duration_status,
    codis_sunshine_duration_flag,
    round(api_sunshine_duration_total - codis_sunshine_duration, 2) as sunshine_duration_codis_difference,
    case
        when api_sunshine_duration_total is null or not codis_day_was_complete then null
        when codis_sunshine_duration_status = 'valid'
            then round(abs(api_sunshine_duration_total - codis_sunshine_duration), 2) <= {{ sunshine_tolerance_h }}
    end as sunshine_duration_agrees_with_codis
from joined
