/* =============================================================================
   ship_cost_diagnostics.sql

   Read-only checks for ALS_INT_CI_SHIP_COST_PKG on ONE shipment.
   Each query is independent. In SQL Developer either:
     - press F5 (Run Script) to run everything into Script Output, or
     - put the cursor in one query and press Ctrl+Enter to see it as a grid.
   Run as RMSINT (same schema as the package).

   Only change the shipment number on the DEFINE line below.
   ============================================================================= */

SET DEFINE ON
DEFINE shipment_no = 593593


/* Q1. Columns of the custom tables (to see which XR attribute holds BRAND,
       and the grain of ASN stage / HB attribs) */
SELECT owner, table_name, column_id, column_name, data_type, data_length, nullable
  FROM all_tab_columns
 WHERE table_name IN ('ALS_INT_CROSS_REF', 'ALS_INT_ASN_STG', 'ALS_INT_HB_ATTRIBS',
                      'ALS_INT_CI_SHIP_COST')
 ORDER BY owner, table_name, column_id;


/* Q2. Primary / unique keys of the tables used by the cursor */
SELECT k.owner, k.table_name, k.constraint_name, k.constraint_type,
       LISTAGG(cc.column_name, ', ') WITHIN GROUP (ORDER BY cc.position) AS key_columns
  FROM all_constraints k
  JOIN all_cons_columns cc
    ON cc.owner = k.owner AND cc.constraint_name = k.constraint_name
 WHERE k.constraint_type IN ('P', 'U')
   AND k.table_name IN ('ALS_INT_CROSS_REF', 'ALS_INT_ASN_STG', 'ALS_INT_HB_ATTRIBS',
                        'ALS_INT_CI_SHIP_COST', 'SHIPSKU', 'TSFDETAIL', 'TSFDETAIL_CHRG',
                        'ALLOC_HEADER', 'ALLOC_DETAIL', 'ALLOC_CHRG')
 GROUP BY k.owner, k.table_name, k.constraint_name, k.constraint_type
 ORDER BY k.owner, k.table_name;


/* Q3. Cross-ref: warehouses that have more than one active row (brand repeat) */
SELECT xr.attribute_1 AS wh, COUNT(*) AS xref_rows
  FROM als_int_cross_ref xr
 WHERE xr.entity_type  = 'WAREHOUSE'
   AND xr.attribute_36 = 'Y'
 GROUP BY xr.attribute_1
HAVING COUNT(*) > 1
 ORDER BY 2 DESC, 1;


/* Q4. Cross-ref rows for this shipment's from/to locations */
SELECT xr.*
  FROM als_int_cross_ref xr
 WHERE xr.entity_type = 'WAREHOUSE'
   AND xr.attribute_1 IN (SELECT TO_CHAR(sh.from_loc) FROM shipment sh WHERE sh.shipment = &shipment_no
                          UNION
                          SELECT TO_CHAR(sh.to_loc)   FROM shipment sh WHERE sh.shipment = &shipment_no);


/* Q5. Shipment header and WH / physical WH of its locations */
SELECT sh.* FROM shipment sh WHERE sh.shipment = &shipment_no;

SELECT w.wh, w.wh_name, w.wh_name_secondary, w.physical_wh, w.stockholding_ind, w.currency_code
  FROM wh w
 WHERE w.wh          IN (SELECT from_loc FROM shipment WHERE shipment = &shipment_no
                         UNION SELECT to_loc FROM shipment WHERE shipment = &shipment_no)
    OR w.physical_wh IN (SELECT from_loc FROM shipment WHERE shipment = &shipment_no
                         UNION SELECT to_loc FROM shipment WHERE shipment = &shipment_no)
 ORDER BY w.physical_wh, w.wh;


/* Q6. ASN staging rows for the shipment (more than one 'TSF'/'Create' row = duplication) */
SELECT asn.*
  FROM als_int_asn_stg asn
 WHERE asn.shipment_no = &shipment_no
 ORDER BY asn.create_datetime;


