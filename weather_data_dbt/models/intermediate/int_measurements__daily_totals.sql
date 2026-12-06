{{
    config(
        materialized='table',
        cluster_by=['station_id'],
    )
}}

{#
    int_measurements__daily_totals
    ------------------------------
    Daily precipitation and sunshine totals, one row per (station_id,
    Asia/Taipei date) that has at least one observation. The single source
    of these totals for fct_measurements_daily / weekly / monthly.

    Why not SUM(*_10min_window): a window value is NULL whenever the previous
    observation is missing, is a sentinel or breaks monotonicity, and at the
    first observation of the day. Every such NULL drops that interval's rain
    from the sum. On days with missed crawls the loss is large (2025-06-13,
    station 467441: window sum 4.0 mm, CWA total 191.0 mm). CWA's cumulative
    does not have this problem: one surviving late observation carries the
    whole day. See ADR-004, "Rollup totals".

    Rule, per station and Taipei day D:
        total = greatest(
            max(*_daily_cumulative) over D's observations,
            the value CWA reported at 00:00 of D+1   -- CWA's end-of-day total
        )
    using whichever of the two exists when the other is NULL.

      - The 00:00 value is the better figure: it includes D's last ten
        minutes, which max() cannot see because the 00:00 sample belongs to
        D+1 and its cleaned cumulative is forced to 0.
      - greatest() rather than "prefer 00:00": occasionally CWA has already
        reset by 00:00 and the sample holds a small new-day value.
      - When the 00:00 sample was not crawled the total falls back to the
        day maximum.

    Known limits:
      - If the LATE observations of D are missing and so is 00:00 of D+1,
        the total is only a lower bound (the cumulative at the last
        observation we have).
      - A spurious high value in the cumulative is taken at face value.
      - Rain in the ten minutes around midnight can be attributed to the
        previous day when CWA resets early.

    A full table rather than incremental: three columns of the 10-minute
    table, rebuilt in seconds, and it keeps the day/next-day pairing free of
    incremental-window edge cases.
#}

with measurements as (
    select
        station_id,
        measure_at,
        date(measure_at, 'Asia/Taipei') as measure_date,
        precipitation_daily_cumulative,
        sunshine_duration_daily_cumulative,
        precipitation_previous_day_total,
        sunshine_duration_previous_day_total
    from {{ ref('int_measurements__cleaned') }}
),

day_max as (
    select
        station_id,
        measure_date,
        max(precipitation_daily_cumulative)     as precipitation_day_max,
        max(sunshine_duration_daily_cumulative) as sunshine_duration_day_max
    from measurements
    group by station_id, measure_date
),

-- The Taipei 00:00 sample of D+1, re-keyed to D. int_measurements__cleaned
-- is unique on (station_id, measure_at), so this is at most one row per day.
next_midnight as (
    select
        station_id,
        date_sub(measure_date, interval 1 day)  as measure_date,
        precipitation_previous_day_total        as precipitation_at_next_midnight,
        sunshine_duration_previous_day_total    as sunshine_duration_at_next_midnight
    from measurements
    where extract(hour from measure_at at time zone 'Asia/Taipei') = 0
      and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
)

-- LEFT JOIN from day_max: a day with no observations of its own gets no
-- total, even if the next day's 00:00 sample exists.
select
    d.station_id,
    d.measure_date,
    d.precipitation_day_max,
    n.precipitation_at_next_midnight,
    case
        when d.precipitation_day_max is null then n.precipitation_at_next_midnight
        when n.precipitation_at_next_midnight is null then d.precipitation_day_max
        else greatest(d.precipitation_day_max, n.precipitation_at_next_midnight)
    end as precipitation_total,
    d.sunshine_duration_day_max,
    n.sunshine_duration_at_next_midnight,
    case
        when d.sunshine_duration_day_max is null then n.sunshine_duration_at_next_midnight
        when n.sunshine_duration_at_next_midnight is null then d.sunshine_duration_day_max
        else greatest(d.sunshine_duration_day_max, n.sunshine_duration_at_next_midnight)
    end as sunshine_duration_total
from day_max d
left join next_midnight n using (station_id, measure_date)
