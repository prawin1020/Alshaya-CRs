create or replace PACKAGE BODY ALS_INT_CI_SHIP_COST_PKG AS
--desc ALS_INT_CI_SHIP_COST;
------------------------------------------------------------------------------------------
-- Change history
-- 04-Nov-2026  SHIP_COST now holds the shipment unit cost EXCLUDING up-charges.
--
--   SHIPSKU.UNIT_COST is stamped at ship time as (from-loc WAC + up-charges) in the
--   from-loc currency. Base RMS strips the up-charge back out when it reverses a
--   shipment (STOCK_ORDER_RECONCILE_SQL.ADJUST_SHORTAGE / TRANSFER_COST_SQL.RECALC_WAC):
--
--      UP_CHARGE_SQL.CALC_TSF_ALLOC_ITEM_LOC_CHRGS  -> total charges, PRIMARY currency
--      CURRENCY_SQL.CONVERT_BY_LOCATION (from-loc)  -> total charges, FROM-LOC currency
--      net cost = SHIPSKU.UNIT_COST - charges in from-loc currency
--
--   The same derivation is applied here per SHIPSKU line, before aggregation,
--   for both distro types:
--      Transfers   ('T') -> TSFHEAD / TSFDETAIL     -> TSFDETAIL_CHRG
--      Allocations ('A') -> ALLOC_HEADER / ALLOC_DETAIL -> ALLOC_CHRG
--
--   Packs are costed at PACK level (SHIPSKU.UNIT_COST and up-charge both per pack).
--
--   SHIP_COST is a per-unit cost, quantity-weighted across all distros / cartons of
--   the item on the shipment:  SUM(net_unit_cost * qty_expected) / SUM(qty_expected).
--   (Previously a simple AVG of SHIPSKU.UNIT_COST.)
--
-- 02-Dec-2026  Fix SHIP_QTY / SHIP_COST multiplied by duplicate join rows.
--
--   Shipment 593593 (900009 -> 900004, 2 SHIPSKU lines, qty 2 + 22) was written as
--   SHIP_QTY 44 + 484, i.e. 22x, because ALS_INT_CROSS_REF has one row per
--   brand AND per virtual WH for each physical WH (22 active rows for 900009).
--   Changes in C_SHIP_LINES, both branches:
--     - ALS_INT_CROSS_REF is now an EXISTS filter on physical WH + item brand
--       (XR.BRAND = SUBSTR(DIV_NAME,1,3)) + ATTRIBUTE_36 = 'Y'. It supplies no
--       output column, so it must never add rows.
--     - ALS_INT_ASN_STG is now an EXISTS filter, so a shipment with more than one
--       'TSF'/'Create' ASN row in the window is not counted twice.
--     - TSFDETAIL is no longer joined. An item on several TSF_SEQ_NO lines repeated
--       every SHIPSKU line once per seq. The seq is only needed for the up-charge
--       lookup, so it is taken as MIN(TSF_SEQ_NO) of the item on the transfer.
--     - TSFHEAD stays: it is one row per transfer and gives the virtual from/to
--       WH that TSFDETAIL_CHRG is keyed on (SHIPMENT holds the physical WH).
--     - XR.ATTRIBUTE_1 is compared with TO_CHAR(W.WH) instead of an implicit
--       VARCHAR2 -> NUMBER conversion.
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Cache of up-charge per distro / item / from-loc / to-loc so the up-charge engine
-- is called once per combination within a run.
------------------------------------------------------------------------------------------
TYPE T_CHRG_CACHE IS TABLE OF NUMBER INDEX BY VARCHAR2(400);
LP_chrg_cache  T_CHRG_CACHE;

