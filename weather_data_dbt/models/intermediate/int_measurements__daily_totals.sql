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

    Lineage columns (per measure, because rain and sunshine have their own
    sentinels and gaps):
        *_total_basis           where the total came from:
                                  'api_end_of_day'  the 00:00 value of D+1
                                  'api_day_max'     the maximum within D
        *_last_valid_at         last observation of D at which the measure
                                was observed
        *_total_is_lower_bound  true when the total is 'api_day_max', the end
                                of the day was not observed, AND the last
                                observation is before 23:50 Taipei: whatever
                                fell after it is not in the total.
    "Observed" for sunshine means a non-NULL cleaned value. For rain it goes
    by precipitation_status: measured, trace, no_rain_6h and code_990 all
    count, so a station reporting -990 until midnight (cleaned value NULL)
    is not mistaken for one that stopped reporting. The totals themselves
    never use -990 as a number.
    They describe the total derived from the O-A0003-001 API only. The
    'api_' prefix leaves room for other sources: this model, keyed on station
    and Taipei date, is where a CODiS daily value would be joined, in columns
    of its own and with its own basis value, without overwriting these. Rows
    flagged as a lower bound are the ones such a source is most needed for.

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
        sunshine_duration_previous_day_total,
        coalesce(precipitation_status in ('measured', 'trace', 'no_rain_6h', 'code_990'), false)
            as precipitation_observed
    from {{ ref('int_measurements__cleaned') }}
),

day_max as (
    select
        station_id,
        measure_date,
        max(precipitation_daily_cumulative)     as precipitation_day_max,
        max(sunshine_duration_daily_cumulative) as sunshine_duration_day_max,
        max(if(precipitation_observed, measure_at, null))
            as precipitation_last_valid_at,
        max(if(sunshine_duration_daily_cumulative is not null, measure_at, null))
            as sunshine_duration_last_valid_at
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
        precipitation_observed                  as precipitation_observed_at_next_midnight,
        sunshine_duration_previous_day_total    as sunshine_duration_at_next_midnight
    from measurements
    where extract(hour from measure_at at time zone 'Asia/Taipei') = 0
      and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
),

-- LEFT JOIN from day_max: a day with no observations of its own gets no
-- total, even if the next day's 00:00 sample exists.
joined as (
    select
        d.station_id,
        d.measure_date,
        d.precipitation_day_max,
        n.precipitation_at_next_midnight,
        coalesce(n.precipitation_observed_at_next_midnight, false) as precipitation_end_of_day_observed,
        d.precipitation_last_valid_at,
        d.sunshine_duration_day_max,
        n.sunshine_duration_at_next_midnight,
        d.sunshine_duration_last_valid_at
    from day_max d
    left join next_midnight n using (station_id, measure_date)
),

-- Basis: 'api_end_of_day' only when the 00:00 value is the one that wins.
-- If CWA had already reset by 00:00, that value is below the day maximum
-- and the total is the day maximum.
based as (
    select
        *,
        case
            when precipitation_day_max is null and precipitation_at_next_midnight is null then null
            when precipitation_at_next_midnight is not null
             and (precipitation_day_max is null
                  or precipitation_at_next_midnight >= precipitation_day_max) then 'api_end_of_day'
            else 'api_day_max'
        end as precipitation_total_basis,
        case
            when sunshine_duration_day_max is null and sunshine_duration_at_next_midnight is null then null
            when sunshine_duration_at_next_midnight is not null
             and (sunshine_duration_day_max is null
                  or sunshine_duration_at_next_midnight >= sunshine_duration_day_max) then 'api_end_of_day'
            else 'api_day_max'
        end as sunshine_duration_total_basis
    from joined
)

select
    station_id,
    measure_date,

    precipitation_day_max,
    precipitation_at_next_midnight,
    case precipitation_total_basis
        when 'api_end_of_day' then precipitation_at_next_midnight
        when 'api_day_max' then precipitation_day_max
    end as precipitation_total,
    precipitation_total_basis,
    precipitation_last_valid_at,
    case precipitation_total_basis
        when 'api_end_of_day' then false
        when 'api_day_max'
            then not precipitation_end_of_day_observed
                 and coalesce(time(precipitation_last_valid_at, 'Asia/Taipei') < time '23:50:00', true)
    end as precipitation_total_is_lower_bound,

    sunshine_duration_day_max,
    sunshine_duration_at_next_midnight,
    case sunshine_duration_total_basis
        when 'api_end_of_day' then sunshine_duration_at_next_midnight
        when 'api_day_max' then sunshine_duration_day_max
    end as sunshine_duration_total,
    sunshine_duration_total_basis,
    sunshine_duration_last_valid_at,
    case sunshine_duration_total_basis
        when 'api_end_of_day' then false
        when 'api_day_max'
            then time(sunshine_duration_last_valid_at, 'Asia/Taipei') < time '23:50:00'
    end as sunshine_duration_total_is_lower_bound
from based
