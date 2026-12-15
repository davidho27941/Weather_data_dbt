{{
    config(
        materialized='table',
        cluster_by=['station_id'],
    )
}}

{#
    stg_codis_daily
    ---------------
    CODiS daily reports (Central Weather Administration,
    https://codis.cwa.gov.tw/), one row per station and Asia/Taipei day, with
    rain, rain duration and sunshine taken out of the day's payload.

    CODiS puts things other than measurements in these fields: negative
    numbers that are codes (-9.8 is "trace"), JSON null, and for some station
    types no field at all. Nothing of that is thrown away (ADR-005). Each
    measure has four columns:

        <measure>_raw      the value as CODiS sent it, as text ('-9.8');
                           NULL only when CODiS sent no value
        <measure>          the measurement; NULL unless the status is 'valid'
        <measure>_status   valid | trace | fault | unknown | accumulated_later
                           | json_null | not_reported | unmapped
        <measure>_flag     CODiS's companion field (key + 'f'), unchanged

    Codes are translated by joining to the seed codis_special_values, which
    also records where each meaning comes from. A negative value the seed does
    not list gets the status 'unmapped' and fails the test
    codis_special_values_all_mapped.

    'fault' is CODiS's label (it displays X). For some stations every day is
    a fault for a measure, which more likely means the station does not
    measure it. That is an inference, so it is not a status:
    <measure>_station_ever_valid says whether the station has any valid day
    for the measure in the reports loaded so far.

    The flag's meaning is not documented by CODiS. It is an integer from 0 to
    24, probably the number of hours of the day without a value. It is passed
    through and not used to decide anything.

    A table, unlike the other staging models, so that the JSON payload (about
    1 GB) is parsed once per build and not once per query.
#}

{%- set measures = [
    {'name': 'precipitation',          'path': 'payload.Precipitation.Accumulation',  'flag_path': 'payload.Precipitation.Accumulationf'},
    {'name': 'precipitation_duration', 'path': 'payload.PrecipitationDuration.Total', 'flag_path': 'payload.PrecipitationDuration.Totalf'},
    {'name': 'sunshine_duration',      'path': 'payload.SunshineDuration.Total',      'flag_path': 'payload.SunshineDuration.Totalf'},
] -%}

with bronze as (
    select * from {{ source('weather_raw', 'codis_daily') }}
),

special_values as (
    select
        element,
        safe_cast(raw_value as numeric) as code,
        status
    from {{ ref('codis_special_values') }}
),

-- json_type tells the three "no number" cases apart: a missing key gives SQL
-- NULL, a JSON null gives 'null'. json_value alone returns NULL for both.
extracted as (
    select
        station_id,
        stn_type,
        report_month,
        data_date as measure_date,
        ingested_at,
        source_object,
        {%- for m in measures %}
        json_type({{ m.path }})                         as {{ m.name }}_json_type,
        json_value({{ m.path }})                        as {{ m.name }}_raw,
        safe_cast(json_value({{ m.path }}) as numeric)  as {{ m.name }}_number,
        safe_cast(json_value({{ m.flag_path }}) as int64) as {{ m.name }}_flag
        {{- "," if not loop.last }}
        {%- endfor %}
    from bronze
),

translated as (
    select
        e.station_id,
        e.stn_type,
        e.report_month,
        e.measure_date,
        e.ingested_at,
        e.source_object,
        {%- for m in measures %}
        e.{{ m.name }}_raw,
        e.{{ m.name }}_number,
        case
            when e.{{ m.name }}_json_type is null then 'not_reported'
            when e.{{ m.name }}_json_type = 'null' then 'json_null'
            when e.{{ m.name }}_number >= 0 then 'valid'
            when sv_{{ m.name }}.status is not null then sv_{{ m.name }}.status
            else 'unmapped'
        end as {{ m.name }}_status,
        e.{{ m.name }}_flag
        {{- "," if not loop.last }}
        {%- endfor %}
    from extracted e
    {%- for m in measures %}
    left join special_values sv_{{ m.name }}
        on sv_{{ m.name }}.element = '{{ m.name }}'
       and sv_{{ m.name }}.code = e.{{ m.name }}_number
    {%- endfor %}
)

select
    station_id,
    stn_type,
    measure_date,
    report_month,
    ingested_at,
    source_object,
    {%- for m in measures %}

    {{ m.name }}_raw,
    if({{ m.name }}_status = 'valid', cast({{ m.name }}_number as float64), null) as {{ m.name }},
    {{ m.name }}_status,
    {{ m.name }}_flag,
    logical_or({{ m.name }}_status = 'valid') over (partition by station_id)
        as {{ m.name }}_station_ever_valid
    {{- "," if not loop.last }}
    {%- endfor %}
from translated