------------------------------------------------------------------------------------------
-- Function : GET_UPCHRG_FROM_LOC
-- Purpose  : Returns total (profit + expense) up-charge per unit for one transfer /
--            allocation line, in the FROM location's currency. Mirrors the logic in
--            STOCK_ORDER_RECONCILE_SQL.ADJUST_SHORTAGE (L_charge_from_loc).
--            For packs the item is passed with pack_item = NULL, so UP_CHARGE_SQL
--            returns the pack-level charge (buyer pack = sum of component charge * qty),
--            consistent with SHIPSKU.UNIT_COST being a pack-level cost.
--            Franchise transfers return 0 (handled inside UP_CHARGE_SQL).
--            I_distro_type 'T' -> TSFDETAIL_CHRG (tsf_no, tsf_seq_no, from_loc, to_loc, item)
--            I_distro_type 'A' -> ALLOC_CHRG     (alloc_no, to_loc, item); tsf_seq_no is
--                                 passed as NULL, same as ADJUST_SHORTAGE's 'A' branch.
------------------------------------------------------------------------------------------
FUNCTION GET_UPCHRG_FROM_LOC
(
   O_error_message   IN OUT RTK_ERRORS.RTK_TEXT%TYPE,
   O_chrg_from_loc   IN OUT NUMBER,
   I_distro_type     IN     SHIPSKU.DISTRO_TYPE%TYPE,
   I_distro_no       IN     SHIPSKU.DISTRO_NO%TYPE,
   I_tsf_seq_no      IN     TSFDETAIL.TSF_SEQ_NO%TYPE,
   I_item            IN     SHIPSKU.ITEM%TYPE,
   I_from_loc        IN     SHIPMENT.FROM_LOC%TYPE,
   I_from_loc_type   IN     SHIPMENT.FROM_LOC_TYPE%TYPE,
   I_to_loc          IN     SHIPMENT.TO_LOC%TYPE,
   I_to_loc_type     IN     SHIPMENT.TO_LOC_TYPE%TYPE
)
RETURN BOOLEAN
IS
   L_key                 VARCHAR2(400);
   L_total_chrgs_prim    ITEM_EXP_DETAIL.EST_EXP_VALUE%TYPE := 0;
   L_profit_chrgs_to_loc NUMBER := 0;
   L_exp_chrgs_to_loc    NUMBER := 0;
BEGIN
   L_key := I_distro_type || '|' || I_distro_no || '|' || I_tsf_seq_no || '|' ||
            I_item        || '|' || I_from_loc  || '|' || I_from_loc_type || '|' ||
            I_to_loc      || '|' || I_to_loc_type;

   if LP_chrg_cache.EXISTS(L_key) then
      O_chrg_from_loc := LP_chrg_cache(L_key);
      return TRUE;
   end if;

   -- Same call pattern as ADJUST_SHORTAGE (shipment / ship_seq_no passed as NULL)
   if UP_CHARGE_SQL.CALC_TSF_ALLOC_ITEM_LOC_CHRGS(O_error_message,
                                                  L_total_chrgs_prim,
                                                  L_profit_chrgs_to_loc,
                                                  L_exp_chrgs_to_loc,
                                                  I_distro_type,                                  -- 'T' / 'A'
                                                  I_distro_no,
                                                  CASE WHEN I_distro_type = 'T' THEN I_tsf_seq_no ELSE NULL END, -- tsf_seq_no
                                                  NULL,                                           -- shipment
                                                  NULL,                                           -- ship_seq_no
                                                  I_item,
                                                  NULL,                                           -- pack_item
                                                  I_from_loc,
                                                  I_from_loc_type,
                                                  I_to_loc,
                                                  I_to_loc_type) = FALSE then
      return FALSE;
   end if;

   -- Primary currency -> from-loc currency (SHIPSKU.UNIT_COST is in from-loc currency)
   O_chrg_from_loc := 0;
   if NVL(L_total_chrgs_prim, 0) != 0 then
      if CURRENCY_SQL.CONVERT_BY_LOCATION(O_error_message,
                                          NULL,
                                          NULL,
                                          NULL,
                                          I_from_loc,
                                          I_from_loc_type,
                                          NULL,
                                          L_total_chrgs_prim,
                                          O_chrg_from_loc,
                                          'C',
                                          NULL,
                                          NULL) = FALSE then
         return FALSE;
      end if;
   end if;

   O_chrg_from_loc       := NVL(O_chrg_from_loc, 0);
   LP_chrg_cache(L_key)  := O_chrg_from_loc;

   return TRUE;

