-- ============================================================================
-- Bronze load for the CODiS daily reports (ADR-005).
--
-- Rebuilds `weather_raw.codis_daily` from the transient table
-- `codis_reports_staging`, which codis_load.sh has just loaded with every
-- object under gs://<bucket>/codis_daily/. One stored object is one station
-- and month; this script splits it into one row per station and day.
--
-- Bronze keeps the day's object whole, in `payload`, and translates nothing:
-- CODiS's special values (-9.8, -9999.5, -99.5 ...) are still in there. The
-- other columns only say where the row came from.
--
-- A full rebuild rather than a MERGE: the table is small (about 5,600 rows a
-- month), a report that is fetched again replaces its object, and a rebuild
-- cannot leave rows behind from an object that no longer exists.
--
-- Parameters:
--   @dataset  STRING  target dataset; empty means weather_raw
--   @bucket   STRING  bucket the objects were loaded from; only used to
--                     write `source_object`
-- ============================================================================

DECLARE project_id STRING DEFAULT 'side-project-staging';
DECLARE dataset    STRING DEFAULT IFNULL(NULLIF(@dataset, ''), 'weather_raw');
DECLARE bucket     STRING DEFAULT IFNULL(NULLIF(@bucket, ''), 'side-project-weather-data');
DECLARE bad_reports INT64;
DECLARE duplicate_days INT64;

-- ----------------------------------------------------------------------------
-- 1. Refuse anything that is not "one station, one list of days". The crawler
--    stores only successful, non-empty reports, so each of these is a sign
--    that CODiS changed its response.
-- ----------------------------------------------------------------------------
EXECUTE IMMEDIATE FORMAT("""
  SELECT COUNT(*)
  FROM `%s.%s.codis_reports_staging`
  WHERE IFNULL(ARRAY_LENGTH(JSON_QUERY_ARRAY(response, '$.data')), 0) != 1
     OR IFNULL(JSON_VALUE(response, '$.data[0].StationID'), '') != station_id
     OR IFNULL(ARRAY_LENGTH(JSON_QUERY_ARRAY(response, '$.data[0].dts')), 0) = 0
""", project_id, dataset) INTO bad_reports;

IF bad_reports > 0 THEN
  RAISE USING MESSAGE = FORMAT(
    '%d CODiS report(s) do not hold exactly one station with at least one day; codis_daily was left unchanged',
    bad_reports);
END IF;

EXECUTE IMMEDIATE FORMAT("""
  SELECT COUNT(*) FROM (
    SELECT r.station_id, JSON_VALUE(d, '$.DataDate') AS data_date
    FROM `%s.%s.codis_reports_staging` AS r,
         UNNEST(JSON_QUERY_ARRAY(r.response, '$.data[0].dts')) AS d
    GROUP BY 1, 2
    HAVING COUNT(*) > 1 OR data_date IS NULL
  )
""", project_id, dataset) INTO duplicate_days;

IF duplicate_days > 0 THEN
  RAISE USING MESSAGE = FORMAT(
    '%d station-day(s) appear more than once, or have no DataDate, in the CODiS reports; codis_daily was left unchanged',
    duplicate_days);
END IF;

-- ----------------------------------------------------------------------------
-- 2. One row per station and day. `payload` is the day's object as stored.
--    DataDate is a local (Asia/Taipei) timestamp at midnight, e.g.
--    "2026-11-01T00:00:00"; its date part is the day the row describes.
-- ----------------------------------------------------------------------------
EXECUTE IMMEDIATE FORMAT("""
  CREATE OR REPLACE TABLE `%s.%s.codis_daily`
  PARTITION BY DATE_TRUNC(data_date, MONTH)
  CLUSTER BY station_id
  OPTIONS (description = 'CODiS daily reports, one row per station and day, each day object kept whole in payload. Source: Central Weather Administration, https://codis.cwa.gov.tw/. Rebuilt from gs://%s/codis_daily/ by infra/bq/codis_load.sh. See docs/decisions/005.')
  AS
  SELECT
    r.station_id,
    r.stn_type,
    r.month                                             AS report_month,
    DATE(SUBSTR(JSON_VALUE(d, '$.DataDate'), 1, 10))    AS data_date,
    r.ingested_at,
    FORMAT('gs://%s/codis_daily/%%s/%%s.json', r.month, r.station_id) AS source_object,
    d                                                   AS payload
  FROM `%s.%s.codis_reports_staging` AS r,
       UNNEST(JSON_QUERY_ARRAY(r.response, '$.data[0].dts')) AS d
""", project_id, dataset, bucket, bucket, project_id, dataset);

EXECUTE IMMEDIATE FORMAT("""
  DROP TABLE IF EXISTS `%s.%s.codis_reports_staging`
""", project_id, dataset);

EXECUTE IMMEDIATE FORMAT("""
  SELECT COUNT(*) AS station_days, COUNT(DISTINCT station_id) AS stations,
         MIN(data_date) AS first_day, MAX(data_date) AS last_day
  FROM `%s.%s.codis_daily`
""", project_id, dataset);
