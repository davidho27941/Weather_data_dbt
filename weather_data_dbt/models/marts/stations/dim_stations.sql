{{ config(materialized='table') }}

{#
    dim_stations
    ------------
    Final station dimension. One row per station_id, with all metadata
    needed by ML training datasets:

      - identity: station_id, original_station_id, new_station_id
      - classification: station_type, station_status, station_source
      - geography: county_name, town_name, latitude/longitude/altitude
      - lifecycle: start_at, end_at

    Used by every fct_measurements_* mart for station context.
#}

with unioned as (
    select * from {{ ref('int_stations__unioned') }}
),

capabilities as (
    select * from {{ ref('int_station_capabilities') }}
)

select
    station_id,
    original_station_id,
    new_station_id,
    station_name,
    station_name_en,
    station_type,
    station_status,
    station_source,                         -- 'cwa' or 'rain_fall'
    county_name,
    town_name,
    town_code,
    city_code,
    location,
    notes,
    station_altitude,
    station_longitude,
    station_latitude,
    start_at,
    end_at,
    -- Which measurements this dataset has for the station. False for
    -- stations with no observations at all. See int_station_capabilities.
    coalesce(c.has_pressure_sensor, false) as has_pressure_sensor,
    coalesce(c.has_sunshine_sensor, false) as has_sunshine_sensor,
    coalesce(c.has_uv_sensor, false)       as has_uv_sensor
from unioned
left join capabilities c using (station_id)
