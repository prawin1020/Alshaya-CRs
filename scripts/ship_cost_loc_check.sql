/* =============================================================================
   ship_cost_loc_check.sql   (read-only, RMS_RO, F5)

   For the error ERROR_CURR_LOCATION @1<loc type> @2<location> raised by
   CURRENCY_SQL.GET_CURR_LOC during ALS_INT_CI_SHIP_COST_PKG.LOAD_SHIP_COST:
   the location was looked up with a loc type it does not exist under.
   Shows what the location is, and which transfers / allocations of shipments use it.
   ============================================================================= */
SET DEFINE ON
DEFINE loc = 800077

/* L1. What the location is */
SELECT 'WH' AS found_in, w.wh AS loc, w.physical_wh, w.tsf_entity_id, w.currency_code
  FROM wh w WHERE w.wh = &loc
UNION ALL
SELECT 'STORE', s.store, NULL, s.tsf_entity_id, s.currency_code
  FROM store s WHERE s.store = &loc;

/* L2. Transfers with the location as from / to, and the loc type they carry */
SELECT th.tsf_no, th.tsf_type, th.status,
       th.from_loc, th.from_loc_type, th.to_loc, th.to_loc_type,
       (SELECT COUNT(*) FROM shipsku sk WHERE sk.distro_type = 'T' AND sk.distro_no = th.tsf_no) AS shipsku_lines
  FROM tsfhead th
 WHERE th.from_loc = &loc OR th.to_loc = &loc
 ORDER BY th.tsf_no DESC
 FETCH FIRST 50 ROWS ONLY;

/* L3. Transfers whose loc type does not match WH / STORE (any location) - shipped ones */
SELECT th.tsf_no, th.from_loc, th.from_loc_type, th.to_loc, th.to_loc_type,
       CASE WHEN th.from_loc_type = 'S' AND NOT EXISTS (SELECT 1 FROM store s WHERE s.store = th.from_loc) THEN 'FROM S not a store'
            WHEN th.from_loc_type = 'W' AND NOT EXISTS (SELECT 1 FROM wh w WHERE w.wh = th.from_loc)       THEN 'FROM W not a WH' END AS from_issue,
       CASE WHEN th.to_loc_type = 'S' AND NOT EXISTS (SELECT 1 FROM store s WHERE s.store = th.to_loc)     THEN 'TO S not a store'
            WHEN th.to_loc_type = 'W' AND NOT EXISTS (SELECT 1 FROM wh w WHERE w.wh = th.to_loc)           THEN 'TO W not a WH' END AS to_issue
  FROM tsfhead th
 WHERE EXISTS (SELECT 1 FROM shipsku sk WHERE sk.distro_type = 'T' AND sk.distro_no = th.tsf_no)
   AND (   (th.from_loc_type = 'S' AND NOT EXISTS (SELECT 1 FROM store s WHERE s.store = th.from_loc))
        OR (th.from_loc_type = 'W' AND NOT EXISTS (SELECT 1 FROM wh w WHERE w.wh = th.from_loc))
        OR (th.to_loc_type   = 'S' AND NOT EXISTS (SELECT 1 FROM store s WHERE s.store = th.to_loc))
        OR (th.to_loc_type   = 'W' AND NOT EXISTS (SELECT 1 FROM wh w WHERE w.wh = th.to_loc)))
 FETCH FIRST 50 ROWS ONLY;

/* L4. Allocation destinations with the location, and their loc type */
SELECT ad.alloc_no, ah.wh AS alloc_from_wh, ad.to_loc, ad.to_loc_type, ad.qty_allocated
  FROM alloc_detail ad
  JOIN alloc_header ah ON ah.alloc_no = ad.alloc_no
 WHERE ad.to_loc = &loc
 ORDER BY ad.alloc_no DESC
 FETCH FIRST 50 ROWS ONLY;

/* L5. Shipments to / from the location */
SELECT sh.shipment, sh.from_loc, sh.from_loc_type, sh.to_loc, sh.to_loc_type, sh.ship_date
  FROM shipment sh
 WHERE sh.from_loc = &loc OR sh.to_loc = &loc
 ORDER BY sh.shipment DESC
 FETCH FIRST 20 ROWS ONLY;
