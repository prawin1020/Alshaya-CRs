/* =============================================================================
   extract_ship_cost_context.sql

   Pulls together everything needed to review the ALS-INT CI ship cost package:
     1. Package spec and body source
     2. Every object the package references (tables, views, synonyms, packages)
     3. Columns, primary/unique keys and indexes of the referenced tables
     4. Text of the referenced views
     5. Any column whose name contains BRAND (to find where brand comes from)
     6. Cross-ref table: sample rows and locations repeated across brands
     7. One sample shipment: SHIPMENT, SHIPSKU, TSFHEAD, TSFDETAIL, WH/STORE,
        plus a check that shows how far the TSFDETAIL join inflates quantity

   Run in SQL*Plus or SQLcl (SQL Developer: Run Script, F5) as a user that can
   see the package and the tables:
       sqlplus user/pwd@db @extract_ship_cost_context.sql

   Read-only: the script only runs SELECTs.
   Output goes to the spool file named below. Send that file back.
   ============================================================================= */

-- ---------------------------------------------------------------------------
-- EDIT THESE 5 VALUES BEFORE RUNNING
-- ---------------------------------------------------------------------------
DEFINE pkg_owner      = 'RMS'                      -- schema owning the package
DEFINE pkg_pattern    = '%SHIP%COST%'              -- LIKE pattern for the package name
DEFINE xref_table     = 'RMS.ALS_INT_CROSS_REF'    -- owner.table of the ALS-INT cross-ref
DEFINE xref_loc_col   = 'LOCATION'                 -- cross-ref column holding the warehouse/location
DEFINE shipment_no    = 0                          -- a shipment where qty/cost come out wrong
DEFINE spool_file     = 'ship_cost_context.txt'
-- ---------------------------------------------------------------------------

SET ECHO OFF VERIFY OFF FEEDBACK ON TERMOUT ON
SET LINESIZE 32767 PAGESIZE 50000 TRIMSPOOL ON TRIMOUT ON TAB OFF
SET LONG 2000000 LONGCHUNKSIZE 2000000
SET NULL '<null>'
WHENEVER SQLERROR CONTINUE

SPOOL &spool_file

PROMPT ======================================================================
PROMPT 0. Run info
PROMPT ======================================================================
SELECT SYS_CONTEXT('USERENV','DB_NAME')      AS db_name,
       SYS_CONTEXT('USERENV','SESSION_USER') AS run_as,
       TO_CHAR(SYSDATE,'YYYY-MM-DD HH24:MI') AS run_at,
       '&pkg_owner'                          AS pkg_owner,
       '&pkg_pattern'                        AS pkg_pattern,
       &shipment_no                          AS shipment_no
  FROM dual;

PROMPT ======================================================================
PROMPT 1a. Packages matching the pattern (check the right one is picked up)
PROMPT ======================================================================
SELECT owner, object_name, object_type, status,
       TO_CHAR(last_ddl_time,'YYYY-MM-DD HH24:MI') AS last_ddl
  FROM all_objects
 WHERE owner = UPPER('&pkg_owner')
   AND object_name LIKE UPPER('&pkg_pattern')
   AND object_type IN ('PACKAGE','PACKAGE BODY','PROCEDURE','FUNCTION','VIEW')
 ORDER BY object_name, object_type;

PROMPT ======================================================================
PROMPT 1b. Source code (spec, then body)
PROMPT ======================================================================
SET HEADING OFF FEEDBACK OFF
COLUMN src FORMAT A4000 WORD_WRAPPED
SELECT CASE WHEN line = 1
            THEN CHR(10) || '-- ===== ' || type || ' ' || owner || '.' || name || ' =====' || CHR(10)
       END || RTRIM(text, CHR(10)) AS src
  FROM all_source
 WHERE owner = UPPER('&pkg_owner')
   AND name LIKE UPPER('&pkg_pattern')
 ORDER BY name,
          DECODE(type,'PACKAGE',1,'PACKAGE BODY',2,3),
          line;
SET HEADING ON FEEDBACK ON

