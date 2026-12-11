/* =============================================================================
   ship_cost_perf_diagnostics.sql

   Read-only. Explains the objects ALS_INT_CI_SHIP_COST_PKG reads, and how its joins
   are (or are not) supported by indexes, so the run time can be explained.
   Run as RMS_RO in SQL Developer with F5 (Run Script). Each section is independent:
   if one fails for lack of a grant, the rest still run.

     D1  Objects: owner, type, synonyms (who owns what the package sees)
     D2  Tables: rows, blocks, last analyzed, partitioned, temporary
     D3  Partitioning: type and key columns
     D4  Indexes with their columns, uniqueness, status, partitioning
     D5  Constraints (PK / UK / FK / check) with columns
     D6  Columns of every table (type, length, nullable)
     D7  View definitions (V_ITEM_MASTER, V_PACKSKU_QTY)
     D8  Join map: every join / filter the package uses, and whether an index leads
         with that column
     D9  Volumes for one day (window below)
     D10 Execution plans (EXPLAIN PLAN, nothing is executed)
     D11 Actual SQL statistics of the package from the shared pool (needs
         SELECT on V$SQL; skip if ORA-00942)

   D9 counts TRAN_DATA_HISTORY for one day; on a non-partitioned history table that
   is a full scan. Comment D9's history line out if it runs too long.
   ============================================================================= */

SET DEFINE ON
SET LINESIZE 400
SET PAGESIZE 5000
SET LONG 20000
DEFINE day_from = "TRUNC(SYSDATE) - 1"
DEFINE day_to   = "TRUNC(SYSDATE)"


/* D1. Objects and synonyms */
WITH names AS (
   SELECT COLUMN_VALUE AS name FROM TABLE(SYS.ODCIVARCHAR2LIST(
      'SHIPMENT','SHIPSKU','WH','STORE','ITEM_MASTER','V_ITEM_MASTER','DIVISION',
      'TSFHEAD','TSFDETAIL','TSFDETAIL_CHRG','ALLOC_HEADER','ALLOC_DETAIL','ALLOC_CHRG',
      'ELC_COMP','PACKITEM','PACKITEM_BREAKOUT','V_PACKSKU_QTY','CURRENCIES','CURRENCY_RATES',
      'TRAN_DATA','IF_TRAN_DATA','TRAN_DATA_HISTORY',
      'ALS_INT_HB_ATTRIBS','ALS_INT_ASN_STG','ALS_INT_CROSS_REF','ALS_INT_RMS_DEL_CTL',
      'ALS_INT_CI_SHIP_COST','ALS_INT_CI_SHIP_COST_HIST','ALS_INT_CI_SHIP_COST_PKG')))
SELECT n.name, o.owner, o.object_type, o.status, o.last_ddl_time,
       s.owner AS synonym_owner, s.table_owner AS synonym_points_to
  FROM names n
  LEFT JOIN all_objects  o ON o.object_name = n.name
                          AND o.object_type IN ('TABLE','VIEW','PACKAGE','PACKAGE BODY','MATERIALIZED VIEW')
  LEFT JOIN all_synonyms s ON s.synonym_name = n.name
 ORDER BY n.name, o.owner, o.object_type;


/* D2. Tables: size and statistics */
SELECT t.owner, t.table_name, t.num_rows, t.blocks,
       ROUND(t.blocks * 8 / 1024) AS approx_mb_8k_blocks,
       t.last_analyzed, t.partitioned, t.temporary, t.compression
  FROM all_tables t
 WHERE t.table_name IN ('SHIPMENT','SHIPSKU','WH','STORE','ITEM_MASTER','DIVISION',
                        'TSFHEAD','TSFDETAIL','TSFDETAIL_CHRG','ALLOC_HEADER','ALLOC_DETAIL',
                        'ALLOC_CHRG','ELC_COMP','PACKITEM','PACKITEM_BREAKOUT',
                        'TRAN_DATA','IF_TRAN_DATA','TRAN_DATA_HISTORY',
                        'ALS_INT_HB_ATTRIBS','ALS_INT_ASN_STG','ALS_INT_CROSS_REF',
                        'ALS_INT_RMS_DEL_CTL','ALS_INT_CI_SHIP_COST','ALS_INT_CI_SHIP_COST_HIST')
 ORDER BY t.num_rows DESC NULLS LAST;


