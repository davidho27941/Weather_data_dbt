-- A CODiS value that is neither a measurement nor a code listed in the seed
-- codis_special_values. stg_codis_daily loads such a row with the status
-- 'unmapped' and a NULL cleaned value; this test stops the build so that
-- the new code is looked up and added to the seed rather than silently
-- treated as missing (ADR-005, point 6).
select
    station_id,
    measure_date,
    source_object,
    precipitation_raw,
    precipitation_status,
    precipitation_duration_raw,
    precipitation_duration_status,
    sunshine_duration_raw,
    sunshine_duration_status
from {{ ref('stg_codis_daily') }}
where precipitation_status = 'unmapped'
   or precipitation_duration_status = 'unmapped'
   or sunshine_duration_status = 'unmapped'
