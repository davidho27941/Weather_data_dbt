-- ============================================================================
-- Daily ongoing bronze load for weather observations.
--
-- MERGEs one day of crawler JSON, already loaded into the transient table
-- `observations_daily_staging`, into the partitioned bronze observations
-- table, upserts `observation_stations` (station metadata carried by the same
-- files), then drops the staging table. Idempotent on (station_id, measure_at).
--
-- The staging table is loaded by daily_load.sh with `bq load` and the
-- explicit schema in schemas/observations.json. Do NOT load it with schema
-- autodetect: CWA sends every value as a JSON string, and autodetect turns
-- the numeric-looking ones into numbers. That dropped the leading zero of
-- county/town codes ("09007" -> 9007) and rewrote measurement strings
-- ("2.0" -> "2") for everything loaded between 2026-05-09 and the fix.
--
-- Parameter:
--   @target_date  STRING  YYYY-MM-DD. If empty/null, defaults to yesterday
--                         in Asia/Taipei.
--
-- Invocation:
--   1. Ad-hoc: run the daily_load.sh wrapper, which loads the staging
--      table and then runs this script. Running this file on its own only
--      works if the staging table already exists.
--
--   2. Production: Cloud Run Job `bronze-daily-load`, scheduled by Cloud
--      Scheduler at cron `0 2 * * *` Asia/Taipei. The container image
--      built from infra/bq/Dockerfile bakes in this SQL plus daily_load.sh,
--      and runs as the `bronze-loader@…` service account. See
--      [infra/bq/README.md] for deployment + IAM steps.
--
-- Project / dataset are hard-coded here because BQ scripting does not
-- support `${VAR}` shell-style interpolation. Edit the constants at the top
-- of the script if your environment differs (and the matching defaults in
-- daily_load.sh).
-- ============================================================================

DECLARE project_id STRING DEFAULT 'side-project-staging';
DECLARE dataset    STRING DEFAULT 'weather_raw';

DECLARE target_date STRING;
SET target_date = IFNULL(
  NULLIF(@target_date, ''),
  FORMAT_DATE('%Y-%m-%d', DATE_SUB(CURRENT_DATE('Asia/Taipei'), INTERVAL 1 DAY))
);

-- @target_date is kept for the log line and for callers that pass it; the
-- day being merged is whatever daily_load.sh loaded into the staging table.
SELECT FORMAT('Merging staging table for %s', target_date) AS step;

