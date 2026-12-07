{# ----------------------------------------------------------------------------
   measurement_aggregates

   Returns the SELECT clause fragment for time-grain rollup marts. Used by
   fct_measurements_hourly / daily / weekly / monthly so the per-grain
   query stays a one-liner difference (just the TIMESTAMP_TRUNC granularity).

   Aggregations chosen:
     - avg / max / min for instantaneous measurements (temperature, pressure,
       humidity, wind speed)
     - max for peak gust (already an extreme)
     - precipitation / sunshine totals: see "Totals" below
     - max for uv_index (peak UV during the bucket)
     - per-column observation counts so consumers can detect partial buckets

   Totals (ADR-004)
   ----------------
   CWA `Precipitation` and `SunshineDuration` from O-A0003-001 are
   daily-cumulative since Asia/Taipei midnight, not 10-min windows. The
   staging layer derives 10-min amounts as `precipitation_10min_window` and
   `sunshine_duration_10min_window`. Never SUM the cumulative column itself:
   that adds running totals to running totals.

   The macro therefore emits NO bucket total. Summing the window columns
   understates: a window is NULL after any missing or sentinel observation,
   so that interval's amount is lost. Each model takes `precipitation_sum`
   and `sunshine_duration_sum` from CWA's own cumulative instead:

     hourly                  int_measurements__hourly_totals
     daily, weekly, monthly  int_measurements__daily_totals

   `precipitation_max`, `precipitation_obs_count` and `sunshine_obs_count`
   describe the 10-min window column, in every grain.

   Arguments:
     table_alias  the table alias the columns come from (default 'm').

   Usage:
       SELECT
           station_id,
           timestamp_trunc(measure_at, hour) as measure_at,
           {{ measurement_aggregates('m') }}
       FROM {{ ref('int_measurements__cleaned') }} m
       GROUP BY 1, 2
---------------------------------------------------------------------------- #}
{% macro measurement_aggregates(table_alias='m') -%}
    -- temperature
    avg({{ table_alias }}.air_temperature)        as air_temperature_avg,
    max({{ table_alias }}.air_temperature)        as air_temperature_max,
    min({{ table_alias }}.air_temperature)        as air_temperature_min,
    countif({{ table_alias }}.air_temperature is not null) as air_temperature_obs_count,

    -- pressure (manned stations only)
    avg({{ table_alias }}.air_pressure)           as air_pressure_avg,
    max({{ table_alias }}.air_pressure)           as air_pressure_max,
    min({{ table_alias }}.air_pressure)           as air_pressure_min,
    countif({{ table_alias }}.air_pressure is not null) as air_pressure_obs_count,

    -- humidity
    avg({{ table_alias }}.relative_humidity)      as relative_humidity_avg,
    max({{ table_alias }}.relative_humidity)      as relative_humidity_max,
    min({{ table_alias }}.relative_humidity)      as relative_humidity_min,
    countif({{ table_alias }}.relative_humidity is not null) as relative_humidity_obs_count,

    -- wind
    avg({{ table_alias }}.wind_speed)             as wind_speed_avg,
    max({{ table_alias }}.wind_speed)             as wind_speed_max,
    max({{ table_alias }}.peak_gust_speed)        as peak_gust_speed_max,

    -- precipitation: derived 10-min window column (per ADR-004). No SUM
    -- here; see "Totals" above.
    max({{ table_alias }}.precipitation_10min_window)          as precipitation_max,
    countif({{ table_alias }}.precipitation_10min_window is not null) as precipitation_obs_count,

    -- sunshine: same treatment as precipitation. Unit is HOURS.
    countif({{ table_alias }}.sunshine_duration_10min_window is not null) as sunshine_obs_count,

    -- uv (peak intensity during the bucket)
    max({{ table_alias }}.uv_index)               as uv_index_max,

    -- bucket coverage
    count(*)                                      as observation_count
{%- endmacro %}
