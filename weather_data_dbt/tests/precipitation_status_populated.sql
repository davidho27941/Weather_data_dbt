{#
    Guard for the lineage columns in int_measurements__daily_totals.

    `precipitation_status` decides whether a row counts as "rain was
    observed" for *_last_valid_at and *_total_is_lower_bound.
    int_measurements__cleaned is incremental with
    on_schema_change='append_new_columns', so a newly added column is NULL on
    every existing row until the table is fully refreshed; the flags would
    then quietly mark almost every day as a lower bound.

    Fails if any row has a raw precipitation value but no status.
    Fix: dbt build --full-refresh.
#}

select
    station_id,
    measure_at,
    precipitation_daily_cumulative_raw,
    precipitation_status
from {{ ref('int_measurements__cleaned') }}
where precipitation_daily_cumulative_raw is not null
  and precipitation_status is null
