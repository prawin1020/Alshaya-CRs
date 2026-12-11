/* =============================================================================
   tran_data_cost_report.sql

   Read-only report: the transfer-out cost RMS booked for one shipment, per
   SHIPSKU item, next to SHIPSKU.UNIT_COST and the SHIP_COST our package wrote.

   Sources (all three are read; a row normally sits in only one of them):
     TRAN_DATA          - today's transactions
     IF_TRAN_DATA       - interface copy (lower environments)
     TRAN_DATA_HISTORY  - older transactions (production)
   If one of the three tables does not exist in an environment, delete its
   UNION ALL branch in the TRAN CTE.

   Tran codes reported at the FROM location:
     32 = transfer out (intra-country / same entity)
     38 = transfer out (inter-entity, carries up-charges)
   Also shown for reference: 30 / 37 transfer in at the TO location and
   28 / 29 up-charges, so a full shipment can be reconciled in one place.

   Packs: TRAN_DATA is written per COMPONENT with REF_PACK_NO = the pack.
     component rows are summed, and pack units = component units / component qty
     in pack (V_PACKSKU_QTY), so booked cost is per PACK, like SHIPSKU.UNIT_COST.

   Cost per unit = SUM(TOTAL_COST) / units. TOTAL_COST is in the currency of
   the location the row is booked at (from-loc for 32 / 38).

   Linking: REF_NO_1 = distro (tsf_no / alloc_no). REF_NO_2 is shown and
   grouped on; for transfers it normally holds the shipment, so rows for
   other shipments of the same distro appear on separate lines.

   SQL Developer: F5. Change only the shipment number.
   ============================================================================= */

SET DEFINE ON
DEFINE shipment_no = 593593


