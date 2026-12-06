{{ config(materialized='table') }}

{#
    int_stations__unioned
    ---------------------

    Union of three station sources into a single station dimension, with
    origin tracking via `station_source`:

        cwa           CWA station list (richest metadata)
        rain_fall     agricultural rain-fall station list
        observations  metadata carried by the observation files themselves

    A station_id can appear in more than one source. Priority is cwa, then
    rain_fall, then observations. The third source exists because the two
    lists miss many stations that do report observations (107 of 375 in
    2026-12), which left their fact rows without coordinates.

    Whatever the winning source leaves NULL among county, town, altitude
    and coordinates is filled from the observation files.

    Output is one row per station_id, used as the input to dim_stations.
#}

with weather as (
    select
        station_id,
        'cwa' as station_source,
        station_type,
        station_name,
        station_name_en,
        county_name,
        cast(null as string) as town_name,
        cast(null as string) as town_code,
        cast(null as string) as city_code,        -- CWA does not split town_code from county_code at staging
        location,
        notes,
        original_station_id,
        new_station_id,
        station_status,
        station_altitude,
        station_longitude,
        station_latitude,
        start_at,
        end_at
    from {{ ref('stg_weather_stations') }}
),

rain_fall as (
    select
        station_id,
        'rain_fall' as station_source,
        station_type,
        station_name,
        cast(null as string) as station_name_en,
        city_name as county_name,                 -- agricultural source uses 縣市/CITY for what CWA calls county
        town_name,
        town_code,
        city_code,
        cast(null as string) as location,
        cast(null as string) as notes,
        cast(null as string) as original_station_id,
        cast(null as string) as new_station_id,
        cast(null as string) as station_status,
        cast(null as float64) as station_altitude,
        station_longitude,
        station_latitude,
        cast(null as date) as start_at,
        cast(null as date) as end_at
    from {{ ref('stg_rain_fall_stations') }}
),

observed as (
    select
        station_id,
        'observations' as station_source,
        station_type,
        station_name,
        cast(null as string) as station_name_en,
        county_name,
        town_name,
        town_code,
        county_code as city_code,                 -- same code CWA calls county, rain-fall calls city
        cast(null as string) as location,
        cast(null as string) as notes,
        cast(null as string) as original_station_id,
        cast(null as string) as new_station_id,
        cast(null as string) as station_status,
        station_altitude,
        station_longitude,
        station_latitude,
        cast(null as date) as start_at,
        cast(null as date) as end_at
    from {{ ref('stg_observation_stations') }}
),

combined as (
    select * from weather
    union all
    select * from rain_fall
    union all
    select * from observed
),

prioritized as (
    select * except(rn)
    from (
        select
            *,
            row_number() over (
                partition by station_id
                -- cwa wins over rain_fall, which wins over observations
                order by case station_source
                    when 'cwa' then 0
                    when 'rain_fall' then 1
                    else 2
                end
            ) as rn
        from combined
    )
    where rn = 1
)

select
    p.* replace (
        coalesce(p.county_name, o.county_name)             as county_name,
        coalesce(p.town_name, o.town_name)                 as town_name,
        coalesce(p.town_code, o.town_code)                 as town_code,
        coalesce(p.city_code, o.city_code)                 as city_code,
        coalesce(p.station_altitude, o.station_altitude)   as station_altitude,
        coalesce(p.station_longitude, o.station_longitude) as station_longitude,
        coalesce(p.station_latitude, o.station_latitude)   as station_latitude
    )
from prioritized p
left join observed o using (station_id)