/* Q7. SHIPSKU lines with item brand (brand = first 3 chars of division name) */
SELECT sk.seq_no, sk.item, sk.distro_type, sk.distro_no, sk.carton,
       sk.qty_expected, sk.unit_cost,
       im.division, dv.div_name, SUBSTR(dv.div_name, 1, 3) AS brand
  FROM shipsku sk
  JOIN v_item_master im ON im.item = sk.item
  JOIN division dv      ON dv.division = im.division
 WHERE sk.shipment = &shipment_no
 ORDER BY sk.item, sk.distro_no, sk.seq_no;


/* Q8. HB attribs: items on the shipment with more than one row */
SELECT hb.rms_item_id, COUNT(*) AS hb_rows,
       LISTAGG(hb.part_number, ', ') WITHIN GROUP (ORDER BY hb.part_number) AS part_numbers
  FROM als_int_hb_attribs hb
 WHERE hb.rms_item_id IN (SELECT item FROM shipsku WHERE shipment = &shipment_no)
 GROUP BY hb.rms_item_id
HAVING COUNT(*) > 1;


/* Q9. TSFDETAIL: items on more than one tsf_seq_no for the shipment's transfers */
SELECT td.tsf_no, td.item, COUNT(*) AS seq_lines,
       LISTAGG(td.tsf_seq_no, ',') WITHIN GROUP (ORDER BY td.tsf_seq_no) AS tsf_seq_nos,
       SUM(td.tsf_qty) AS tsf_qty
  FROM tsfdetail td
 WHERE td.tsf_no IN (SELECT distro_no FROM shipsku
                      WHERE shipment = &shipment_no AND distro_type = 'T')
 GROUP BY td.tsf_no, td.item
HAVING COUNT(*) > 1
 ORDER BY td.tsf_no, td.item;


/* Q10. Up-charges per transfer line: same charge on every seq of an item? */
SELECT tc.*
  FROM tsfdetail_chrg tc
 WHERE tc.tsf_no IN (SELECT distro_no FROM shipsku
                      WHERE shipment = &shipment_no AND distro_type = 'T')
 ORDER BY tc.tsf_no, tc.item, tc.tsf_seq_no;


/* Q11. Row fan-out: QTY_EXPECTED after each join the package makes (TSF branch,
        watermark filter left out). Any step above 'SHIPSKU only' multiplies rows. */
SELECT '1 SHIPSKU only' AS step, COUNT(*) AS row_cnt, SUM(sk.qty_expected) AS qty
  FROM shipsku sk
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'T'
UNION ALL
SELECT '2 + ASN_STG', COUNT(*), SUM(sk.qty_expected)
  FROM shipsku sk
  JOIN als_int_asn_stg asn ON asn.shipment_no = sk.shipment
                          AND asn.doc_type = 'TSF' AND asn.action_type = 'Create'
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'T'
UNION ALL
SELECT '3 + CROSS_REF on WH', COUNT(*), SUM(sk.qty_expected)
  FROM shipsku sk
  JOIN shipment sh ON sh.shipment = sk.shipment
  JOIN als_int_cross_ref xr ON xr.attribute_1 = TO_CHAR(sh.from_loc)
                           AND xr.entity_type = 'WAREHOUSE' AND xr.attribute_36 = 'Y'
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'T'
UNION ALL
SELECT '4 + HB_ATTRIBS (outer)', COUNT(*), SUM(sk.qty_expected)
  FROM shipsku sk
  LEFT JOIN als_int_hb_attribs hb ON hb.rms_item_id = sk.item
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'T'
UNION ALL
SELECT '5 + TSFHEAD', COUNT(*), SUM(sk.qty_expected)
  FROM shipsku sk
  JOIN tsfhead th ON th.tsf_no = sk.distro_no
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'T'
UNION ALL
SELECT '6 + TSFDETAIL', COUNT(*), SUM(sk.qty_expected)
  FROM shipsku sk
  JOIN tsfdetail td ON td.tsf_no = sk.distro_no AND td.item = sk.item
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'T';