/* D3. Partitioning */
SELECT p.owner, p.table_name, p.partitioning_type, p.subpartitioning_type, p.partition_count,
       p.interval,
       (SELECT LISTAGG(k.column_name, ', ') WITHIN GROUP (ORDER BY k.column_position)
          FROM all_part_key_columns k
         WHERE k.owner = p.owner AND k.name = p.table_name AND k.object_type = 'TABLE') AS partition_key
  FROM all_part_tables p
 WHERE p.table_name IN ('TRAN_DATA','IF_TRAN_DATA','TRAN_DATA_HISTORY','SHIPMENT','SHIPSKU',
                        'TSFDETAIL_CHRG','ALLOC_CHRG','ALS_INT_ASN_STG','ALS_INT_CI_SHIP_COST_HIST');


/* D4. Indexes and their columns */
SELECT i.table_owner, i.table_name, i.index_name, i.uniqueness, i.index_type, i.status,
       i.partitioned, i.num_rows, i.distinct_keys, i.clustering_factor, i.last_analyzed,
       (SELECT LISTAGG(c.column_name, ', ') WITHIN GROUP (ORDER BY c.column_position)
          FROM all_ind_columns c
         WHERE c.index_owner = i.owner AND c.index_name = i.index_name) AS index_columns
  FROM all_indexes i
 WHERE i.table_name IN ('SHIPMENT','SHIPSKU','WH','STORE','ITEM_MASTER','DIVISION',
                        'TSFHEAD','TSFDETAIL','TSFDETAIL_CHRG','ALLOC_HEADER','ALLOC_DETAIL',
                        'ALLOC_CHRG','ELC_COMP','PACKITEM','PACKITEM_BREAKOUT',
                        'TRAN_DATA','IF_TRAN_DATA','TRAN_DATA_HISTORY',
                        'ALS_INT_HB_ATTRIBS','ALS_INT_ASN_STG','ALS_INT_CROSS_REF',
                        'ALS_INT_RMS_DEL_CTL','ALS_INT_CI_SHIP_COST','ALS_INT_CI_SHIP_COST_HIST')
 ORDER BY i.table_name, i.index_name;


/* D5. Constraints */
SELECT c.owner, c.table_name, c.constraint_name, c.constraint_type, c.status, c.validated,
       (SELECT LISTAGG(cc.column_name, ', ') WITHIN GROUP (ORDER BY cc.position)
          FROM all_cons_columns cc
         WHERE cc.owner = c.owner AND cc.constraint_name = c.constraint_name) AS columns,
       c.r_owner, c.r_constraint_name, c.index_name
  FROM all_constraints c
 WHERE c.table_name IN ('SHIPMENT','SHIPSKU','WH','STORE','ITEM_MASTER','DIVISION',
                        'TSFHEAD','TSFDETAIL','TSFDETAIL_CHRG','ALLOC_HEADER','ALLOC_DETAIL',
                        'ALLOC_CHRG','ELC_COMP','PACKITEM','PACKITEM_BREAKOUT',
                        'TRAN_DATA','IF_TRAN_DATA','TRAN_DATA_HISTORY',
                        'ALS_INT_HB_ATTRIBS','ALS_INT_ASN_STG','ALS_INT_CROSS_REF',
                        'ALS_INT_RMS_DEL_CTL','ALS_INT_CI_SHIP_COST','ALS_INT_CI_SHIP_COST_HIST')
   AND c.constraint_type IN ('P','U','R')
 ORDER BY c.table_name, c.constraint_type, c.constraint_name;


/* D6. Columns */
SELECT c.owner, c.table_name, c.column_id, c.column_name, c.data_type,
       c.data_length, c.data_precision, c.data_scale, c.nullable, c.num_distinct
  FROM all_tab_columns c
 WHERE c.table_name IN ('SHIPMENT','SHIPSKU','TSFHEAD','TSFDETAIL','TSFDETAIL_CHRG',
                        'ALLOC_HEADER','ALLOC_DETAIL','ALLOC_CHRG','ELC_COMP',
                        'TRAN_DATA','IF_TRAN_DATA','TRAN_DATA_HISTORY',
                        'ALS_INT_HB_ATTRIBS','ALS_INT_ASN_STG','ALS_INT_CROSS_REF',
                        'ALS_INT_RMS_DEL_CTL','ALS_INT_CI_SHIP_COST')
 ORDER BY c.table_name, c.owner, c.column_id;


/* D7. View definitions */
SELECT v.owner, v.view_name, v.text
  FROM all_views v
 WHERE v.view_name IN ('V_ITEM_MASTER','V_PACKSKU_QTY');


