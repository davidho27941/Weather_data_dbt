{#
    Guard for int_measurements__daily_totals.

    The daily, weekly and monthly precipitation / sunshine totals prefer the
    value CWA reports at Taipei 00:00 (the previous day's total), carried in
    `*_previous_day_total`. int_measurements__cleaned is incremental with
    on_schema_change='append_new_columns', so after those columns are added
    they stay NULL on every existing row until the table is fully refreshed.
    The totals would then silently fall back to the day maximum and lose
    each day's last ten minutes, with no error anywhere.

    This test fails if any Taipei 00:00 row has a cleaned cumulative (which
    staging sets to 0 only when the translated value is not NULL) but no
    carried value. Fix: dbt build --full-refresh.
#}

select
    station_id,
    measure_at,
    precipitation_daily_cumulative,
    precipitation_previous_day_total,
    sunshine_duration_daily_cumulative,
    sunshine_duration_previous_day_total
from {{ ref('int_measurements__cleaned') }}
where extract(hour from measure_at at time zone 'Asia/Taipei') = 0
  and extract(minute from measure_at at time zone 'Asia/Taipei') = 0
  and (
        (precipitation_daily_cumulative is not null and precipitation_previous_day_total is null)
     or (sunshine_duration_daily_cumulative is not null and sunshine_duration_previous_day_total is null)
  )
