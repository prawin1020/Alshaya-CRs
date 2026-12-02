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
--
-- 02-Dec-2026  Up-charge removed exactly as defined on the distro.
--
--   The 04-Nov version re-ran UP_CHARGE_SQL.CALC_TSF_ALLOC_ITEM_LOC_CHRGS at load time.
--   That recalculates value-based charges on today's from-loc WAC (not the cost at
--   ship time) and converts primary -> from-loc currency, so the amount removed did
--   not match the charge stamped into SHIPSKU.UNIT_COST (e.g. 13% comp IRU125818
--   removed 12.5%). GET_UPCHRG_FROM_LOC is replaced by GET_DEFINED_CHRG, which reads
--   TSFDETAIL_CHRG / ALLOC_CHRG directly:
--      specific charges ('S') : COMP_RATE / PER_COUNT per unit, COMP_CURRENCY -> from-loc
--      value charges    ('V') : COMP_RATE percent of the base cost
--      net unit cost          = (UNIT_COST - specific) / (1 + value% / 100)
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Cache of the defined charges per distro / seq / item / from-loc / to-loc, so the
-- charge tables are read once per combination within a run.
------------------------------------------------------------------------------------------
TYPE T_CHRG_CACHE IS TABLE OF NUMBER INDEX BY VARCHAR2(400);
LP_spec_cache   T_CHRG_CACHE;   -- specific charges, per unit, in cost currency
LP_pct_cache    T_CHRG_CACHE;   -- value-based charges, total percent

------------------------------------------------------------------------------------------
-- Function : GET_DEFINED_CHRG
-- Purpose  : Reads the up-charges exactly as defined on the distro and returns them
--            split by calculation basis, so the caller can remove them from
--            SHIPSKU.UNIT_COST without any recalculation:
--
--              O_spec_amt  - sum of SPECIFIC charges per unit (ELC_COMP.CALC_BASIS 'S'):
--                            COMP_RATE / PER_COUNT, converted from COMP_CURRENCY to
--                            I_cost_currency (the from-loc currency of SHIPSKU.UNIT_COST).
--              O_value_pct - sum of VALUE charges in percent (CALC_BASIS 'V'):
--                            COMP_RATE as defined.
--
--            Source rows:
--              'T' -> TSFDETAIL_CHRG for tsf_no / tsf_seq_no / from_loc / to_loc.
--                     Rows stamped for this shipment (TSFDETAIL_CHRG.SHIPMENT) take
--                     precedence over the transfer-level rows (SHIPMENT NULL).
--              'A' -> ALLOC_CHRG for alloc_no / to_loc.
--
--            Packs: rows for the pack's components (PACK_ITEM = pack) are rolled up to
--            one pack: specific amounts x component qty (V_PACKSKU_QTY). A value comp
--            must carry the same rate on every component, otherwise the pack has no
--            single percentage and the function fails with a message.
--
--            A specific charge whose PER_COUNT_UOM is not the item's standard UOM
--            cannot be turned into a per-unit amount here; the function fails with a
--            message rather than guess.
------------------------------------------------------------------------------------------
FUNCTION GET_DEFINED_CHRG
(
   O_error_message   IN OUT RTK_ERRORS.RTK_TEXT%TYPE,
   O_spec_amt        IN OUT NUMBER,
   O_value_pct       IN OUT NUMBER,
   I_distro_type     IN     SHIPSKU.DISTRO_TYPE%TYPE,
   I_distro_no       IN     SHIPSKU.DISTRO_NO%TYPE,
   I_tsf_seq_no      IN     TSFDETAIL.TSF_SEQ_NO%TYPE,
   I_shipment        IN     SHIPMENT.SHIPMENT%TYPE,
   I_item            IN     SHIPSKU.ITEM%TYPE,
   I_from_loc        IN     SHIPMENT.FROM_LOC%TYPE,
   I_to_loc          IN     SHIPMENT.TO_LOC%TYPE,
   I_cost_currency   IN     WH.CURRENCY_CODE%TYPE
)
RETURN BOOLEAN
IS
   L_program      VARCHAR2(100) := 'ALS_INT_CI_SHIP_COST_PKG.GET_DEFINED_CHRG';
   L_key          VARCHAR2(400);
   L_unit_amt     NUMBER;
   L_conv_amt     NUMBER;

   TYPE T_RATE_MAP IS TABLE OF NUMBER INDEX BY VARCHAR2(30);
   L_pack_rate    T_RATE_MAP;   -- value comp_id -> rate, for pack consistency check
   L_comp         VARCHAR2(30);

   CURSOR C_CHRG IS
      -- Transfers
      SELECT TC.COMP_ID,
             TC.ITEM,
             TC.PACK_ITEM,
             TC.COMP_RATE,
             TC.PER_COUNT,
             TC.PER_COUNT_UOM,
             TC.COMP_CURRENCY,
             EC.CALC_BASIS,
             IM.STANDARD_UOM,
             DECODE(TC.PACK_ITEM, NULL, 1,
                    (SELECT VPQ.QTY
                       FROM V_PACKSKU_QTY VPQ
                      WHERE VPQ.PACK_NO = TC.PACK_ITEM
                        AND VPQ.ITEM    = TC.ITEM))   COMP_QTY
        FROM TSFDETAIL_CHRG TC,
             ELC_COMP       EC,
             ITEM_MASTER    IM
       WHERE I_distro_type    = 'T'
         AND TC.TSF_NO        = I_distro_no
         AND TC.TSF_SEQ_NO    = I_tsf_seq_no
         AND TC.FROM_LOC      = I_from_loc
         AND TC.TO_LOC        = I_to_loc
         AND (   (TC.ITEM = I_item AND TC.PACK_ITEM IS NULL)
              OR  TC.PACK_ITEM = I_item)
         AND (   TC.SHIPMENT = I_shipment
              OR (    TC.SHIPMENT IS NULL
                  AND NOT EXISTS (SELECT 1
                                    FROM TSFDETAIL_CHRG X
                                   WHERE X.TSF_NO     = TC.TSF_NO
                                     AND X.TSF_SEQ_NO = TC.TSF_SEQ_NO
                                     AND X.FROM_LOC   = TC.FROM_LOC
                                     AND X.TO_LOC     = TC.TO_LOC
                                     AND X.SHIPMENT   = I_shipment)))
         AND EC.COMP_ID       = TC.COMP_ID
         AND IM.ITEM          = TC.ITEM
      UNION ALL
      -- Allocations
      SELECT AC.COMP_ID,
             AC.ITEM,
             AC.PACK_ITEM,
             AC.COMP_RATE,
             AC.PER_COUNT,
             AC.PER_COUNT_UOM,
             AC.COMP_CURRENCY,
             EC.CALC_BASIS,
             IM.STANDARD_UOM,
             DECODE(AC.PACK_ITEM, NULL, 1,
                    (SELECT VPQ.QTY
                       FROM V_PACKSKU_QTY VPQ
                      WHERE VPQ.PACK_NO = AC.PACK_ITEM
                        AND VPQ.ITEM    = AC.ITEM))   COMP_QTY
        FROM ALLOC_CHRG     AC,
             ELC_COMP       EC,
             ITEM_MASTER    IM
       WHERE I_distro_type    = 'A'
         AND AC.ALLOC_NO      = I_distro_no
         AND AC.TO_LOC        = I_to_loc
         AND (   (AC.ITEM = I_item AND AC.PACK_ITEM IS NULL)
              OR  AC.PACK_ITEM = I_item)
         AND EC.COMP_ID       = AC.COMP_ID
         AND IM.ITEM          = AC.ITEM;