/* D8. Join map: each join / filter of the package, and the indexes whose FIRST column
       is that column on that table ("NONE" = no index can drive the access). */
WITH joins AS (
   SELECT 'C_SHIP_LINES' step, 'ALS_INT_ASN_STG'  tab, 'CREATE_DATETIME' col, 'run window (drives the run)' purpose FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ALS_INT_ASN_STG',   'SHIPMENT_NO',  'EXISTS: ASN.SHIPMENT_NO = SH.SHIPMENT'          FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'SHIPMENT',          'SHIPMENT',     'SH.SHIPMENT = SK.SHIPMENT'                      FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'SHIPSKU',           'SHIPMENT',     'SK.SHIPMENT = SH.SHIPMENT'                      FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'WH',                'WH',           'W.WH = SH.FROM_LOC / VW.WH = AD.TO_LOC'         FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'WH',                'PHYSICAL_WH',  'VW.PHYSICAL_WH = SH.TO_LOC'                     FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ITEM_MASTER',       'ITEM',         'IM.ITEM = SK.ITEM (V_ITEM_MASTER)'              FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'DIVISION',          'DIVISION',     'DV.DIVISION = IM.DIVISION'                      FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ALS_INT_HB_ATTRIBS','RMS_ITEM_ID',  'HB.RMS_ITEM_ID(+) = SK.ITEM'                    FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ALS_INT_CROSS_REF', 'ENTITY_TYPE',  'EXISTS: ENTITY_TYPE / ATTRIBUTE_1 / BRAND'      FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ALS_INT_CROSS_REF', 'ATTRIBUTE_1',  'EXISTS: XR.ATTRIBUTE_1 = TO_CHAR(W.WH)'         FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'TSFHEAD',           'TSF_NO',       'TH.TSF_NO = SK.DISTRO_NO'                       FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'TSFDETAIL',         'TSF_NO',       'scalar MIN(TSF_SEQ_NO): TSF_NO + ITEM'          FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ALLOC_HEADER',      'ALLOC_NO',     'AH.ALLOC_NO = SK.DISTRO_NO'                     FROM dual UNION ALL
   SELECT 'C_SHIP_LINES', 'ALLOC_DETAIL',      'ALLOC_NO',     'AD.ALLOC_NO = AH.ALLOC_NO'                      FROM dual UNION ALL
   SELECT 'GET_CHRG_SPLIT (V1 fallback)', 'TSFDETAIL_CHRG', 'TSF_NO',   'TSF_NO + TSF_SEQ_NO + FROM/TO + ITEM'  FROM dual UNION ALL
   SELECT 'GET_CHRG_SPLIT (V1 fallback)', 'ALLOC_CHRG',     'ALLOC_NO', 'ALLOC_NO + TO_LOC + ITEM'              FROM dual UNION ALL
   SELECT 'GET_CHRG_SPLIT (V1 fallback)', 'ELC_COMP',       'COMP_ID',  'E.COMP_ID = charge COMP_ID'            FROM dual UNION ALL
   SELECT 'V2 booked cost', 'TRAN_DATA',         'REF_NO_2',  'REF_NO_2 IN (run shipments)'                     FROM dual UNION ALL
   SELECT 'V2 booked cost', 'TRAN_DATA',         'TRAN_DATE', 'tran_date window'                                FROM dual UNION ALL
   SELECT 'V2 booked cost', 'IF_TRAN_DATA',      'REF_NO_2',  'REF_NO_2 IN (shipments not found yet)'           FROM dual UNION ALL
   SELECT 'V2 booked cost', 'IF_TRAN_DATA',      'TRAN_DATE', 'tran_date window'                                FROM dual UNION ALL
   SELECT 'V2 booked cost', 'TRAN_DATA_HISTORY', 'REF_NO_2',  'REF_NO_2 IN (shipments not found yet)'           FROM dual UNION ALL
   SELECT 'V2 booked cost', 'TRAN_DATA_HISTORY', 'TRAN_DATE', 'tran_date window (partition pruning?)'           FROM dual UNION ALL
   SELECT 'Archive',        'ALS_INT_CI_SHIP_COST', 'PROCESS_STATUS', 'archive / delete status C'              FROM dual
)
SELECT j.step, j.tab, j.col, j.purpose,
       NVL((SELECT LISTAGG(ic.index_owner || '.' || ic.index_name, ', ')
                     WITHIN GROUP (ORDER BY ic.index_name)
              FROM all_ind_columns ic
             WHERE ic.table_name = j.tab
               AND ic.column_name = j.col
               AND ic.column_position = 1), 'NONE')                     AS index_leading_with_col,
       (SELECT LISTAGG(pk.column_name, ', ') WITHIN GROUP (ORDER BY pk.column_position)
          FROM all_part_key_columns pk
         WHERE pk.name = j.tab AND pk.object_type = 'TABLE')            AS partition_key
  FROM joins j
 ORDER BY j.step, j.tab, j.col;