/* Q12. Same fan-out check for the allocation branch */
SELECT '1 SHIPSKU only' AS step, COUNT(*) AS row_cnt, SUM(sk.qty_expected) AS qty
  FROM shipsku sk
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'A'
UNION ALL
SELECT '2 + ALLOC_HEADER/DETAIL/VW', COUNT(*), SUM(sk.qty_expected)
  FROM shipsku sk, shipment sh, alloc_header ah, alloc_detail ad, wh vw
 WHERE sk.shipment = &shipment_no AND sk.distro_type = 'A'
   AND sh.shipment = sk.shipment
   AND sk.distro_no = ah.alloc_no AND sk.item = ah.item
   AND ah.alloc_no  = ad.alloc_no
   AND ad.to_loc    = DECODE(ad.to_loc_type, 'W', vw.wh, sh.to_loc)
   AND vw.wh(+)          = ad.to_loc
   AND vw.physical_wh(+) = sh.to_loc;


/* Q13. What the package actually wrote for this shipment */
SELECT c.* FROM als_int_ci_ship_cost c      WHERE c.shipment_no = &shipment_no ORDER BY c.item;

SELECT h.* FROM als_int_ci_ship_cost_hist h WHERE h.shipment_no = &shipment_no ORDER BY h.item;


/* Q14. Fixed cursor (TSF branch) for this shipment, without the watermark.
        Expect SHIP_QTY = SUM(SHIPSKU.QTY_EXPECTED) per item, e.g. 2 and 22 for 593593. */
SELECT NVL(hb.part_number, sk.item)  AS ci_item,
       sk.item                       AS rms_item,
       SUBSTR(dv.div_name, 1, 3)     AS brand,
       SUM(NVL(sk.qty_expected, 0))  AS qty_expected,
       AVG(sk.unit_cost)             AS unit_cost,
       sk.distro_no,
       (SELECT MIN(td.tsf_seq_no) FROM tsfdetail td
         WHERE td.tsf_no = sk.distro_no AND td.item = sk.item) AS tsf_seq_no,
       th.from_loc AS chrg_from_loc, th.to_loc AS chrg_to_loc
  FROM shipment sh, shipsku sk, wh w, als_int_hb_attribs hb,
       v_item_master im, division dv, tsfhead th
 WHERE sh.shipment      = &shipment_no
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
   AND sk.distro_type   = 'T'
   AND sk.distro_no     = th.tsf_no
 GROUP BY NVL(hb.part_number, sk.item), sk.item, SUBSTR(dv.div_name, 1, 3),
          sk.distro_no, th.from_loc, th.to_loc
 ORDER BY sk.item;


/* Q15. Up-charges on the allocations of the shipment (ALLOC_CHRG), to check the
        amount the package strips from SHIPSKU.UNIT_COST for allocation lines. */
SELECT ac.*
  FROM alloc_chrg ac
 WHERE ac.alloc_no IN (SELECT distro_no FROM shipsku
                        WHERE shipment = &shipment_no AND distro_type = 'A')
 ORDER BY ac.alloc_no, ac.to_loc, ac.item, ac.comp_id;

/* Q16. The up-charge components behind those charges (rate, basis, currency) */
SELECT e.comp_id, e.comp_desc, e.comp_type, e.calc_basis, e.cost_basis,
       e.comp_rate, e.comp_currency, e.per_count, e.per_count_uom, e.up_chrg_group
  FROM elc_comp e
 WHERE e.comp_id IN (SELECT ac.comp_id FROM alloc_chrg ac
                      WHERE ac.alloc_no IN (SELECT distro_no FROM shipsku
                                             WHERE shipment = &shipment_no AND distro_type = 'A')
                     UNION
                     SELECT tc.comp_id FROM tsfdetail_chrg tc
                      WHERE tc.tsf_no IN (SELECT distro_no FROM shipsku
                                           WHERE shipment = &shipment_no AND distro_type = 'T'));