BEGIN
   L_key := I_distro_type || '|' || I_distro_no || '|' || I_tsf_seq_no || '|' ||
            I_shipment    || '|' || I_item      || '|' || I_from_loc   || '|' ||
            I_to_loc      || '|' || I_cost_currency;

   if LP_spec_cache.EXISTS(L_key) then
      O_spec_amt  := LP_spec_cache(L_key);
      O_value_pct := LP_pct_cache(L_key);
      return TRUE;
   end if;

   O_spec_amt  := 0;
   O_value_pct := 0;

   FOR r IN C_CHRG LOOP

      if r.CALC_BASIS = 'S' then
         -- Specific: amount per PER_COUNT of PER_COUNT_UOM
         if r.PER_COUNT_UOM is NOT NULL and r.PER_COUNT_UOM != r.STANDARD_UOM then
            O_error_message := 'Up-charge ' || r.COMP_ID || ' on ' || I_distro_type || ' ' ||
                               I_distro_no || ' item ' || r.ITEM || ' is per ' ||
                               r.PER_COUNT_UOM || ', not the item standard UOM ' ||
                               r.STANDARD_UOM || '. (' || L_program || ')';
            return FALSE;
         end if;

         L_unit_amt := NVL(r.COMP_RATE, 0) / NVL(NULLIF(r.PER_COUNT, 0), 1)
                       * NVL(r.COMP_QTY, 1);

         if L_unit_amt != 0 and r.COMP_CURRENCY != I_cost_currency then
            if CURRENCY_SQL.CONVERT(O_error_message,
                                    L_unit_amt,
                                    r.COMP_CURRENCY,
                                    I_cost_currency,
                                    L_conv_amt,
                                    'C',
                                    NULL,
                                    NULL) = FALSE then
               return FALSE;
            end if;
            L_unit_amt := L_conv_amt;
         end if;

         O_spec_amt := O_spec_amt + NVL(L_unit_amt, 0);

      elsif r.CALC_BASIS = 'V' then
         -- Value: percent of cost. Count each comp once per pack, same rate required.
         if r.PACK_ITEM is NULL then
            O_value_pct := O_value_pct + NVL(r.COMP_RATE, 0);
         else
            L_comp := r.COMP_ID;
            if NOT L_pack_rate.EXISTS(L_comp) then
               L_pack_rate(L_comp) := NVL(r.COMP_RATE, 0);
               O_value_pct := O_value_pct + NVL(r.COMP_RATE, 0);
            elsif L_pack_rate(L_comp) != NVL(r.COMP_RATE, 0) then
               O_error_message := 'Up-charge ' || r.COMP_ID || ' on ' || I_distro_type || ' ' ||
                                  I_distro_no || ' pack ' || I_item ||
                                  ' has different value rates on its components. (' ||
                                  L_program || ')';
               return FALSE;
            end if;
         end if;

      else
         O_error_message := 'Up-charge ' || r.COMP_ID || ' has unsupported calc basis ' ||
                            NVL(r.CALC_BASIS, '<null>') || '. (' || L_program || ')';
         return FALSE;
      end if;

   END LOOP;

   LP_spec_cache(L_key) := O_spec_amt;
   LP_pct_cache(L_key)  := O_value_pct;

   return TRUE;