/* D9. Volumes for the window &day_from .. &day_to */
SELECT 'ASN shipments in window' AS measure, COUNT(DISTINCT a.shipment_no) AS cnt
  FROM als_int_asn_stg a
 WHERE a.doc_type = 'TSF' AND a.action_type = 'Create'
   AND a.create_datetime >= &day_from AND a.create_datetime < &day_to
UNION ALL
SELECT 'SHIPSKU lines of those shipments', COUNT(*)
  FROM shipsku sk
 WHERE sk.shipment IN (SELECT a.shipment_no FROM als_int_asn_stg a
                        WHERE a.doc_type = 'TSF' AND a.action_type = 'Create'
                          AND a.create_datetime >= &day_from AND a.create_datetime < &day_to)
UNION ALL
SELECT 'ALS_INT_CI_SHIP_COST rows created in window', COUNT(*)
  FROM als_int_ci_ship_cost c
 WHERE c.create_datetime >= &day_from AND c.create_datetime < &day_to
UNION ALL
SELECT 'TRAN_DATA rows (all codes)', COUNT(*) FROM tran_data
UNION ALL
SELECT 'TRAN_DATA rows tran 32 / 38', COUNT(*) FROM tran_data WHERE tran_code IN (32, 38)
UNION ALL
SELECT 'IF_TRAN_DATA rows (all codes)', COUNT(*) FROM if_tran_data
UNION ALL
SELECT 'TRAN_DATA_HISTORY rows tran 32 / 38 in window', COUNT(*)
  FROM tran_data_history
 WHERE tran_date >= &day_from AND tran_date < &day_to + 1 AND tran_code IN (32, 38);


/* D10. Execution plans (no data is read) */

-- D10a. Old V2 lookup: ran ONCE PER SHIPSKU LINE
EXPLAIN PLAN SET STATEMENT_ID = 'SHIPCOST_OLD' FOR
SELECT SUM(TD.TOTAL_COST), COUNT(*)
  FROM TRAN_DATA TD
 WHERE TD.TRAN_CODE IN (32, 38) AND TD.LOCATION = :loc AND TD.REF_NO_1 = :distro
   AND TD.REF_NO_2 = :shipment AND TD.UNITS > 0
   AND TD.TRAN_DATE BETWEEN :d_from AND :d_to
   AND ((TD.ITEM = :item AND TD.REF_PACK_NO IS NULL) OR TD.REF_PACK_NO = :pack);
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'SHIPCOST_OLD', 'TYPICAL'));

-- D10b. New V2 lookup: ONCE PER TABLE PER 500 SHIPMENTS (3 shipments shown)
EXPLAIN PLAN SET STATEMENT_ID = 'SHIPCOST_NEW' FOR
SELECT X.REF_NO_2, X.REF_NO_1, X.LOCATION, X.SHIP_ITEM, SUM(X.UNIT_COST * X.COMP_QTY)
  FROM (SELECT TD.REF_NO_2, TD.REF_NO_1, TD.LOCATION, NVL(TD.REF_PACK_NO, TD.ITEM) SHIP_ITEM, TD.ITEM,
               SUM(CASE WHEN TD.TRAN_CODE = 38 THEN TD.TOTAL_RETAIL ELSE TD.TOTAL_COST END)
                  / SUM(TD.UNITS) UNIT_COST,
               MAX(NVL(V.QTY, 1)) COMP_QTY
          FROM TRAN_DATA TD, V_PACKSKU_QTY V
         WHERE TD.REF_NO_2 IN (1, 2, 3)
           AND TD.TRAN_CODE IN (32, 38) AND TD.UNITS > 0
           AND TD.TRAN_DATE BETWEEN :d_from AND :d_to
           AND V.PACK_NO(+) = TD.REF_PACK_NO AND V.ITEM(+) = TD.ITEM
         GROUP BY TD.REF_NO_2, TD.REF_NO_1, TD.LOCATION, NVL(TD.REF_PACK_NO, TD.ITEM), TD.ITEM) X
 GROUP BY X.REF_NO_2, X.REF_NO_1, X.LOCATION, X.SHIP_ITEM
