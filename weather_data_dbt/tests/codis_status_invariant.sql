-- The four columns of each CODiS measure must tell one story (ADR-005):
--   - a cleaned value exists exactly when the status is 'valid', and then it
--     equals the source value and is not negative;
--   - the source value is NULL exactly when CODiS sent none ('json_null',
--     'not_reported');
--   - every other status has a negative source value.
{% set measures = ['precipitation', 'precipitation_duration', 'sunshine_duration'] %}

{% for m in measures %}
select
    station_id,
    measure_date,
    '{{ m }}' as measure,
    {{ m }}_raw as raw,
    {{ m }} as cleaned,
    {{ m }}_status as status
from {{ ref('stg_codis_daily') }}
where
    ({{ m }}_status = 'valid') != ({{ m }} is not null)
    or ({{ m }}_status = 'valid'
        and ({{ m }} < 0 or {{ m }} != safe_cast({{ m }}_raw as float64)))
    or ({{ m }}_status in ('json_null', 'not_reported')) != ({{ m }}_raw is null)
    or ({{ m }}_status not in ('valid', 'json_null', 'not_reported')
        and coalesce(safe_cast({{ m }}_raw as float64) >= 0, true))
    or {{ m }}_status is null
{% if not loop.last %}union all{% endif %}
{% endfor %}
