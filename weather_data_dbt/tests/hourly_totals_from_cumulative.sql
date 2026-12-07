{#
    Guard for fct_measurements_hourly after its totals moved from the sum of
    10-minute windows to int_measurements__hourly_totals.

    The fact is incremental with on_schema_change='append_new_columns': rows
    outside the lookback keep the OLD window sums under the same column
    names, with NULL in the new *_sum_spans_gap columns. Mixed definitions in
    one column would not show up anywhere else.

    Fails if any row has an amount but no flag, or differs from the
    intermediate model.
    Fix: dbt build --full-refresh.
#}

select
    f.station_id,
    f.measure_at,
    f.precipitation_sum,
    t.precipitation_sum as expected_precipitation_sum,
    f.sunshine_duration_sum,
    t.sunshine_duration_sum as expected_sunshine_duration_sum
from {{ ref('fct_measurements_hourly') }} f
left join {{ ref('int_measurements__hourly_totals') }} t
    on t.station_id = f.station_id
   and t.measure_at = f.measure_at
where (f.precipitation_sum is not null and f.precipitation_sum_spans_gap is null)
   or (f.sunshine_duration_sum is not null and f.sunshine_duration_sum_spans_gap is null)
   or f.precipitation_sum is distinct from t.precipitation_sum
   or f.sunshine_duration_sum is distinct from t.sunshine_duration_sum