/* R1. Booked cost vs SHIPSKU cost vs our SHIP_COST */
WITH ship AS (
   SELECT sk.shipment,
          sk.item,
          sk.distro_type,
          sk.distro_no,
          SUM(NVL(sk.qty_expected, 0))   AS qty_expected,
          AVG(sk.unit_cost)              AS shipsku_unit_cost,
          MAX(NVL(th.from_loc, ah.wh))   AS from_vloc,
          MAX(sh.ship_date)              AS ship_date,
          MAX(im.pack_ind)               AS pack_ind
     FROM shipsku sk
     JOIN shipment sh          ON sh.shipment = sk.shipment
     JOIN item_master im       ON im.item     = sk.item
     LEFT JOIN tsfhead th      ON sk.distro_type = 'T' AND th.tsf_no   = sk.distro_no
     LEFT JOIN alloc_header ah ON sk.distro_type = 'A' AND ah.alloc_no = sk.distro_no
    WHERE sk.shipment = &shipment_no
    GROUP BY sk.shipment, sk.item, sk.distro_type, sk.distro_no
),
items AS (
   SELECT item FROM ship
   UNION
   SELECT vpq.item FROM v_packsku_qty vpq WHERE vpq.pack_no IN (SELECT item FROM ship)
),
win AS (
   SELECT MIN(ship_date) - 1 AS d_from, MAX(ship_date) + 30 AS d_to FROM ship
),
tran AS (
   SELECT 'TRAN_DATA' AS src, t.item, t.ref_pack_no, t.location, t.loc_type, t.tran_date,
          t.tran_code, t.units, t.total_cost, t.total_retail, t.ref_no_1, t.ref_no_2
     FROM tran_data t, win
    WHERE t.tran_code IN (28, 29, 30, 32, 37, 38)
      AND t.item IN (SELECT item FROM items)
      AND t.tran_date BETWEEN win.d_from AND win.d_to
   UNION ALL
   SELECT 'IF_TRAN_DATA', t.item, t.ref_pack_no, t.location, t.loc_type, t.tran_date,
          t.tran_code, t.units, t.total_cost, t.total_retail, t.ref_no_1, t.ref_no_2
     FROM if_tran_data t, win
    WHERE t.tran_code IN (28, 29, 30, 32, 37, 38)
      AND t.item IN (SELECT item FROM items)
      AND t.tran_date BETWEEN win.d_from AND win.d_to
   UNION ALL
   SELECT 'TRAN_DATA_HISTORY', t.item, t.ref_pack_no, t.location, t.loc_type, t.tran_date,
          t.tran_code, t.units, t.total_cost, t.total_retail, t.ref_no_1, t.ref_no_2
     FROM tran_data_history t, win
    WHERE t.tran_code IN (28, 29, 30, 32, 37, 38)
      AND t.item IN (SELECT item FROM items)
      AND t.tran_date BETWEEN win.d_from AND win.d_to
),
-- one row per SHIPSKU item / source / tran code / location / component
comp AS (
   SELECT s.item          AS ship_item,
          s.distro_no,
          t.src,
          t.tran_code,
          t.location,
          t.ref_no_2,
          t.item          AS comp_item,
          MIN(t.tran_date) AS tran_date,
          SUM(t.units)      AS units,
          SUM(t.total_cost) AS total_cost,
          SUM(t.total_retail) AS total_retail,
          NVL(MAX(vpq.qty), 1) AS comp_qty
     FROM ship s
     JOIN tran t
       ON t.ref_no_1 = s.distro_no
      AND (   (t.ref_pack_no IS NULL AND t.item = s.item)
           OR  t.ref_pack_no = s.item)
     LEFT JOIN v_packsku_qty vpq
       ON vpq.pack_no = t.ref_pack_no
      AND vpq.item    = t.item
    GROUP BY s.item, s.distro_no, t.src, t.tran_code, t.location, t.ref_no_2, t.item
),
-- roll components up to the SHIPSKU item (pack units = component units / qty in pack)
booked AS (
   SELECT ship_item, distro_no, src, tran_code, location, ref_no_2,
          MIN(tran_date)                 AS tran_date,
          COUNT(*)                       AS components,
          MAX(units / comp_qty)          AS ship_units,
          MIN(units / comp_qty)          AS ship_units_min,
          SUM(total_cost)                AS total_cost,
          SUM(total_retail)              AS total_retail
     FROM comp
    GROUP BY ship_item, distro_no, src, tran_code, location, ref_no_2
)
SELECT s.item,
       s.pack_ind,
       s.distro_type,
       s.distro_no,
       s.from_vloc,
       s.ship_date,
       s.qty_expected,
       s.shipsku_unit_cost,
       (SELECT MAX(c.ship_cost)
          FROM als_int_ci_ship_cost c
         WHERE c.shipment_no = s.shipment
           AND c.item IN (s.item, (SELECT MAX(hb.part_number) FROM als_int_hb_attribs hb
                                    WHERE hb.rms_item_id = s.item)))            AS our_ship_cost,
       b.src,
       b.tran_code,
       b.location,
       b.ref_no_2,
       b.tran_date,
       b.components,
       b.ship_units,
       CASE WHEN b.ship_units != b.ship_units_min THEN 'UNEVEN PACK COMPONENTS' END AS pack_check,
       b.total_cost,
       ROUND(b.total_cost / NULLIF(b.ship_units, 0), 4)                          AS booked_unit_cost,
       b.total_retail,
       ROUND(b.total_retail / NULLIF(b.ship_units, 0), 4)                        AS booked_unit_retail,
       -- what V2 uses: TOTAL_RETAIL on tran 38, TOTAL_COST on tran 32
       CASE b.tran_code WHEN 38 THEN ROUND(b.total_retail / NULLIF(b.ship_units, 0), 4)
                        WHEN 32 THEN ROUND(b.total_cost   / NULLIF(b.ship_units, 0), 4)
       END                                                                       AS v2_unit_amount,
       ROUND(s.shipsku_unit_cost - b.total_cost / NULLIF(b.ship_units, 0), 4)    AS shipsku_minus_booked
  FROM ship s
  LEFT JOIN booked b
    ON b.ship_item = s.item
   AND b.distro_no = s.distro_no
 ORDER BY s.item, s.distro_no, b.tran_code, b.location, b.src;


/* R2. Exchange rate in force on the ship date, per exchange type, for the from-loc
       currency and the primary currency (latest effective_date <= ship_date). */
SELECT cr.currency_code, cr.exchange_type, cr.effective_date, cr.exchange_rate,
       sh.ship_date
  FROM currency_rates cr,
       shipment sh
 WHERE sh.shipment = &shipment_no
   AND cr.currency_code IN (
          (SELECT w.currency_code FROM wh w WHERE w.wh = sh.from_loc),
          (SELECT so.currency_code FROM system_options so))
   AND cr.effective_date = (SELECT MAX(c2.effective_date)
                              FROM currency_rates c2
                             WHERE c2.currency_code = cr.currency_code
                               AND c2.exchange_type = cr.exchange_type
                               AND c2.effective_date <= sh.ship_date)
 ORDER BY cr.currency_code, cr.exchange_type;


/* R3. V1 / V2 preview per SHIPSKU line, next to what RMS booked.
       v1_preview = (UNIT_COST - price-based value charges) / (1 + other value %), the
                    V1 formula (GET_CHRG_SPLIT) for non-pack lines without specific comps;
                    packs and lines with specific ('S') comps show NULL here (the package
                    handles them via CALC_COMP / PCT_IN_PACK). Price-based only when the
                    transfer is SG / IC AND TSF_PRICE is set; otherwise value charges are
                    a % of the WAC at ship time.
       v2_booked  = what V2 reads: tran 32 / 38 at the from-loc, ref_no_1 = distro,
                    ref_no_2 = shipment, units > 0, amount = TOTAL_RETAIL on 38 /
                    TOTAL_COST on 32, from the first of TRAN_DATA,
                    IF_TRAN_DATA, TRAN_DATA_HISTORY that has rows; per item / component
                    SUM(total_cost) / SUM(units) over its carton rows (total_cost is
                    rounded per carton, so one carton alone can be off), pack =
                    SUM(component unit cost * qty in pack).
       v2_rows    = rows found in that table (cartons x components) - for information.
       Both should equal booked to 4 dp. Charge rows: transfer-level only (shipment NULL),
       as ADJUST_SHORTAGE reads them. If a table does not exist, delete its branch in td. */