/* Q17. Primary currency and the store's currency (charges are calculated in primary) */
SELECT so.currency_code AS primary_currency FROM system_options so;

SELECT s.store, s.store_name, s.currency_code
  FROM store s
 WHERE s.store IN (SELECT to_loc FROM shipment WHERE shipment = &shipment_no AND to_loc_type = 'S');


/* Q18. Cross-check of SHIP_COST: SHIPSKU.UNIT_COST = from-loc WAC + up-charge at ship
        time, so net cost should be close to the from-loc WAC (AV_COST) and to the
        transfer-out cost RMS booked (TRAN_DATA 30/32, if not yet purged). */
SELECT sk.item, sk.distro_type, sk.distro_no,
       NVL(th.from_loc, ah.wh) AS from_vwh,
       sk.unit_cost            AS shipsku_unit_cost,
       ils.av_cost             AS from_vwh_av_cost_now,
       sk.unit_cost - ils.av_cost AS implied_upcharge
  FROM shipsku sk
  LEFT JOIN tsfhead th      ON sk.distro_type = 'T' AND th.tsf_no   = sk.distro_no
  LEFT JOIN alloc_header ah ON sk.distro_type = 'A' AND ah.alloc_no = sk.distro_no
  LEFT JOIN item_loc_soh ils ON ils.item = sk.item AND ils.loc = NVL(th.from_loc, ah.wh)
 WHERE sk.shipment = &shipment_no
 ORDER BY sk.item;

SELECT td.item, td.location, td.tran_code, td.tran_date, td.ref_no_1, td.units,
       td.total_cost, ROUND(td.total_cost / NULLIF(td.units, 0), 4) AS unit_cost_booked
  FROM tran_data td
 WHERE td.item IN (SELECT item FROM shipsku WHERE shipment = &shipment_no)
   AND td.ref_no_1 IN (SELECT distro_no FROM shipsku WHERE shipment = &shipment_no)
   AND td.tran_code IN (28, 29, 30, 32)
 ORDER BY td.item, td.tran_code, td.location;


/* Q19. Preview of SHIP_COST with the charges as defined (same formula as the package):
        net = (UNIT_COST - specific per unit) / (1 + value% / 100).
        Non-pack items, charges in the from-loc currency; run before deploying. */