-- ----------------------------------------------------------------------------
-- 1. MERGE flattened observations into the bronze table.
--    Idempotent on (station_id, measure_at). Late-arriving snapshots from
--    re-runs of the same day collapse into a single row.
--
--    The crawler runs every 10 minutes and writes a separate JSON file per
--    snapshot, but CWA reports observations on the wall-clock 10-minute
--    boundary. Two consecutive crawler files routinely contain the same
--    station_id × measure_at row, so the flattened source has duplicates
--    on the MERGE join key. BQ's MERGE refuses to apply a non-deterministic
--    UPDATE; we dedup with ROW_NUMBER, keeping the row with the latest
--    ingest_at (= the freshest crawler snapshot).
-- ----------------------------------------------------------------------------
EXECUTE IMMEDIATE FORMAT("""
  MERGE `%s.%s.observations` AS target
  USING (
    SELECT * EXCEPT(_dedup_rn) FROM (
      SELECT
        station.StationId    AS station_id,
        station.StationName  AS station_name,

        -- Measurement fields are STRING in the bronze observations target
        -- (per infra/bq/schemas/observations.json — preserves CWA sentinels
        -- 'X' / 'T' / '-99' / '-98' / '990'). The staging table is loaded
        -- with that same schema, so these are already STRING and hold CWA's
        -- literal text; the CASTs are no-ops kept as a guard against the
        -- staging table ever being loaded another way.
        CAST(station.WeatherElement.AirTemperature                      AS STRING) AS air_temperature,
        CAST(station.WeatherElement.AirPressure                         AS STRING) AS air_pressure,
        CAST(station.WeatherElement.RelativeHumidity                    AS STRING) AS relative_humidity,
        CAST(station.WeatherElement.WindSpeed                           AS STRING) AS wind_speed,
        CAST(station.WeatherElement.WindDirection                       AS STRING) AS wind_direction,
        CAST(station.WeatherElement.GustInfo.PeakGustSpeed              AS STRING) AS peak_gust_speed,
        CAST(station.WeatherElement.GustInfo.Occurred_at.WindDirection  AS STRING) AS wind_direction_gust,
        CAST(station.WeatherElement.Now.Precipitation                   AS STRING) AS precipitation,
        CAST(station.WeatherElement.SunshineDuration                    AS STRING) AS sunshine_duration_10min,
        CAST(station.WeatherElement.UVIndex                             AS STRING) AS uv_index,

        station.WeatherElement.Weather                             AS weather_status,
        station.WeatherElement.VisibilityDescription               AS visibility,

        station.GeoInfo.CountyName                                 AS county_name,
        CAST(station.GeoInfo.CountyCode                            AS STRING) AS county_code,
        station.GeoInfo.TownName                                   AS town_name,
        CAST(station.GeoInfo.TownCode                              AS STRING) AS town_code,
        station.GeoInfo.StationAltitude                            AS station_altitude,

        -- ObsTime.DateTime in source is ISO-8601 with offset; the schema
        -- declares it TIMESTAMP. Use directly.
        station.ObsTime.DateTime                                   AS measure_at,
        DATE(station.ObsTime.DateTime, 'Asia/Taipei')              AS measure_date,
        PARSE_TIMESTAMP('%%Y-%%m-%%d_%%H_%%M', ingested_at)        AS ingest_at,
        'new'                                                      AS ingest_source,

        CASE
          WHEN STARTS_WITH(station.StationId, '46') THEN '有人站'
          WHEN STARTS_WITH(station.StationId, 'C0')
            OR STARTS_WITH(station.StationId, 'C1') THEN '自動站'
          ELSE '農業雨量站'
        END AS station_type,

        ROW_NUMBER() OVER (
          PARTITION BY station.StationId, station.ObsTime.DateTime
          ORDER BY PARSE_TIMESTAMP('%%Y-%%m-%%d_%%H_%%M', ingested_at) DESC NULLS LAST
        ) AS _dedup_rn
      FROM `%s.%s.observations_daily_staging`,
      UNNEST(records.Station) AS station
    )
    WHERE _dedup_rn = 1
  ) AS source
  ON  target.station_id = source.station_id
  AND target.measure_at = source.measure_at
  WHEN MATCHED THEN UPDATE SET
    station_name             = source.station_name,
    air_temperature          = source.air_temperature,
    air_pressure             = source.air_pressure,
    relative_humidity        = source.relative_humidity,
    wind_speed               = source.wind_speed,
    wind_direction           = source.wind_direction,
    peak_gust_speed          = source.peak_gust_speed,
    wind_direction_gust      = source.wind_direction_gust,
    precipitation            = source.precipitation,
    sunshine_duration_10min  = source.sunshine_duration_10min,
    uv_index                 = source.uv_index,
    weather_status           = source.weather_status,
    visibility               = source.visibility,
    county_name              = source.county_name,
    county_code              = source.county_code,
    town_name                = source.town_name,
    town_code                = source.town_code,
    station_altitude         = source.station_altitude,
    measure_date             = source.measure_date,
    ingest_at                = source.ingest_at,
    ingest_source            = source.ingest_source,
    station_type             = source.station_type
  WHEN NOT MATCHED THEN INSERT ROW;
""", project_id, dataset, project_id, dataset);