WITH ln AS (
   SELECT sk.shipment, sk.seq_no, sk.item, sk.distro_type, sk.distro_no,
          NVL(sk.qty_expected, 0) AS qty_expected,
          sk.unit_cost, sh.ship_date, sh.to_loc AS ship_to_loc,
          im.pack_ind, im.pack_type,
          NVL(th.from_loc, ah.wh) AS from_vloc,
          th.to_loc               AS tsf_to_loc,
          th.tsf_type,
          (SELECT MIN(td.tsf_seq_no) FROM tsfdetail td
            WHERE td.tsf_no = sk.distro_no AND td.item = sk.item)          AS tsf_seq_no,
          (SELECT MAX(td.tsf_price) KEEP (DENSE_RANK FIRST ORDER BY td.tsf_seq_no)
             FROM tsfdetail td
            WHERE td.tsf_no = sk.distro_no AND td.item = sk.item)          AS tsf_price
     FROM shipsku sk
     JOIN shipment sh          ON sh.shipment = sk.shipment
     JOIN item_master im       ON im.item     = sk.item
     LEFT JOIN tsfhead th      ON sk.distro_type = 'T' AND th.tsf_no   = sk.distro_no
     LEFT JOIN alloc_header ah ON sk.distro_type = 'A' AND ah.alloc_no = sk.distro_no
                              AND ah.item = sk.item
    WHERE sk.shipment = &shipment_no
),
chg AS (
   SELECT l.seq_no, t.comp_id, e.calc_basis, t.comp_rate, t.comp_currency
     FROM ln l
     JOIN tsfdetail_chrg t
       ON l.distro_type  = 'T'
      AND t.tsf_no       = l.distro_no
      AND t.tsf_seq_no   = l.tsf_seq_no
      AND t.from_loc     = l.from_vloc
      AND t.to_loc       = l.tsf_to_loc
      AND t.item         = l.item
      AND t.pack_item   IS NULL
      AND t.shipment    IS NULL
     JOIN elc_comp e ON e.comp_id = t.comp_id AND e.up_chrg_type IN ('P', 'E')
   UNION ALL
   SELECT l.seq_no, a.comp_id, e.calc_basis, a.comp_rate, a.comp_currency
     FROM ln l
     JOIN alloc_chrg a
       ON l.distro_type  = 'A'
      AND a.alloc_no     = l.distro_no
      AND a.item         = l.item
      AND a.pack_item   IS NULL
      AND (   a.to_loc = l.ship_to_loc
           OR a.to_loc IN (SELECT w.wh FROM wh w WHERE w.physical_wh = l.ship_to_loc
                                                   AND w.wh != w.physical_wh))
     JOIN elc_comp e ON e.comp_id = a.comp_id AND e.up_chrg_type IN ('P', 'E')
),
split AS (
   SELECT l.seq_no,
          LISTAGG(c.comp_id || ' ' || c.calc_basis || ' ' || c.comp_rate || ' ' || c.comp_currency, ', ')
             WITHIN GROUP (ORDER BY c.comp_id)                                AS comps,
          SUM(CASE WHEN c.calc_basis = 'V' AND l.tsf_type IN ('SG', 'IC') AND l.tsf_price IS NOT NULL
                   THEN l.tsf_price * c.comp_rate / 100 END)                  AS fixed_chrg,
          SUM(CASE WHEN c.calc_basis = 'V' AND NOT (l.tsf_type IN ('SG', 'IC') AND l.tsf_price IS NOT NULL)
                   THEN c.comp_rate / 100 END)                                AS value_pct,
          COUNT(CASE WHEN c.calc_basis != 'V' THEN 1 END)                     AS spec_comps
     FROM ln l
     LEFT JOIN chg c ON c.seq_no = l.seq_no
    GROUP BY l.seq_no
),
td AS (
   SELECT 1 AS prio, t.item, t.ref_pack_no, t.location, t.tran_date, t.tran_code, t.units, t.total_cost, t.total_retail, t.ref_no_1, t.ref_no_2 FROM tran_data t
    WHERE t.ref_no_2 = &shipment_no AND t.tran_code IN (32, 38) AND t.units > 0
   UNION ALL
   SELECT 2, t.item, t.ref_pack_no, t.location, t.tran_date, t.tran_code, t.units, t.total_cost, t.total_retail, t.ref_no_1, t.ref_no_2 FROM if_tran_data t
    WHERE t.ref_no_2 = &shipment_no AND t.tran_code IN (32, 38) AND t.units > 0
   UNION ALL
   SELECT 3, t.item, t.ref_pack_no, t.location, t.tran_date, t.tran_code, t.units, t.total_cost, t.total_retail, t.ref_no_1, t.ref_no_2 FROM tran_data_history t
    WHERE t.ref_no_2 = &shipment_no AND t.tran_code IN (32, 38) AND t.units > 0
      AND t.tran_date BETWEEN (SELECT TRUNC(ship_date) - 1 FROM shipment WHERE shipment = &shipment_no)
                          AND (SELECT TRUNC(ship_date) + 7 FROM shipment WHERE shipment = &shipment_no)
),
-- carton rows of each SHIPSKU line, per source table
bk_rows AS (
   SELECT l.seq_no, d.prio, d.item,
          CASE WHEN d.tran_code = 38 THEN d.total_retail ELSE d.total_cost END AS total_cost,
          d.units,
          NVL(v.qty, 1)          AS comp_qty,
          COUNT(*) OVER (PARTITION BY l.seq_no, d.prio) AS rows_in_src
     FROM ln l
     JOIN td d
       ON d.location = l.from_vloc
      AND d.ref_no_1 = l.distro_no
      AND (   (d.item = l.item AND d.ref_pack_no IS NULL)
           OR  d.ref_pack_no = l.item)
     LEFT JOIN v_packsku_qty v ON v.pack_no = d.ref_pack_no AND v.item = d.item
),
bk_comp AS (
   SELECT seq_no, prio, item,
          SUM(total_cost) / SUM(units) AS unit_cost,
          MAX(comp_qty)                AS comp_qty,
          MAX(rows_in_src)             AS rows_in_src
     FROM bk_rows
    GROUP BY seq_no, prio, item
),
bk AS (
   SELECT seq_no, prio,
          SUM(unit_cost * comp_qty) AS booked,
          MAX(rows_in_src)          AS rows_in_src,
          COUNT(*)                  AS comps_found
     FROM bk_comp
    GROUP BY seq_no, prio
),
bk1 AS (
   SELECT seq_no,
          MIN(prio)                                                AS prio,
          MAX(booked)      KEEP (DENSE_RANK FIRST ORDER BY prio)   AS v2_booked,
          MAX(rows_in_src) KEEP (DENSE_RANK FIRST ORDER BY prio)   AS v2_rows,
          MAX(comps_found) KEEP (DENSE_RANK FIRST ORDER BY prio)   AS v2_comps
     FROM bk
    GROUP BY seq_no
)
SELECT l.seq_no, l.item, l.pack_ind, l.pack_type, l.distro_type, l.distro_no, l.tsf_seq_no,
       l.from_vloc, l.ship_date, l.tsf_type, l.tsf_price, l.qty_expected, l.unit_cost,
       s.comps, s.fixed_chrg, s.value_pct, s.spec_comps,
       CASE WHEN l.pack_ind = 'N' AND s.spec_comps = 0 AND l.unit_cost IS NOT NULL
            THEN ROUND((l.unit_cost - NVL(s.fixed_chrg, 0)) / (1 + NVL(s.value_pct, 0)), 4)
       END                                                                    AS v1_preview,
       DECODE(b.prio, 1, 'TRAN_DATA', 2, 'IF_TRAN_DATA', 3, 'TRAN_DATA_HISTORY') AS v2_source,
       b.v2_rows,
       b.v2_comps,
       ROUND(b.v2_booked, 4)                                                  AS v2_booked,
       CASE WHEN l.pack_ind = 'N' AND s.spec_comps = 0 AND l.unit_cost IS NOT NULL
            THEN ROUND((l.unit_cost - NVL(s.fixed_chrg, 0)) / (1 + NVL(s.value_pct, 0)) - b.v2_booked, 4)
       END                                                                    AS v1_minus_booked
  FROM ln l
  JOIN split s   ON s.seq_no = l.seq_no
  LEFT JOIN bk1 b ON b.seq_no = l.seq_no
 ORDER BY l.item, l.seq_no;


/* R4. Cost decimals of the from-loc and primary currencies (CONVERT rounds to these
       unless called with rounding 'N'). */
SELECT c.currency_code, c.currency_cost_dec, c.currency_rtl_dec
  FROM currencies c
 WHERE c.currency_code IN (
          (SELECT w.currency_code FROM wh w, shipment sh
            WHERE sh.shipment = &shipment_no AND w.wh = sh.from_loc),
          (SELECT so.currency_code FROM system_options so));
