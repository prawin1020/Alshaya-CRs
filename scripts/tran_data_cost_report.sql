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
          t.tran_code, t.units, t.total_cost, t.ref_no_1, t.ref_no_2
     FROM tran_data t, win
    WHERE t.tran_code IN (28, 29, 30, 32, 37, 38)
      AND t.item IN (SELECT item FROM items)
      AND t.tran_date BETWEEN win.d_from AND win.d_to
   UNION ALL
   SELECT 'IF_TRAN_DATA', t.item, t.ref_pack_no, t.location, t.loc_type, t.tran_date,
          t.tran_code, t.units, t.total_cost, t.ref_no_1, t.ref_no_2
     FROM if_tran_data t, win
    WHERE t.tran_code IN (28, 29, 30, 32, 37, 38)
      AND t.item IN (SELECT item FROM items)
      AND t.tran_date BETWEEN win.d_from AND win.d_to
   UNION ALL
   SELECT 'TRAN_DATA_HISTORY', t.item, t.ref_pack_no, t.location, t.loc_type, t.tran_date,
          t.tran_code, t.units, t.total_cost, t.ref_no_1, t.ref_no_2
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
          SUM(total_cost)                AS total_cost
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