PROMPT ======================================================================
PROMPT 2. Objects the package references (synonyms resolved to base object)
PROMPT ======================================================================
COLUMN ref_object  FORMAT A50
COLUMN base_object FORMAT A50
SELECT DISTINCT
       d.name                                              AS pkg,
       d.referenced_type                                   AS ref_type,
       d.referenced_owner || '.' || d.referenced_name      AS ref_object,
       NVL2(s.table_name, s.table_owner || '.' || s.table_name,
            d.referenced_owner || '.' || d.referenced_name) AS base_object
  FROM all_dependencies d
  LEFT JOIN all_synonyms s
         ON d.referenced_type  = 'SYNONYM'
        AND s.owner            = d.referenced_owner
        AND s.synonym_name     = d.referenced_name
 WHERE d.owner = UPPER('&pkg_owner')
   AND d.name LIKE UPPER('&pkg_pattern')
   AND d.referenced_owner <> 'SYS'
 ORDER BY 2, 3;

PROMPT ======================================================================
PROMPT 3a. Columns of referenced tables/views
PROMPT ======================================================================
COLUMN table_name  FORMAT A35
COLUMN column_name FORMAT A35
COLUMN data_type   FORMAT A20
SELECT c.owner, c.table_name, c.column_id, c.column_name,
       c.data_type ||
         CASE WHEN c.data_type IN ('VARCHAR2','CHAR') THEN '(' || c.char_length || ')'
              WHEN c.data_type = 'NUMBER' AND c.data_precision IS NOT NULL
                   THEN '(' || c.data_precision || ',' || c.data_scale || ')'
         END AS data_type,
       c.nullable
  FROM all_tab_columns c
  JOIN (SELECT DISTINCT NVL(s.table_owner, d.referenced_owner) AS owner,
                         NVL(s.table_name,  d.referenced_name)  AS table_name
          FROM all_dependencies d
          LEFT JOIN all_synonyms s
                 ON d.referenced_type = 'SYNONYM'
                AND s.owner           = d.referenced_owner
                AND s.synonym_name    = d.referenced_name
         WHERE d.owner = UPPER('&pkg_owner')
           AND d.name LIKE UPPER('&pkg_pattern')
           AND d.referenced_type IN ('TABLE','VIEW','SYNONYM','MATERIALIZED VIEW')) r ON r.owner = c.owner AND r.table_name = c.table_name
 ORDER BY c.owner, c.table_name, c.column_id;

