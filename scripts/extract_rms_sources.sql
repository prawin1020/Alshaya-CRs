/* =============================================================================
   extract_rms_sources.sql

   Read-only. Pulls the RMS package source needed to mirror how RMS costs a
   shipment line (ADJUST_SHORTAGE) and its up-charges.

   The read-only user only sees a package BODY with DEBUG on it (EXECUTE shows
   the spec only). If the body comes back empty, ask for:
     GRANT DEBUG ON RMS01.UP_CHARGE_SQL             TO <ro_user>;
     GRANT DEBUG ON RMS01.STOCK_ORDER_RECONCILE_SQL TO <ro_user>;
     GRANT DEBUG ON RMS01.CURRENCY_SQL              TO <ro_user>;
   or run it from any login that can see RMS01 source (e.g. DEV).

   SQL Developer: F5, then save Script Output to a file and commit it.
   ============================================================================= */

SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 4000
SET FEEDBACK OFF

/* S1. Which of the packages and bodies are visible */
SELECT owner || '.' || name || ' ' || type || ' lines=' || COUNT(*)
  FROM all_source
 WHERE name IN ('UP_CHARGE_SQL', 'STOCK_ORDER_RECONCILE_SQL', 'CURRENCY_SQL')
 GROUP BY owner, name, type
 ORDER BY owner, name, type;

/* S2. UP_CHARGE_SQL spec and body (whole package) */
SELECT RTRIM(text, CHR(10))
  FROM all_source
 WHERE name = 'UP_CHARGE_SQL'
 ORDER BY owner, DECODE(type, 'PACKAGE', 1, 2), line;

/* S3. STOCK_ORDER_RECONCILE_SQL spec and body (ADJUST_SHORTAGE is in here) */
SELECT RTRIM(text, CHR(10))
  FROM all_source
 WHERE name = 'STOCK_ORDER_RECONCILE_SQL'
 ORDER BY owner, DECODE(type, 'PACKAGE', 1, 2), line;

/* S4. CURRENCY_SQL spec only (parameter order of CONVERT / CONVERT_BY_LOCATION) */
SELECT RTRIM(text, CHR(10))
  FROM all_source
 WHERE name = 'CURRENCY_SQL'
   AND type = 'PACKAGE'
 ORDER BY owner, line;