END GET_UPCHRG_FROM_LOC;
------------------------------------------------------------------------------------------

FUNCTION LOAD_SHIP_COST
(
   O_error_message IN OUT RTK_ERRORS.RTK_TEXT%TYPE
)
RETURN BOOLEAN
IS
   L_program           VARCHAR2(100) := 'ALS_INT_CI_SHIP_COST_PKG.LOAD_SHIP_COST';

   L_last_update_date  TIMESTAMP;
   L_curr_watermark    TIMESTAMP;
   L_rows_loaded       NUMBER := 0;

   L_chrg_from_loc     NUMBER;
   L_net_unit_cost     NUMBER;
   L_grp_key           VARCHAR2(400);
   L_idx               VARCHAR2(400);

   UPCHRG_CALC_ERROR       EXCEPTION;

   ------------------------------------------------------------------
   -- Shipment lines at SHIPSKU grain (same filters as before), plus
   -- the distro attributes the up-charge engine needs. Split into a
   -- TSF branch and an ALLOC branch (UNION ALL), following the same
   -- pattern as STOCK_ORDER_RECONCILE_SQL's C_ITEM cursor, because the
   -- charge tables are keyed on these from/to locations:
   --
   --  Branch 1 - Transfers  (SHIPSKU.DISTRO_TYPE = 'T') -> TSFDETAIL_CHRG
   --     from = TSFHEAD.FROM_LOC (virtual WH)
   --     to   = TSFHEAD.TO_LOC
   --     seq  = MIN(TSFDETAIL.TSF_SEQ_NO) of the item on the transfer
   --            (scalar subquery, so SHIPSKU lines are never repeated)
   --
   --  Branch 2 - Allocations (SHIPSKU.DISTRO_TYPE = 'A') -> ALLOC_CHRG
   --     from = ALLOC_HEADER.WH (virtual WH; drives value-based comps)
   --     to   = ALLOC_DETAIL.TO_LOC: the store itself, or the virtual
   --            WH whose PHYSICAL_WH is SHIPMENT.TO_LOC
   --     ALLOC_CHRG is keyed on ALLOC_NO + TO_LOC + ITEM (+ PACK_ITEM)
   ------------------------------------------------------------------
   CURSOR C_SHIP_LINES IS
      -------------------------------------------------------------
      -- Branch 1 : Transfers
      -------------------------------------------------------------
      SELECT SH.SHIPMENT,
             SH.BOL_NO,
             NVL(HB.PART_NUMBER, SK.ITEM)    CI_ITEM,
             SK.ITEM                         RMS_ITEM,
             SH.FROM_LOC,
             W.WH_NAME_SECONDARY             LEGACY_FROM_LOC,
             W.CURRENCY_CODE,
             SUBSTR(DV.DIV_NAME,1,3)         BRAND,
             SUM(NVL(SK.QTY_EXPECTED,0))          QTY_EXPECTED,
             AVG(SK.UNIT_COST) UNIT_COST,
             SK.DISTRO_TYPE,
             SK.DISTRO_NO,
             (SELECT MIN(TD.TSF_SEQ_NO)
                FROM TSFDETAIL TD
               WHERE TD.TSF_NO = SK.DISTRO_NO
                 AND TD.ITEM   = SK.ITEM)    TSF_SEQ_NO,
             TH.FROM_LOC                     CHRG_FROM_LOC,
             TH.FROM_LOC_TYPE                CHRG_FROM_LOC_TYPE,
             TH.TO_LOC                       CHRG_TO_LOC,
             TH.TO_LOC_TYPE                  CHRG_TO_LOC_TYPE
        FROM SHIPMENT           SH,
             SHIPSKU            SK,
             WH                 W,
             ALS_INT_HB_ATTRIBS HB,
             V_ITEM_MASTER      IM,
             DIVISION           DV,
             TSFHEAD            TH
       WHERE SH.SHIPMENT      = SK.SHIPMENT
         AND SH.FROM_LOC      = W.WH
         AND SK.ITEM          = IM.ITEM
         AND IM.DIVISION      = DV.DIVISION
         AND SK.ITEM          = HB.RMS_ITEM_ID(+)
         AND SH.FROM_LOC_TYPE = 'W'
         -- ASN created in this run's window (filter only: one row per SHIPSKU line)
         AND EXISTS (SELECT 1
                       FROM ALS_INT_ASN_STG ASN
                      WHERE ASN.SHIPMENT_NO      = SH.SHIPMENT
                        AND ASN.DOC_TYPE         = 'TSF'
                        AND ASN.ACTION_TYPE      = 'Create'
                        AND ASN.CREATE_DATETIME  >  L_last_update_date
                        AND ASN.CREATE_DATETIME  <= L_curr_watermark)
         -- From WH enabled for the item's brand. Cross-ref has one row per
         -- brand and per virtual WH for each physical WH, so filter only.
         AND EXISTS (SELECT 1
                       FROM ALS_INT_CROSS_REF XR
                      WHERE XR.ENTITY_TYPE   = 'WAREHOUSE'
                        AND XR.ATTRIBUTE_1   = TO_CHAR(W.WH)
                        AND XR.BRAND         = SUBSTR(DV.DIV_NAME,1,3)
                        AND XR.ATTRIBUTE_36  = 'Y')
         --
         AND SK.DISTRO_TYPE   = 'T'
         AND SK.DISTRO_NO     = TH.TSF_NO
	  GROUP BY SH.SHIPMENT,
             SH.BOL_NO,
             NVL(HB.PART_NUMBER, SK.ITEM)    ,
             SK.ITEM                         ,
             SH.FROM_LOC,
             W.WH_NAME_SECONDARY             ,
             W.CURRENCY_CODE,
             SUBSTR(DV.DIV_NAME,1,3)         ,
             SK.DISTRO_TYPE,
             SK.DISTRO_NO,
             TH.FROM_LOC                     ,
             TH.FROM_LOC_TYPE                ,
             TH.TO_LOC                       ,
             TH.TO_LOC_TYPE
      UNION ALL
      -------------------------------------------------------------
      -- Branch 2 : Allocations
      -------------------------------------------------------------
      SELECT SH.SHIPMENT,
             SH.BOL_NO,
             NVL(HB.PART_NUMBER, SK.ITEM)    CI_ITEM,
             SK.ITEM                         RMS_ITEM,
             SH.FROM_LOC,
             W.WH_NAME_SECONDARY             LEGACY_FROM_LOC,
             W.CURRENCY_CODE,
             SUBSTR(DV.DIV_NAME,1,3)         BRAND,
             SUM(NVL(SK.QTY_EXPECTED,0))          QTY_EXPECTED,
             AVG(SK.UNIT_COST)               UNIT_COST,
             SK.DISTRO_TYPE,
             SK.DISTRO_NO,
             NULL                            TSF_SEQ_NO,
             AH.WH                           CHRG_FROM_LOC,
             'W'                             CHRG_FROM_LOC_TYPE,
             AD.TO_LOC                       CHRG_TO_LOC,
             AD.TO_LOC_TYPE                  CHRG_TO_LOC_TYPE
        FROM SHIPMENT           SH,
             SHIPSKU            SK,
             WH                 W,
             ALS_INT_HB_ATTRIBS HB,
             V_ITEM_MASTER      IM,
             DIVISION           DV,
             ALLOC_HEADER       AH,
             ALLOC_DETAIL       AD,
             WH                 VW
       WHERE SH.SHIPMENT      = SK.SHIPMENT
         AND SH.FROM_LOC      = W.WH
         AND SK.ITEM          = IM.ITEM
         AND IM.DIVISION      = DV.DIVISION
         AND SK.ITEM          = HB.RMS_ITEM_ID(+)
         AND SH.FROM_LOC_TYPE = 'W'
         -- ASN created in this run's window (filter only: one row per SHIPSKU line)
         AND EXISTS (SELECT 1
                       FROM ALS_INT_ASN_STG ASN
                      WHERE ASN.SHIPMENT_NO      = SH.SHIPMENT
                        AND ASN.DOC_TYPE         = 'TSF'
                        AND ASN.ACTION_TYPE      = 'Create'
                        AND ASN.CREATE_DATETIME  >  L_last_update_date
                        AND ASN.CREATE_DATETIME  <= L_curr_watermark)
         -- From WH enabled for the item's brand. Cross-ref has one row per
         -- brand and per virtual WH for each physical WH, so filter only.
         AND EXISTS (SELECT 1
                       FROM ALS_INT_CROSS_REF XR
                      WHERE XR.ENTITY_TYPE   = 'WAREHOUSE'
                        AND XR.ATTRIBUTE_1   = TO_CHAR(W.WH)
                        AND XR.BRAND         = SUBSTR(DV.DIV_NAME,1,3)
                        AND XR.ATTRIBUTE_36  = 'Y')
         --
         AND SK.DISTRO_TYPE   = 'A'
         AND SK.DISTRO_NO     = AH.ALLOC_NO
         AND SK.ITEM          = AH.ITEM
         AND AH.ALLOC_NO      = AD.ALLOC_NO
         -- Store: AD.TO_LOC = shipment to-loc.
         -- WH   : AD.TO_LOC is the virtual WH under the shipment's physical WH.
         -- (same resolution as STOCK_ORDER_RECONCILE_SQL C_ITEM allocation branch)
         AND AD.TO_LOC        = DECODE(AD.TO_LOC_TYPE, 'W', VW.WH, SH.TO_LOC)
         AND VW.WH(+)         = AD.TO_LOC
         AND VW.PHYSICAL_WH(+)= SH.TO_LOC
	GROUP BY SH.SHIPMENT,
             SH.BOL_NO,
             NVL(HB.PART_NUMBER, SK.ITEM)    ,
             SK.ITEM                         ,
             SH.FROM_LOC,
             W.WH_NAME_SECONDARY             ,
             W.CURRENCY_CODE,
             SUBSTR(DV.DIV_NAME,1,3)         ,
             SK.DISTRO_TYPE,
             SK.DISTRO_NO,
             NULL                            ,
             AH.WH                           ,
             'W'                             ,
             AD.TO_LOC                       ,
             AD.TO_LOC_TYPE;

   TYPE T_LINE_TAB IS TABLE OF C_SHIP_LINES%ROWTYPE;
   L_lines             T_LINE_TAB;

   ------------------------------------------------------------------
   -- Aggregation buffer (replaces the GROUP BY of the old INSERT)
   ------------------------------------------------------------------
   TYPE T_AGG_REC IS RECORD
   (
      SHIPMENT          ALS_INT_CI_SHIP_COST.SHIPMENT_NO%TYPE,
      BOL_NO            ALS_INT_CI_SHIP_COST.BOL_NO%TYPE,
      ITEM              ALS_INT_CI_SHIP_COST.ITEM%TYPE,
      FROM_LOC          ALS_INT_CI_SHIP_COST.FROM_LOC%TYPE,
      LEGACY_FROM_LOC   ALS_INT_CI_SHIP_COST.LEGACY_FROM_LOC%TYPE,
      CURRENCY_CODE     ALS_INT_CI_SHIP_COST.CURRENCY_CODE%TYPE,
      BRAND             ALS_INT_CI_SHIP_COST.BRAND%TYPE,
      SHIP_QTY          NUMBER,   -- total shipped qty (all lines)
      COST_EXT          NUMBER,   -- SUM(net unit cost * qty) for costed lines
      COST_QTY          NUMBER,   -- SUM(qty) for costed lines (weight)
      COST_SUM          NUMBER,   -- SUM(net unit cost)  - fallback only
      COST_CNT          NUMBER    -- COUNT(costed lines) - fallback only
   );
   TYPE T_AGG_MAP IS TABLE OF T_AGG_REC INDEX BY VARCHAR2(400);
   TYPE T_AGG_TAB IS TABLE OF T_AGG_REC INDEX BY PLS_INTEGER;

   L_agg_map           T_AGG_MAP;
   L_agg_tab           T_AGG_TAB;

