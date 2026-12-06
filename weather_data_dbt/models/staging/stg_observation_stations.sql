{{ config(materialized='view') }}

{#
    stg_observation_stations
    ------------------------

    Station metadata as carried by the O-A0003-001 observation files
    themselves (GeoInfo): one row per station_id, attributes from the
    latest observation loaded. Maintained by infra/bq/daily_load.sql.

    Why it exists: the two station-list sources (CWA station list,
    agricultural rain-fall list) do not cover every station that reports
    observations — 107 of 375 were missing in 2026-12, so their fact rows
    had no coordinates. This source covers every station whose raw files
    are still in the bucket.

    Coordinates are WGS84.
#}

with bronze as (
    select * from {{ source('weather_raw', 'observation_stations') }}
),

codis as (
    select station_id, codis_attribute from {{ ref('codis_station_attributes') }}
)

select
    station_id,
    {{ station_type_label('codis.codis_attribute', 'station_id') }} as station_type,
    station_name,
    county_name,
    county_code,
    town_name,
    town_code,
    station_altitude,
    station_latitude,
    station_longitude,
    first_observed_at,
    last_observed_at
from bronze
left join codis using (station_id)
