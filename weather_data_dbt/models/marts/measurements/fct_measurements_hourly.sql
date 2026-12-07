{{
    config(
        materialized='incremental',
        incremental_strategy='merge',
        unique_key=['station_id', 'measure_at'],
        partition_by={'field': 'measure_at', 'data_type': 'timestamp', 'granularity': 'day'},
        cluster_by=['station_id', 'station_type'],
        on_schema_change='append_new_columns',
    )
}}

{#
    fct_measurements_hourly
    -----------------------
    Hourly rollup of weather observations: one row per (station_id,
    floor(measure_at, hour)). Each numeric field has avg/max/min plus
    observation counts so consumers can detect partial buckets.

    precipitation_sum and sunshine_duration_sum come from
    int_measurements__hourly_totals (differences of CWA's daily cumulative),
    not from summing the 10-minute windows. See that model and ADR-004.

    Re-scans the last `measurements_lookback_days` of source data on each
    incremental run; MERGEs the resulting buckets so partial hours from
    the previous run get overwritten with the now-complete data.
#}

with measurements as (
    select * from {{ ref('int_measurements__cleaned') }}

    {% if is_incremental() %}
    where measure_at >= timestamp_sub(
        (select coalesce(max(measure_at), timestamp('1970-01-01')) from {{ this }}),
        interval {{ var('measurements_lookback_days') }} day
    )
    {% endif %}
),

bucketed as (
    select
        station_id,
        timestamp_trunc(measure_at, hour) as measure_at,
        {{ measurement_aggregates('measurements') }}
    from measurements
    group by station_id, timestamp_trunc(measure_at, hour)
),

stations as (
    select * from {{ ref('dim_stations') }}
),

-- int_measurements__hourly_totals is a full table keyed on the same
-- (station_id, hour); the join restricts it to the buckets rebuilt here.
totals as (
    select
        station_id,
        measure_at,
        precipitation_sum,
        precipitation_sum_spans_gap,
        sunshine_duration_sum,
        sunshine_duration_sum_spans_gap
    from {{ ref('int_measurements__hourly_totals') }}
)

select
    b.station_id,
    b.measure_at,

    -- station context
    s.station_name,
    s.station_type,
    s.county_name,
    s.town_name,
    s.station_altitude,
    s.station_longitude,
    s.station_latitude,

    -- aggregates
    b.air_temperature_avg, b.air_temperature_max, b.air_temperature_min, b.air_temperature_obs_count,
    b.air_pressure_avg, b.air_pressure_max, b.air_pressure_min, b.air_pressure_obs_count,
    b.relative_humidity_avg, b.relative_humidity_max, b.relative_humidity_min, b.relative_humidity_obs_count,
    b.wind_speed_avg, b.wind_speed_max, b.peak_gust_speed_max,
    t.precipitation_sum, t.precipitation_sum_spans_gap, b.precipitation_max, b.precipitation_obs_count,
    t.sunshine_duration_sum, t.sunshine_duration_sum_spans_gap, b.sunshine_obs_count,
    b.uv_index_max,
    b.observation_count
from bucketed b
left join stations s using (station_id)
left join totals t
    on t.station_id = b.station_id
   and t.measure_at = b.measure_at
