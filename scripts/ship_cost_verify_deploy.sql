/* =============================================================================
   ship_cost_verify_deploy.sql

   Read-only. Checks whether the database is really running the fixed
   ALS_INT_CI_SHIP_COST_PKG, and when the rows in ALS_INT_CI_SHIP_COST were written.
   Run as RMSINT in the SAME connection where the package was deployed and tested.
   SQL Developer: F5 (Run Script).
   ============================================================================= */

SET DEFINE ON
DEFINE ship_tsf   = 593593
DEFINE ship_alloc = 437894


/* V1. Which database / schema this is */
SELECT SYS_CONTEXT('USERENV', 'DB_NAME')        AS db_name,
       SYS_CONTEXT('USERENV', 'CURRENT_SCHEMA') AS current_schema,
       TO_CHAR(SYSDATE, 'DD-MON-YY HH24:MI:SS') AS now
  FROM dual;


/* V2. Every copy of the package, its status and when it was last compiled */
SELECT owner, object_type, status,
       TO_CHAR(last_ddl_time, 'DD-MON-YY HH24:MI:SS') AS last_ddl_time
  FROM all_objects
 WHERE object_name = 'ALS_INT_CI_SHIP_COST_PKG'
 ORDER BY owner, object_type;


/* V3. Compile errors, if any */
SELECT owner, type, line, position, text
  FROM all_errors
 WHERE name = 'ALS_INT_CI_SHIP_COST_PKG'
 ORDER BY owner, type, sequence;


/* V4. Is the fix in the deployed body?
       Fixed body: 'TO_CHAR(W.WH)' and 'XR.BRAND' lines present, no 'W.WH = XR.ATTRIBUTE_1',
       no 'TSFDETAIL          TD' in the FROM list. */
SELECT owner, line, TRIM(text) AS text
  FROM all_source
 WHERE name = 'ALS_INT_CI_SHIP_COST_PKG'
   AND type = 'PACKAGE BODY'
   AND (   UPPER(text) LIKE '%ALS_INT_CROSS_REF%'
        OR UPPER(text) LIKE '%XR.%'
        OR UPPER(text) LIKE '%TSFDETAIL %'
        OR UPPER(text) LIKE '%02-DEC-2026%')
 ORDER BY owner, line;


/* V5. When were the rows for the two shipments written (compare with V2 last_ddl_time) */
SELECT shipment_no, item, ship_qty, ship_cost, process_status, process_control,
       TO_CHAR(create_datetime,      'DD-MON-YY HH24:MI:SS') AS created,
       TO_CHAR(last_update_datetime, 'DD-MON-YY HH24:MI:SS') AS updated
  FROM als_int_ci_ship_cost
 WHERE shipment_no IN (&ship_tsf, &ship_alloc)
 ORDER BY shipment_no, item;


/* V6. Delta watermark: the package only picks up ASNs created after this */
SELECT module, TO_CHAR(max_update_datetime, 'DD-MON-YY HH24:MI:SS.FF') AS watermark
  FROM als_int_rms_del_ctl
 WHERE module = 'ALS_INT_CI_SHIP_COST';


/* V7. Anything else that writes to ALS_INT_CI_SHIP_COST (other packages, triggers) */
SELECT owner, name, type, line, TRIM(text) AS text
  FROM all_source
 WHERE UPPER(text) LIKE '%ALS_INT_CI_SHIP_COST%'
   AND (UPPER(text) LIKE '%INSERT%' OR UPPER(text) LIKE '%MERGE%' OR UPPER(text) LIKE '%UPDATE%')
   AND name <> 'ALS_INT_CI_SHIP_COST_PKG'
 ORDER BY owner, name, line;

SELECT owner, trigger_name, triggering_event, status
  FROM all_triggers
 WHERE table_name IN ('ALS_INT_CI_SHIP_COST', 'ALS_INT_CI_SHIP_COST_HIST');


/* V8. Fixed cursor, allocation branch, for the allocation shipment.
       Expect QTY_EXPECTED = SHIPSKU quantity (5 and 5 for 437894). */
SELECT NVL(hb.part_number, sk.item) AS ci_item,
       sk.item                      AS rms_item,
       SUBSTR(dv.div_name, 1, 3)    AS brand,
       SUM(NVL(sk.qty_expected, 0)) AS qty_expected,
       AVG(sk.unit_cost)            AS unit_cost,
       sk.distro_no,
       ah.wh                        AS chrg_from_loc,
       ad.to_loc                    AS chrg_to_loc,
       ad.to_loc_type               AS chrg_to_loc_type
  FROM shipment sh, shipsku sk, wh w, als_int_hb_attribs hb,
       v_item_master im, division dv,
       alloc_header ah, alloc_detail ad, wh vw
 WHERE sh.shipment      = &ship_alloc
   AND sh.shipment      = sk.shipment
   AND sh.from_loc      = w.wh
   AND sk.item          = im.item
   AND im.division      = dv.division
   AND sk.item          = hb.rms_item_id(+)
   AND sh.from_loc_type = 'W'
   AND EXISTS (SELECT 1 FROM als_int_asn_stg asn
                WHERE asn.shipment_no = sh.shipment
                  AND asn.doc_type = 'TSF' AND asn.action_type = 'Create')
   AND EXISTS (SELECT 1 FROM als_int_cross_ref xr
                WHERE xr.entity_type  = 'WAREHOUSE'
                  AND xr.attribute_1  = TO_CHAR(w.wh)
                  AND xr.brand        = SUBSTR(dv.div_name, 1, 3)
                  AND xr.attribute_36 = 'Y')
   AND sk.distro_type   = 'A'
   AND sk.distro_no     = ah.alloc_no
   AND sk.item          = ah.item
   AND ah.alloc_no      = ad.alloc_no
   AND ad.to_loc        = DECODE(ad.to_loc_type, 'W', vw.wh, sh.to_loc)
   AND vw.wh(+)          = ad.to_loc
   AND vw.physical_wh(+) = sh.to_loc
 GROUP BY NVL(hb.part_number, sk.item), sk.item, SUBSTR(dv.div_name, 1, 3),
          sk.distro_no, ah.wh, ad.to_loc, ad.to_loc_type
 ORDER BY sk.item;