PROMPT ======================================================================
PROMPT 3b. Primary / unique keys of referenced tables (shows each table's grain)
PROMPT ======================================================================
COLUMN key_columns FORMAT A120
SELECT k.owner, k.table_name, k.constraint_name, k.constraint_type,
       LISTAGG(cc.column_name, ', ') WITHIN GROUP (ORDER BY cc.position) AS key_columns
  FROM all_constraints k
  JOIN all_cons_columns cc
    ON cc.owner = k.owner AND cc.constraint_name = k.constraint_name
  JOIN (SELECT DISTINCT NVL(s.table_owner, d.referenced_owner) AS owner,
                         NVL(s.table_name,  d.referenced_name)  AS table_name
          FROM all_dependencies d
          LEFT JOIN all_synonyms s
                 ON d.referenced_type = 'SYNONYM'
                AND s.owner           = d.referenced_owner
                AND s.synonym_name    = d.referenced_name
         WHERE d.owner = UPPER('&pkg_owner')
           AND d.name LIKE UPPER('&pkg_pattern')
           AND d.referenced_type IN ('TABLE','VIEW','SYNONYM','MATERIALIZED VIEW')) r ON r.owner = k.owner AND r.table_name = k.table_name
 WHERE k.constraint_type IN ('P','U')
 GROUP BY k.owner, k.table_name, k.constraint_name, k.constraint_type
 ORDER BY k.owner, k.table_name, k.constraint_type;

PROMPT ======================================================================
PROMPT 3c. Indexes of referenced tables
PROMPT ======================================================================
COLUMN index_columns FORMAT A120
SELECT i.table_owner, i.table_name, i.index_name, i.uniqueness,
       LISTAGG(ic.column_name, ', ') WITHIN GROUP (ORDER BY ic.column_position) AS index_columns
  FROM all_indexes i
  JOIN all_ind_columns ic
    ON ic.index_owner = i.owner AND ic.index_name = i.index_name
  JOIN (SELECT DISTINCT NVL(s.table_owner, d.referenced_owner) AS owner,
                         NVL(s.table_name,  d.referenced_name)  AS table_name
          FROM all_dependencies d
          LEFT JOIN all_synonyms s
                 ON d.referenced_type = 'SYNONYM'
                AND s.owner           = d.referenced_owner
                AND s.synonym_name    = d.referenced_name
         WHERE d.owner = UPPER('&pkg_owner')
           AND d.name LIKE UPPER('&pkg_pattern')
           AND d.referenced_type IN ('TABLE','VIEW','SYNONYM','MATERIALIZED VIEW')) r ON r.owner = i.table_owner AND r.table_name = i.table_name
 GROUP BY i.table_owner, i.table_name, i.index_name, i.uniqueness
 ORDER BY i.table_owner, i.table_name, i.index_name;

PROMPT ======================================================================
PROMPT 4. Text of referenced views
PROMPT ======================================================================
COLUMN text FORMAT A4000 WORD_WRAPPED
SELECT v.owner, v.view_name, v.text
  FROM all_views v
  JOIN (SELECT DISTINCT NVL(s.table_owner, d.referenced_owner) AS owner,
                         NVL(s.table_name,  d.referenced_name)  AS table_name
          FROM all_dependencies d
          LEFT JOIN all_synonyms s
                 ON d.referenced_type = 'SYNONYM'
                AND s.owner           = d.referenced_owner
                AND s.synonym_name    = d.referenced_name
         WHERE d.owner = UPPER('&pkg_owner')
           AND d.name LIKE UPPER('&pkg_pattern')
           AND d.referenced_type IN ('TABLE','VIEW','SYNONYM','MATERIALIZED VIEW')) r ON r.owner = v.owner AND r.table_name = v.view_name
 ORDER BY v.owner, v.view_name;

PROMPT ======================================================================
PROMPT 5. Columns named like BRAND in the schemas involved (where brand lives)
PROMPT ======================================================================
SELECT c.owner, c.table_name, c.column_name, c.data_type
  FROM all_tab_columns c
 WHERE c.column_name LIKE '%BRAND%'
   AND c.owner IN (SELECT owner FROM (SELECT DISTINCT NVL(s.table_owner, d.referenced_owner) AS owner,
                         NVL(s.table_name,  d.referenced_name)  AS table_name
          FROM all_dependencies d
          LEFT JOIN all_synonyms s
                 ON d.referenced_type = 'SYNONYM'
                AND s.owner           = d.referenced_owner
                AND s.synonym_name    = d.referenced_name
         WHERE d.owner = UPPER('&pkg_owner')
           AND d.name LIKE UPPER('&pkg_pattern')
           AND d.referenced_type IN ('TABLE','VIEW','SYNONYM','MATERIALIZED VIEW'))
                   UNION SELECT UPPER('&pkg_owner') FROM dual)
 ORDER BY c.owner, c.table_name, c.column_name;

PROMPT ======================================================================
PROMPT 6a. Cross-ref table: structure and keys
PROMPT ======================================================================
SELECT column_id, column_name, data_type, data_length, nullable
  FROM all_tab_columns
 WHERE owner      = UPPER(REGEXP_SUBSTR('&xref_table','[^.]+',1,1))
   AND table_name = UPPER(REGEXP_SUBSTR('&xref_table','[^.]+',1,2))
 ORDER BY column_id;

SELECT k.constraint_name, k.constraint_type,
       LISTAGG(cc.column_name, ', ') WITHIN GROUP (ORDER BY cc.position) AS key_columns
  FROM all_constraints k
  JOIN all_cons_columns cc
    ON cc.owner = k.owner AND cc.constraint_name = k.constraint_name
 WHERE k.owner      = UPPER(REGEXP_SUBSTR('&xref_table','[^.]+',1,1))
   AND k.table_name = UPPER(REGEXP_SUBSTR('&xref_table','[^.]+',1,2))
   AND k.constraint_type IN ('P','U')
 GROUP BY k.constraint_name, k.constraint_type;

PROMPT ======================================================================
PROMPT 6b. Cross-ref: locations that appear more than once (the brand repeat)
PROMPT ======================================================================
SELECT &xref_loc_col AS location, COUNT(*) AS row_count
  FROM &xref_table
 GROUP BY &xref_loc_col
HAVING COUNT(*) > 1
 ORDER BY 2 DESC, 1
 FETCH FIRST 50 ROWS ONLY;

PROMPT ======================================================================
PROMPT 6c. Cross-ref: all rows for the repeated locations (first 200)
PROMPT ======================================================================
SELECT x.*
  FROM &xref_table x
 WHERE x.&xref_loc_col IN (SELECT &xref_loc_col FROM &xref_table
                            GROUP BY &xref_loc_col HAVING COUNT(*) > 1)
 ORDER BY x.&xref_loc_col
 FETCH FIRST 200 ROWS ONLY;

PROMPT ======================================================================
PROMPT 7a. Sample shipment: SHIPMENT
PROMPT ======================================================================
SELECT * FROM shipment WHERE shipment = &shipment_no;

PROMPT ======================================================================
PROMPT 7b. Sample shipment: SHIPSKU
PROMPT ======================================================================
SELECT * FROM shipsku WHERE shipment = &shipment_no ORDER BY seq_no;

PROMPT ======================================================================
PROMPT 7c. TSFHEAD for the transfers on the shipment
PROMPT ======================================================================
SELECT th.*
  FROM tsfhead th
 WHERE th.tsf_no IN (SELECT distro_no FROM shipsku
                      WHERE shipment = &shipment_no AND distro_type = 'T');

PROMPT ======================================================================
PROMPT 7d. TSFDETAIL for the transfers on the shipment
PROMPT ======================================================================
SELECT td.*
  FROM tsfdetail td
 WHERE td.tsf_no IN (SELECT distro_no FROM shipsku
                      WHERE shipment = &shipment_no AND distro_type = 'T')
 ORDER BY td.tsf_no, td.item, td.tsf_seq_no;

PROMPT ======================================================================
PROMPT 7e. Items on more than one TSFDETAIL sequence (cause of the duplication)
PROMPT ======================================================================
SELECT td.tsf_no, td.item, COUNT(*) AS seq_lines,
       LISTAGG(td.tsf_seq_no, ',') WITHIN GROUP (ORDER BY td.tsf_seq_no) AS tsf_seq_nos
  FROM tsfdetail td
 WHERE td.tsf_no IN (SELECT distro_no FROM shipsku
                      WHERE shipment = &shipment_no AND distro_type = 'T')
 GROUP BY td.tsf_no, td.item
HAVING COUNT(*) > 1
 ORDER BY td.tsf_no, td.item;

PROMPT ======================================================================
PROMPT 7f. Effect of the joins on QTY_EXPECTED for the sample shipment
PROMPT      (if any joined total is above SHIPSKU-only, that join multiplies rows)
PROMPT ======================================================================
SELECT 'SHIPSKU only'                     AS join_path,
       COUNT(*)                            AS row_count,
       SUM(ss.qty_expected)                AS qty_expected
  FROM shipsku ss
 WHERE ss.shipment = &shipment_no
UNION ALL
SELECT 'SHIPSKU + TSFDETAIL (tsf_no, item)',
       COUNT(*), SUM(ss.qty_expected)
  FROM shipsku ss
  JOIN tsfdetail td ON td.tsf_no = ss.distro_no AND td.item = ss.item
 WHERE ss.shipment = &shipment_no
UNION ALL
SELECT 'SHIPSKU + SHIPMENT + XREF on from_loc',
       COUNT(*), SUM(ss.qty_expected)
  FROM shipsku ss
  JOIN shipment sh ON sh.shipment = ss.shipment
  JOIN &xref_table x ON x.&xref_loc_col = sh.from_loc
 WHERE ss.shipment = &shipment_no
UNION ALL
SELECT 'SHIPSKU + SHIPMENT + XREF on to_loc',
       COUNT(*), SUM(ss.qty_expected)
  FROM shipsku ss
  JOIN shipment sh ON sh.shipment = ss.shipment
  JOIN &xref_table x ON x.&xref_loc_col = sh.to_loc
 WHERE ss.shipment = &shipment_no;

PROMPT ======================================================================
PROMPT 7g. Locations on the shipment: WH (with physical WH) and STORE
PROMPT ======================================================================
SELECT w.*
  FROM wh w
 WHERE w.wh IN (SELECT from_loc FROM shipment WHERE shipment = &shipment_no
                UNION SELECT to_loc FROM shipment WHERE shipment = &shipment_no)
    OR w.physical_wh IN (SELECT from_loc FROM shipment WHERE shipment = &shipment_no
                         UNION SELECT to_loc FROM shipment WHERE shipment = &shipment_no);

SELECT s.*
  FROM store s
 WHERE s.store IN (SELECT to_loc FROM shipment
                    WHERE shipment = &shipment_no AND to_loc_type = 'S');

PROMPT ======================================================================
PROMPT 7h. Cross-ref rows for the shipment's locations
PROMPT ======================================================================
SELECT x.*
  FROM &xref_table x
 WHERE x.&xref_loc_col IN (SELECT from_loc FROM shipment WHERE shipment = &shipment_no
                           UNION SELECT to_loc FROM shipment WHERE shipment = &shipment_no);

PROMPT ======================================================================
PROMPT End of extract
PROMPT ======================================================================

SPOOL OFF
SET NULL ''