WITH lines AS (
   SELECT sk.shipment, sk.item, sk.distro_type, sk.distro_no, sk.qty_expected, sk.unit_cost,
          NVL(th.from_loc, ah.wh) AS from_vwh,
          (SELECT MIN(td.tsf_seq_no) FROM tsfdetail td
            WHERE td.tsf_no = sk.distro_no AND td.item = sk.item) AS tsf_seq_no,
          th.to_loc AS tsf_to_loc
     FROM shipsku sk
     LEFT JOIN tsfhead th      ON sk.distro_type = 'T' AND th.tsf_no   = sk.distro_no
     LEFT JOIN alloc_header ah ON sk.distro_type = 'A' AND ah.alloc_no = sk.distro_no
    WHERE sk.shipment = &shipment_no
), chrg AS (
   SELECT l.shipment, l.item, l.distro_no, ec.calc_basis, tc.comp_id, tc.comp_rate,
          tc.per_count, tc.comp_currency
     FROM lines l
     JOIN tsfdetail_chrg tc ON tc.tsf_no = l.distro_no AND tc.tsf_seq_no = l.tsf_seq_no
                           AND tc.item = l.item AND tc.from_loc = l.from_vwh
                           AND tc.to_loc = l.tsf_to_loc
     JOIN elc_comp ec       ON ec.comp_id = tc.comp_id
    WHERE l.distro_type = 'T'
   UNION ALL
   SELECT l.shipment, l.item, l.distro_no, ec.calc_basis, ac.comp_id, ac.comp_rate,
          ac.per_count, ac.comp_currency
     FROM lines l
     JOIN alloc_chrg ac ON ac.alloc_no = l.distro_no AND ac.item = l.item
     JOIN elc_comp ec   ON ec.comp_id = ac.comp_id
    WHERE l.distro_type = 'A'
)
SELECT l.item, l.distro_type, l.distro_no, l.qty_expected, l.unit_cost,
       LISTAGG(c.comp_id || ' ' || c.calc_basis || ' ' || c.comp_rate || ' ' || c.comp_currency, '; ')
         WITHIN GROUP (ORDER BY c.comp_id)                                   AS charges,
       NVL(SUM(CASE WHEN c.calc_basis = 'S' THEN c.comp_rate / NVL(NULLIF(c.per_count,0),1) END), 0) AS specific_per_unit,
       NVL(SUM(CASE WHEN c.calc_basis = 'V' THEN c.comp_rate END), 0)        AS value_pct,
       ROUND((l.unit_cost
              - NVL(SUM(CASE WHEN c.calc_basis = 'S' THEN c.comp_rate / NVL(NULLIF(c.per_count,0),1) END), 0))
             / (1 + NVL(SUM(CASE WHEN c.calc_basis = 'V' THEN c.comp_rate END), 0) / 100), 4) AS net_unit_cost
  FROM lines l
  LEFT JOIN chrg c ON c.item = l.item AND c.distro_no = l.distro_no
 GROUP BY l.item, l.distro_type, l.distro_no, l.qty_expected, l.unit_cost
 ORDER BY l.item;


/* Q20. Exchange rates for the from-loc and primary currency (latest 5 per type),
        to check the primary -> from-loc conversion the package applies to the up-charge. */
SELECT currency_code, exchange_type, effective_date, exchange_rate
  FROM (SELECT cr.*,
               ROW_NUMBER() OVER (PARTITION BY cr.currency_code, cr.exchange_type
                                  ORDER BY cr.effective_date DESC) AS rn
          FROM currency_rates cr
         WHERE cr.currency_code IN (SELECT w.currency_code FROM wh w
                                     WHERE w.wh = (SELECT from_loc FROM shipment WHERE shipment = &shipment_no))
            OR cr.currency_code = (SELECT so.currency_code FROM system_options so))
 WHERE rn <= 5
 ORDER BY currency_code, exchange_type, effective_date DESC;


/* Q21. Side by side for each item: SHIPSKU cost, our SHIP_COST, and what RMS booked
        at the from location (tran 32 = transfer out at WAC) and up-charges (28/29). */
SELECT sk.item, sk.distro_no, sk.unit_cost AS shipsku_unit_cost,
       c.ship_cost                          AS our_ship_cost,
       td.tran_code, td.location, td.tran_date, td.units, td.total_cost,
       ROUND(td.total_cost / NULLIF(td.units, 0), 4)                 AS booked_unit_cost,
       ROUND(c.ship_cost - td.total_cost / NULLIF(td.units, 0), 4)   AS diff_vs_booked
  FROM shipsku sk
  LEFT JOIN als_int_ci_ship_cost c
         ON c.shipment_no = sk.shipment
        AND c.item IN (sk.item, (SELECT hb.part_number FROM als_int_hb_attribs hb
                                  WHERE hb.rms_item_id = sk.item AND ROWNUM = 1))
  LEFT JOIN tran_data td
         ON td.item = sk.item AND td.ref_no_1 = sk.distro_no
        AND td.tran_code IN (28, 29, 30, 32)
 WHERE sk.shipment = &shipment_no
 ORDER BY sk.item, td.tran_code, td.location;
