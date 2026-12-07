{{
    config(
        materialized='table',
        cluster_by=['station_id'],
    )
}}

{#
    int_measurements__hourly_totals
    -------------------------------
    Hourly precipitation and sunshine amounts from CWA's daily cumulative,
    one row per (station_id, hour) that has at least one observation. The
    source of `precipitation_sum` and `sunshine_duration_sum` in
    fct_measurements_hourly.

    Why not SUM(*_10min_window): same reason as int_measurements__daily_totals.
    A window is NULL after any missing or sentinel observation and that
    interval's amount is lost. The cumulative keeps it.

    What an hour covers
    -------------------
    The bucket for hour H holds the samples H:00 .. H:50. A sample's
    cumulative covers everything up to its own timestamp, so the amount for
    H is the rain from (H-1):50 up to H:50. This is the same interval the
    window sum covered. It is shifted ten minutes from a clock hour.

    Rule, per station and Taipei day D
    ----------------------------------
        amount(H) = greatest(max cumulative in H, max cumulative before H in D)
                    - max cumulative before H in D          (0 when H is first)
                    + carried_in                             (00:00 hour only)

      - Running maximum, not "last minus previous last": the cleaned
        cumulative occasionally drops within a day. The running maximum
        keeps every amount >= 0 and the amounts of a day add up to the day
        maximum.
      - carried_in is the previous day's last ten minutes: CWA's 00:00 value
        (the previous day's total) minus the previous day's maximum. Taken
        from int_measurements__daily_totals so both models agree. It lands
        in the hour that holds the 00:00 sample, which belongs to D, because
        that is the interval this bucket covers.

    Consequences:
      - Summed over a station's whole history the hourly amounts equal the
        daily totals. Per Taipei day they differ by the carry:
            sum(hours of D) = total(D) - carry out of D + carry into D
      - When earlier hours have no valid cumulative, their amount is
        included in the next hour that has one. If the previous day's
        maximum was itself early (late observations missed), the carry
        holds everything that fell after it.

    *_sum_spans_gap
    ---------------
    True when the amount covers more than 60 minutes: the reading it is
    measured from is more than an hour before this hour's last reading.
    The amount is real rain, but not all of it fell in this hour. NULL when
    the amount is NULL.

    "Reading" for rain goes by precipitation_status, as in
    int_measurements__daily_totals: measured, trace, no_rain_6h and code_990
    count. A manned station reporting -990 up to the previous sample was
    being observed, so the first measured value after it is not a gap.
    For sunshine a reading is a non-NULL cleaned value.

    An hour with only -990 or missing readings has a NULL amount, not 0.
#}

with measurements as (
    select
        station_id,
        measure_at,
        timestamp_trunc(measure_at, hour) as hour_at,
        date(measure_at, 'Asia/Taipei') as measure_date,
        precipitation_daily_cumulative,
        sunshine_duration_daily_cumulative,
        coalesce(precipitation_status in ('measured', 'trace', 'no_rain_6h', 'code_990'), false)
            as precipitation_observed,
        extract(hour from measure_at at time zone 'Asia/Taipei') = 0
            and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
            as is_midnight_sample
    from {{ ref('int_measurements__cleaned') }}
),

-- Hour boundaries are the same in UTC and Asia/Taipei (UTC+8), so an hour
-- bucket lies inside one Taipei date.
hourly as (
    select
        station_id,
        hour_at,
        any_value(measure_date) as measure_date,
        logical_or(is_midnight_sample) as has_midnight_sample,
        max(precipitation_daily_cumulative) as precipitation_hour_max,
        max(if(precipitation_observed, measure_at, null)) as precipitation_last_observed_at,
        max(sunshine_duration_daily_cumulative) as sunshine_duration_hour_max,
        max(if(sunshine_duration_daily_cumulative is not null, measure_at, null))
            as sunshine_duration_last_observed_at
    from measurements
    group by station_id, hour_at
),

windowed as (
    select
        *,
        max(precipitation_hour_max) over earlier_in_day as precipitation_prior_max,
        max(precipitation_last_observed_at) over earlier as precipitation_prior_observed_at,
        max(sunshine_duration_hour_max) over earlier_in_day as sunshine_duration_prior_max,
        max(sunshine_duration_last_observed_at) over earlier as sunshine_duration_prior_observed_at
    from hourly
    window
        earlier_in_day as (
            partition by station_id, measure_date order by hour_at
            rows between unbounded preceding and 1 preceding
        ),
        earlier as (
            partition by station_id order by hour_at
            rows between unbounded preceding and 1 preceding
        )
),

-- The last ten minutes of D-1, re-keyed to D. Only defined when the total of
-- D-1 came from the 00:00 sample of D.
carry as (
    select
        station_id,
        date_add(measure_date, interval 1 day) as measure_date,
        if(precipitation_total_basis = 'api_end_of_day',
           precipitation_total - coalesce(precipitation_day_max, 0), null) as precipitation_carried_in,
        if(sunshine_duration_total_basis = 'api_end_of_day',
           sunshine_duration_total - coalesce(sunshine_duration_day_max, 0), null) as sunshine_duration_carried_in
    from {{ ref('int_measurements__daily_totals') }}
),

amounts as (
    select
        w.station_id,
        w.hour_at,
        w.measure_date,
        w.precipitation_hour_max,
        w.precipitation_last_observed_at,
        w.precipitation_prior_observed_at,
        greatest(w.precipitation_hour_max, coalesce(w.precipitation_prior_max, 0))
            - coalesce(w.precipitation_prior_max, 0) as precipitation_in_day,
        if(w.has_midnight_sample, c.precipitation_carried_in, null) as precipitation_carried_in,
        w.sunshine_duration_hour_max,
        w.sunshine_duration_last_observed_at,
        w.sunshine_duration_prior_observed_at,
        greatest(w.sunshine_duration_hour_max, coalesce(w.sunshine_duration_prior_max, 0))
            - coalesce(w.sunshine_duration_prior_max, 0) as sunshine_duration_in_day,
        if(w.has_midnight_sample, c.sunshine_duration_carried_in, null) as sunshine_duration_carried_in
    from windowed w
    left join carry c using (station_id, measure_date)
),

-- Where each amount is measured from. With a carry it reaches back to the
-- previous day's last reading; otherwise no further than Taipei midnight,
-- where the cumulative starts from 0.
based as (
    select
        *,
        case
            when precipitation_in_day is null and precipitation_carried_in is null then null
            else round(coalesce(precipitation_in_day, 0) + coalesce(precipitation_carried_in, 0), 2)
        end as precipitation_sum,
        case
            when precipitation_carried_in is not null then precipitation_prior_observed_at
            else greatest(
                coalesce(precipitation_prior_observed_at, timestamp(measure_date, 'Asia/Taipei')),
                timestamp(measure_date, 'Asia/Taipei'))
        end as precipitation_measured_from,
        case
            when sunshine_duration_in_day is null and sunshine_duration_carried_in is null then null
            else round(coalesce(sunshine_duration_in_day, 0) + coalesce(sunshine_duration_carried_in, 0), 2)
        end as sunshine_duration_sum,
        case
            when sunshine_duration_carried_in is not null then sunshine_duration_prior_observed_at
            else greatest(
                coalesce(sunshine_duration_prior_observed_at, timestamp(measure_date, 'Asia/Taipei')),
                timestamp(measure_date, 'Asia/Taipei'))
        end as sunshine_duration_measured_from
    from amounts
)

select
    station_id,
    hour_at as measure_at,
    measure_date,

    precipitation_sum,
    precipitation_carried_in,
    precipitation_measured_from,
    precipitation_last_observed_at,
    if(precipitation_sum is null, null,
       coalesce(timestamp_diff(precipitation_last_observed_at, precipitation_measured_from, minute) > 60, true)
    ) as precipitation_sum_spans_gap,

    sunshine_duration_sum,
    sunshine_duration_carried_in,
    sunshine_duration_measured_from,
    sunshine_duration_last_observed_at,
    if(sunshine_duration_sum is null, null,
       coalesce(timestamp_diff(sunshine_duration_last_observed_at, sunshine_duration_measured_from, minute) > 60, true)
    ) as sunshine_duration_sum_spans_gap
from based