HAVING COUNT(*) = (SELECT GREATEST(COUNT(*), 1) FROM V_PACKSKU_QTY P WHERE P.PACK_NO = X.SHIP_ITEM);
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'SHIPCOST_NEW', 'TYPICAL'));

-- D10c. Same, on TRAN_DATA_HISTORY (is the tran_date window pruning partitions?)
EXPLAIN PLAN SET STATEMENT_ID = 'SHIPCOST_HIST' FOR
SELECT TD.REF_NO_2, TD.REF_NO_1, TD.LOCATION, TD.ITEM, SUM(TD.TOTAL_COST), SUM(TD.UNITS)
  FROM TRAN_DATA_HISTORY TD
 WHERE TD.REF_NO_2 IN (1, 2, 3)
   AND TD.TRAN_CODE IN (32, 38) AND TD.UNITS > 0
   AND TD.TRAN_DATE BETWEEN :d_from AND :d_to
 GROUP BY TD.REF_NO_2, TD.REF_NO_1, TD.LOCATION, TD.ITEM;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'SHIPCOST_HIST', 'TYPICAL'));

-- D10d. Main cursor, transfer branch
EXPLAIN PLAN SET STATEMENT_ID = 'SHIPCOST_CUR' FOR
SELECT SH.SHIPMENT, SK.SEQ_NO, SK.ITEM, SK.UNIT_COST,
       (SELECT MIN(TD.TSF_SEQ_NO) FROM TSFDETAIL TD
         WHERE TD.TSF_NO = SK.DISTRO_NO AND TD.ITEM = SK.ITEM) TSF_SEQ_NO,
       TH.FROM_LOC, TH.TO_LOC
  FROM SHIPMENT SH, SHIPSKU SK, WH W, ALS_INT_HB_ATTRIBS HB, V_ITEM_MASTER IM, DIVISION DV, TSFHEAD TH
 WHERE SH.SHIPMENT = SK.SHIPMENT
   AND SH.FROM_LOC = W.WH
   AND SK.ITEM = IM.ITEM
   AND IM.DIVISION = DV.DIVISION
   AND SK.ITEM = HB.RMS_ITEM_ID(+)
   AND SH.FROM_LOC_TYPE = 'W'
   AND EXISTS (SELECT 1 FROM ALS_INT_ASN_STG ASN
                WHERE ASN.SHIPMENT_NO = SH.SHIPMENT AND ASN.DOC_TYPE = 'TSF'
                  AND ASN.ACTION_TYPE = 'Create'
                  AND ASN.CREATE_DATETIME > :last_run AND ASN.CREATE_DATETIME <= :this_run)
   AND EXISTS (SELECT 1 FROM ALS_INT_CROSS_REF XR
                WHERE XR.ENTITY_TYPE = 'WAREHOUSE' AND XR.ATTRIBUTE_1 = TO_CHAR(W.WH)
                  AND XR.BRAND = SUBSTR(DV.DIV_NAME, 1, 3) AND XR.ATTRIBUTE_36 = 'Y')
   AND SK.DISTRO_TYPE = 'T'
   AND SK.DISTRO_NO = TH.TSF_NO;
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, 'SHIPCOST_CUR', 'TYPICAL'));


/* D11. What the package actually spent its time on (shared pool; needs V$SQL) */
SELECT s.sql_id, s.executions,
       ROUND(s.elapsed_time / 1e6, 1)                              AS elapsed_sec,
       ROUND(s.elapsed_time / 1e6 / NULLIF(s.executions, 0), 4)    AS sec_per_exec,
       s.buffer_gets, s.disk_reads, s.rows_processed,
       s.last_active_time,
       SUBSTR(s.sql_text, 1, 200)                                  AS sql_text
  FROM v$sql s
 WHERE s.program_id IN (SELECT o.object_id FROM all_objects o
                         WHERE o.object_name = 'ALS_INT_CI_SHIP_COST_PKG')
    OR (UPPER(s.sql_text) LIKE '%TRAN_DATA%REF_NO_2%' AND UPPER(s.sql_text) NOT LIKE '%V$SQL%')
 ORDER BY s.elapsed_time DESC
 FETCH FIRST 30 ROWS ONLY;