-- ----------------------------------------------------------------------------
-- 2. Upsert station metadata carried by the observation files.
--
--    Every observation file repeats each station's name, county, town,
--    altitude and coordinates (GeoInfo). The station-list endpoints the
--    crawler also stores do not cover every station that reports here
--    (107 of 375 were missing from dim_stations in 2026-12, so their rows
--    had no latitude/longitude). This table is the station list as seen in
--    the observations themselves: one row per station_id, attributes from
--    the most recent observation loaded.
--
--    Coordinates are the WGS84 pair; the files also carry TWD67.
--    Out-of-order backfills are safe: attributes only move forward in time,
--    first/last_observed_at only widen.
-- ----------------------------------------------------------------------------
EXECUTE IMMEDIATE FORMAT("""
  CREATE TABLE IF NOT EXISTS `%s.%s.observation_stations` (
    station_id         STRING NOT NULL,
    station_name       STRING,
    county_name        STRING,
    county_code        STRING,
    town_name          STRING,
    town_code          STRING,
    station_altitude   FLOAT64,
    station_latitude   FLOAT64,
    station_longitude  FLOAT64,
    first_observed_at  TIMESTAMP,
    last_observed_at   TIMESTAMP
  )
  OPTIONS (description = 'Station metadata as carried by the O-A0003-001 observation files (GeoInfo). One row per station_id, attributes from the latest observation loaded. Maintained by infra/bq/daily_load.sql.');
""", project_id, dataset);

EXECUTE IMMEDIATE FORMAT("""
  MERGE `%s.%s.observation_stations` AS target
  USING (
    SELECT
      station.StationId                                   AS station_id,
      ARRAY_AGG(STRUCT(
        station.StationName             AS station_name,
        station.GeoInfo.CountyName      AS county_name,
        station.GeoInfo.CountyCode      AS county_code,
        station.GeoInfo.TownName        AS town_name,
        station.GeoInfo.TownCode        AS town_code,
        station.GeoInfo.StationAltitude AS station_altitude,
        (SELECT c.StationLatitude  FROM UNNEST(station.GeoInfo.Coordinates) c
          WHERE c.CoordinateName = 'WGS84' LIMIT 1) AS station_latitude,
        (SELECT c.StationLongitude FROM UNNEST(station.GeoInfo.Coordinates) c
          WHERE c.CoordinateName = 'WGS84' LIMIT 1) AS station_longitude
      ) ORDER BY station.ObsTime.DateTime DESC LIMIT 1)[OFFSET(0)] AS latest,
      MIN(station.ObsTime.DateTime)                       AS first_observed_at,
      MAX(station.ObsTime.DateTime)                       AS last_observed_at
    FROM `%s.%s.observations_daily_staging`,
    UNNEST(records.Station) AS station
    WHERE station.StationId IS NOT NULL
      AND station.ObsTime.DateTime IS NOT NULL
    GROUP BY station.StationId
  ) AS source
  ON target.station_id = source.station_id
  WHEN MATCHED AND source.last_observed_at >= target.last_observed_at THEN UPDATE SET
    station_name      = source.latest.station_name,
    county_name       = source.latest.county_name,
    county_code       = source.latest.county_code,
    town_name         = source.latest.town_name,
    town_code         = source.latest.town_code,
    station_altitude  = source.latest.station_altitude,
    station_latitude  = source.latest.station_latitude,
    station_longitude = source.latest.station_longitude,
    first_observed_at = LEAST(target.first_observed_at, source.first_observed_at),
    last_observed_at  = source.last_observed_at
  WHEN MATCHED THEN UPDATE SET
    first_observed_at = LEAST(target.first_observed_at, source.first_observed_at)
  WHEN NOT MATCHED THEN INSERT (
    station_id, station_name, county_name, county_code, town_name, town_code,
    station_altitude, station_latitude, station_longitude,
    first_observed_at, last_observed_at
  ) VALUES (
    source.station_id, source.latest.station_name, source.latest.county_name,
    source.latest.county_code, source.latest.town_name, source.latest.town_code,
    source.latest.station_altitude, source.latest.station_latitude,
    source.latest.station_longitude, source.first_observed_at, source.last_observed_at
  );
""", project_id, dataset, project_id, dataset);

-- ----------------------------------------------------------------------------
-- 3. Drop the daily staging table — it is a build artifact, not data.
-- ----------------------------------------------------------------------------
EXECUTE IMMEDIATE FORMAT("""
  DROP TABLE IF EXISTS `%s.%s.observations_daily_staging`;
""", project_id, dataset);