EXCEPTION
   WHEN OTHERS THEN
      O_error_message := SQL_LIB.CREATE_MSG('PACKAGE_ERROR', SQLERRM, L_program, TO_CHAR(SQLCODE));
      return FALSE;
END GET_DEFINED_CHRG;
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

   L_spec_amt          NUMBER;
   L_value_pct         NUMBER;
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

   LP_spec_cache.DELETE;
   LP_pct_cache.DELETE;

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

         -- Net unit cost = SHIPSKU.UNIT_COST less the up-charges defined on the
         -- distro (TSFDETAIL_CHRG / ALLOC_CHRG), in the from-loc currency.
         -- SHIPSKU.UNIT_COST was stamped at ship time as
         --    base cost + specific charges + base cost * value% / 100
         -- so the base cost is recovered exactly as
         --    (UNIT_COST - specific) / (1 + value% / 100)
         L_net_unit_cost := NULL;
         if L_lines(i).UNIT_COST is NOT NULL then
            L_spec_amt  := 0;
            L_value_pct := 0;
            -- No from/to pair resolved (TSFHEAD / ALLOC_HEADER+ALLOC_DETAIL not
            -- found) means no charge rows to read.
            if L_lines(i).DISTRO_TYPE in ('T', 'A')
               and L_lines(i).CHRG_FROM_LOC is NOT NULL
               and L_lines(i).CHRG_TO_LOC   is NOT NULL then
               if GET_DEFINED_CHRG(O_error_message,
                                   L_spec_amt,
                                   L_value_pct,
                                   L_lines(i).DISTRO_TYPE,
                                   L_lines(i).DISTRO_NO,
                                   L_lines(i).TSF_SEQ_NO,
                                   L_lines(i).SHIPMENT,
                                   L_lines(i).RMS_ITEM,
                                   L_lines(i).CHRG_FROM_LOC,
                                   L_lines(i).CHRG_TO_LOC,
                                   L_lines(i).CURRENCY_CODE) = FALSE then
                  RAISE UPCHRG_CALC_ERROR;
               end if;
            end if;

            L_net_unit_cost := ROUND((L_lines(i).UNIT_COST - L_spec_amt)
                                     / (1 + L_value_pct / 100), 4);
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

   LP_spec_cache.DELETE;
   LP_pct_cache.DELETE;

   RETURN TRUE;

EXCEPTION
   WHEN UPCHRG_CALC_ERROR THEN
      -- O_error_message already populated by UP_CHARGE_SQL / CURRENCY_SQL
      if C_SHIP_LINES%ISOPEN then
         CLOSE C_SHIP_LINES;
      end if;
      ROLLBACK;
      LP_spec_cache.DELETE;
      LP_pct_cache.DELETE;
      RETURN FALSE;

   WHEN OTHERS THEN
      if C_SHIP_LINES%ISOPEN then
         CLOSE C_SHIP_LINES;
      end if;

      ROLLBACK;
      LP_spec_cache.DELETE;
      LP_pct_cache.DELETE;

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