BEGIN

   LP_chrg_cache.DELETE;

   ------------------------------------------------------------------
   -- Set current watermark (always SYSDATE - 60 seconds)
   ------------------------------------------------------------------
   L_curr_watermark :=
      SYSTIMESTAMP - NUMTODSINTERVAL(60,'SECOND');

   ------------------------------------------------------------------
   -- Get previous watermark
   ------------------------------------------------------------------
   BEGIN
      SELECT MAX_UPDATE_DATETIME
        INTO L_last_update_date
        FROM ALS_INT_RMS_DEL_CTL
       WHERE MODULE = 'ALS_INT_CI_SHIP_COST';

   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         L_last_update_date :=
            SYSTIMESTAMP - NUMTODSINTERVAL(1,'DAY');
   END;
   ------------------------------------------------------------------
   -- Archive Processed Records and Purge from Main Table
   ------------------------------------------------------------------
   INSERT INTO ALS_INT_CI_SHIP_COST_HIST
   (
      SHIPMENT_NO,
      BOL_NO,
      ITEM,
      FROM_LOC,
      LEGACY_FROM_LOC,
      SHIP_QTY,
      SHIP_COST,
      CURRENCY_CODE,
      PROCESS_STATUS,
      CREATE_DATETIME,
      LAST_UPDATE_DATETIME,
      BRAND
   )
   SELECT
      SHIPMENT_NO,
      BOL_NO,
      ITEM,
      FROM_LOC,
      LEGACY_FROM_LOC,
      SHIP_QTY,
      SHIP_COST,
      CURRENCY_CODE,
      PROCESS_STATUS,
      CREATE_DATETIME,
      LAST_UPDATE_DATETIME,
      BRAND
   FROM ALS_INT_CI_SHIP_COST
   WHERE PROCESS_STATUS = 'C';

   DELETE FROM ALS_INT_CI_SHIP_COST
   WHERE PROCESS_STATUS = 'C';
   ------------------------------------------------------------------
   -- Read shipment lines, strip up-charges, aggregate
   ------------------------------------------------------------------
   OPEN C_SHIP_LINES;
   LOOP
      FETCH C_SHIP_LINES BULK COLLECT INTO L_lines LIMIT 1000;
      EXIT WHEN L_lines.COUNT = 0;

      FOR i IN 1 .. L_lines.COUNT LOOP

         -- Net unit cost = SHIPSKU.UNIT_COST - up-charges (from-loc currency)
         L_net_unit_cost := NULL;
         if L_lines(i).UNIT_COST is NOT NULL then
            -- Only call the up-charge engine when the distro resolved to a
            -- from/to loc pair (TSFHEAD / ALLOC_HEADER+ALLOC_DETAIL found);
            -- otherwise there is no TSFDETAIL_CHRG / ALLOC_CHRG to strip.
            if L_lines(i).DISTRO_TYPE in ('T', 'A')
               and L_lines(i).CHRG_FROM_LOC is NOT NULL
               and L_lines(i).CHRG_TO_LOC   is NOT NULL then
               if GET_UPCHRG_FROM_LOC(O_error_message,
                                      L_chrg_from_loc,
                                      L_lines(i).DISTRO_TYPE,
                                      L_lines(i).DISTRO_NO,
                                      L_lines(i).TSF_SEQ_NO,
                                      L_lines(i).RMS_ITEM,
                                      L_lines(i).CHRG_FROM_LOC,
                                      L_lines(i).CHRG_FROM_LOC_TYPE,
                                      L_lines(i).CHRG_TO_LOC,
                                      L_lines(i).CHRG_TO_LOC_TYPE) = FALSE then
                  RAISE UPCHRG_CALC_ERROR;
               end if;
            else
               L_chrg_from_loc := 0;
            end if;

            L_net_unit_cost := ROUND(L_lines(i).UNIT_COST - L_chrg_from_loc, 4);
         end if;

         -- Same grouping as the previous GROUP BY
         L_grp_key := L_lines(i).SHIPMENT        || '|' ||
                      L_lines(i).BOL_NO          || '|' ||
                      L_lines(i).CI_ITEM         || '|' ||
                      L_lines(i).FROM_LOC        || '|' ||
                      L_lines(i).LEGACY_FROM_LOC || '|' ||
                      L_lines(i).CURRENCY_CODE   || '|' ||
                      L_lines(i).BRAND;

         if NOT L_agg_map.EXISTS(L_grp_key) then
            L_agg_map(L_grp_key).SHIPMENT        := L_lines(i).SHIPMENT;
            L_agg_map(L_grp_key).BOL_NO          := L_lines(i).BOL_NO;
            L_agg_map(L_grp_key).ITEM            := L_lines(i).CI_ITEM;
            L_agg_map(L_grp_key).FROM_LOC        := L_lines(i).FROM_LOC;
            L_agg_map(L_grp_key).LEGACY_FROM_LOC := L_lines(i).LEGACY_FROM_LOC;
            L_agg_map(L_grp_key).CURRENCY_CODE   := L_lines(i).CURRENCY_CODE;
            L_agg_map(L_grp_key).BRAND           := L_lines(i).BRAND;
            L_agg_map(L_grp_key).SHIP_QTY        := 0;
            L_agg_map(L_grp_key).COST_EXT        := 0;
            L_agg_map(L_grp_key).COST_QTY        := 0;
            L_agg_map(L_grp_key).COST_SUM        := 0;
            L_agg_map(L_grp_key).COST_CNT        := 0;
         end if;

         L_agg_map(L_grp_key).SHIP_QTY := L_agg_map(L_grp_key).SHIP_QTY + L_lines(i).QTY_EXPECTED;

         -- Quantity-weighted average of the net unit cost across all
         -- distros/cartons of the item on the shipment:
         --    SHIP_COST = SUM(net_unit_cost * qty) / SUM(qty)
         -- Lines with no SHIPSKU.UNIT_COST are excluded from both sides.
         if L_net_unit_cost is NOT NULL then
            L_agg_map(L_grp_key).COST_EXT := L_agg_map(L_grp_key).COST_EXT
                                             + (L_net_unit_cost * L_lines(i).QTY_EXPECTED);
            L_agg_map(L_grp_key).COST_QTY := L_agg_map(L_grp_key).COST_QTY + L_lines(i).QTY_EXPECTED;
            L_agg_map(L_grp_key).COST_SUM := L_agg_map(L_grp_key).COST_SUM + L_net_unit_cost;
            L_agg_map(L_grp_key).COST_CNT := L_agg_map(L_grp_key).COST_CNT + 1;
         end if;

      END LOOP;

      EXIT WHEN C_SHIP_LINES%NOTFOUND;
   END LOOP;
   CLOSE C_SHIP_LINES;

   ------------------------------------------------------------------
   -- Populate Shipment Cost Stage
   ------------------------------------------------------------------
   L_idx := L_agg_map.FIRST;
   WHILE L_idx IS NOT NULL LOOP
      L_agg_tab(L_agg_tab.COUNT + 1) := L_agg_map(L_idx);
      L_idx := L_agg_map.NEXT(L_idx);
   END LOOP;

   if L_agg_tab.COUNT > 0 then
      FORALL i IN 1 .. L_agg_tab.COUNT
         INSERT INTO ALS_INT_CI_SHIP_COST
         (
            SHIPMENT_NO,
            BOL_NO,
            ITEM,
            FROM_LOC,
            LEGACY_FROM_LOC,
            SHIP_QTY,
            SHIP_COST,
            CURRENCY_CODE,
            PROCESS_STATUS,
            CREATE_DATETIME,
            LAST_UPDATE_DATETIME,
            BRAND
         )
         VALUES
         (
            L_agg_tab(i).SHIPMENT,
            L_agg_tab(i).BOL_NO,
            L_agg_tab(i).ITEM,
            L_agg_tab(i).FROM_LOC,
            L_agg_tab(i).LEGACY_FROM_LOC,
            L_agg_tab(i).SHIP_QTY,
            -- Per-unit cost EXCLUDING up-charges, qty-weighted across distros.
            -- Falls back to a simple average only if every costed line has qty 0.
            ROUND(
               CASE WHEN L_agg_tab(i).COST_QTY > 0
                    THEN L_agg_tab(i).COST_EXT / L_agg_tab(i).COST_QTY
                    WHEN L_agg_tab(i).COST_CNT > 0
                    THEN L_agg_tab(i).COST_SUM / L_agg_tab(i).COST_CNT
               END, 4),
            L_agg_tab(i).CURRENCY_CODE,
            'N',
            SYSDATE,
            SYSDATE,
            L_agg_tab(i).BRAND
         );

      L_rows_loaded := SQL%ROWCOUNT;
   end if;

   ------------------------------------------------------------------
   -- Update Delta Control
   ------------------------------------------------------------------
   MERGE INTO ALS_INT_RMS_DEL_CTL D
   USING
   (
      SELECT 'ALS_INT_CI_SHIP_COST' MODULE,
             L_curr_watermark       MAX_UPDATE_DATETIME
      FROM DUAL
   ) S
   ON (D.MODULE = S.MODULE)

   WHEN MATCHED THEN
      UPDATE
         SET D.MAX_UPDATE_DATETIME = S.MAX_UPDATE_DATETIME

   WHEN NOT MATCHED THEN
      INSERT
      (
         MODULE,
         MAX_UPDATE_DATETIME
      )
      VALUES
      (
         S.MODULE,
         S.MAX_UPDATE_DATETIME
      );

   COMMIT;

   LP_chrg_cache.DELETE;

   RETURN TRUE;

EXCEPTION
   WHEN UPCHRG_CALC_ERROR THEN
      -- O_error_message already populated by UP_CHARGE_SQL / CURRENCY_SQL
      if C_SHIP_LINES%ISOPEN then
         CLOSE C_SHIP_LINES;
      end if;
      ROLLBACK;
      LP_chrg_cache.DELETE;
      RETURN FALSE;

   WHEN OTHERS THEN
      if C_SHIP_LINES%ISOPEN then
         CLOSE C_SHIP_LINES;
      end if;

      ROLLBACK;
      LP_chrg_cache.DELETE;

      O_error_message :=
         SQL_LIB.CREATE_MSG
         (
            'PACKAGE_ERROR',
            SQLERRM,
            L_program,
            TO_CHAR(SQLCODE)
         );

      RETURN FALSE;

END LOAD_SHIP_COST;

END ALS_INT_CI_SHIP_COST_PKG;
