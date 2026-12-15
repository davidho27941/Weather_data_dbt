{{ config(severity='warn') }}

-- Months in which fewer than 98% of the comparable station-days have an API
-- rainfall total that agrees with CODiS (int_measurements__daily_totals,
-- precipitation_agrees_with_codis). Over 2024-08 to 2026-12 the lowest month
-- was 98.95% (2025-07) and most were above 99.5%, so a month below 98%
-- means something changed: in the crawl, in the totals, or in CODiS.
--
-- Months with fewer than 1,000 comparable station-days are skipped: they are
-- the first days of a month, or the edges of the 2026-06 to 2026-10 outage.
--
-- A warning, not an error: the comparison is a check on our totals, and
-- CODiS is not this project's source of record (ADR-004, ADR-005).
select
    date_trunc(measure_date, month) as month,
    countif(precipitation_agrees_with_codis is not null) as comparable_station_days,
    countif(precipitation_agrees_with_codis) as agreeing_station_days,
    round(
        100 * countif(precipitation_agrees_with_codis)
            / countif(precipitation_agrees_with_codis is not null),
        2
    ) as agreeing_pct
from {{ ref('int_measurements__daily_totals') }}
group by 1
having countif(precipitation_agrees_with_codis is not null) >= 1000
   and countif(precipitation_agrees_with_codis)
       < 0.98 * countif(precipitation_agrees_with_codis is not null)
