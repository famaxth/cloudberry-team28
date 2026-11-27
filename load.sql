\set ON_ERROR_STOP on

SELECT current_user AS connected_user, current_database() AS connected_database;
SELECT 1 / ((current_user = :'team' AND current_database() = 'idp')::integer) AS connection_ok;

BEGIN;

SELECT pg_advisory_xact_lock(hashtext(:'team'), hashtext(:'taxi'));

DROP EXTERNAL TABLE IF EXISTS :"team".:"ext";
CREATE EXTERNAL TABLE :"team".:"ext" (
    pickup_day date,
    pickup_zone_id integer,
    passenger_count numeric,
    trip_distance numeric,
    amount_cents bigint,
    vendor_id text,
    pickup_at timestamp,
    dropoff_at timestamp
)
LOCATION (:'gpfdist_uri')
FORMAT 'CSV' (HEADER);

SELECT count(*) AS external_rows FROM :"team".:"ext" \gset
SELECT :source_rows::bigint AS csv_rows, :csv_bytes::bigint AS csv_bytes,
       :external_rows::bigint AS external_rows;
SELECT 1 / ((:source_rows > 0 AND :external_rows = :source_rows)::integer) AS external_count_ok;

CREATE TABLE IF NOT EXISTS :"team".:"taxi" (
    LIKE :"team".:"ext"
)
DISTRIBUTED BY (pickup_at);

TRUNCATE TABLE :"team".:"taxi";

INSERT INTO :"team".:"taxi"
SELECT * FROM :"team".:"ext";

SELECT count(*) AS loaded_rows FROM :"team".:"taxi" \gset
SELECT :loaded_rows::bigint AS loaded_rows;
SELECT 1 / ((:loaded_rows = :source_rows)::integer) AS loaded_count_ok;

SELECT gp_segment_id AS segment_id, count(*) AS trip_count
FROM :"team".:"taxi"
GROUP BY gp_segment_id
ORDER BY gp_segment_id;

WITH segment_counts AS (
    SELECT gp_segment_id, count(*) AS trip_count
    FROM :"team".:"taxi"
    GROUP BY gp_segment_id
)
SELECT round(max(trip_count)::numeric / min(trip_count), 3) AS skew_ratio,
       1 / ((array_agg(gp_segment_id ORDER BY gp_segment_id) = ARRAY[0, 1]
             AND max(trip_count) <= 2 * min(trip_count))::integer) AS distribution_ok
FROM segment_counts;

ANALYZE :"team".:"taxi";

SELECT extract(hour FROM pickup_at)::integer AS pickup_hour,
       count(*) AS trip_count,
       round(avg(trip_distance), 2) AS avg_distance,
       round(sum(amount_cents) / 100.0, 2) AS revenue
FROM :"team".:"taxi"
WHERE pickup_at IS NOT NULL
GROUP BY 1
ORDER BY 1;

SELECT format('z.%I', a.attname) AS zone_id
FROM pg_catalog.pg_attribute AS a
WHERE a.attrelid = 'public.taxi_zones'::regclass AND a.attnum > 0 AND NOT a.attisdropped
  AND lower(replace(a.attname, '_', '')) IN ('locationid', 'zoneid', 'pickupzoneid')
ORDER BY (lower(replace(a.attname, '_', '')) = 'locationid') DESC, a.attnum
LIMIT 1
\gset

SELECT format('z.%I', a.attname) AS zone_name
FROM pg_catalog.pg_attribute AS a
WHERE a.attrelid = 'public.taxi_zones'::regclass AND a.attnum > 0 AND NOT a.attisdropped
  AND lower(replace(a.attname, '_', '')) IN ('zone', 'zonename')
ORDER BY (lower(a.attname) = 'zone') DESC, a.attnum
LIMIT 1
\gset

SELECT t.pickup_zone_id AS pickup_location_id, :zone_name AS pickup_zone,
       count(*) AS trip_count, round(sum(t.amount_cents) / 100.0, 2) AS revenue
FROM :"team".:"taxi" AS t
JOIN public.taxi_zones AS z ON t.pickup_zone_id = :zone_id::integer
GROUP BY 1, 2
ORDER BY trip_count DESC, pickup_location_id
LIMIT 10;

DROP TABLE IF EXISTS :"team".:"daily";
CREATE TABLE :"team".:"daily" AS
SELECT pickup_day,
       count(*) AS trip_count,
       round(sum(amount_cents) / 100.0, 2) AS revenue,
       round(avg(trip_distance), 2) AS avg_distance
FROM :"team".:"taxi"
GROUP BY 1
DISTRIBUTED BY (pickup_day);

ANALYZE :"team".:"daily";

SELECT * FROM :"team".:"daily" ORDER BY pickup_day;
SELECT 1 / ((sum(trip_count) = :loaded_rows)::integer) AS daily_count_ok
FROM :"team".:"daily";

SELECT c.relname AS table_name, s.sotdsize AS table_bytes
FROM gp_toolkit.gp_size_of_table_disk AS s
JOIN pg_catalog.pg_class AS c ON c.oid = s.sotdoid
JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
WHERE n.nspname = :'team' AND c.relname IN (:'taxi', :'daily')
ORDER BY c.relname;

DROP EXTERNAL TABLE :"team".:"ext";
SELECT to_regclass(format('%I.%I', :'team', :'ext')) IS NULL AS external_table_removed;

COMMIT;
