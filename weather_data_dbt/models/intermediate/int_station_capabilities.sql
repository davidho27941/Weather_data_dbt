{{ config(materialized='table') }}

{#
    int_station_capabilities
    ------------------------

    Which measurements each station actually delivers in this dataset.
    One row per station_id that has observations.

        has_pressure_sensor   at least one valid air_pressure value, ever
        has_sunshine_sensor   at least one valid sunshine duration value, ever
        has_uv_sensor         at least one valid uv_index value, ever

    "Valid" means not a sentinel: the cleaned column is not NULL.

    These used to be `station_id starts with '46'` for all three. That was
    wrong for six of the 33 such stations:

      - 鞍部, 阿里山, 玉山, 日月潭: never a pressure value. The API field is
        sea-level pressure, and CWA does not give one for stations above
        762 m (CODiS Readme, special note 1: expressed as geopotential
        height instead). The stations do have barometers.
      - 東沙島, 南沙島: never a sunshine or UV value.

    So read the flags as "this dataset has values of this kind for the
    station", not as an inventory of instruments. A sensor that was broken
    for the station's whole history is indistinguishable from no sensor.

    Recomputed in full on every build: three columns of the cleaned
    observations, grouped by station.
#}

select
    station_id,
    countif(air_pressure is not null) > 0                        as has_pressure_sensor,
    countif(sunshine_duration_daily_cumulative is not null) > 0  as has_sunshine_sensor,
    countif(uv_index is not null) > 0                            as has_uv_sensor
from {{ ref('int_measurements__cleaned') }}
group by station_id
