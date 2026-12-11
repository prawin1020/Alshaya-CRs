create or replace PACKAGE BODY ALS_INT_CI_SHIP_COST_PKG AS
--desc ALS_INT_CI_SHIP_COST;
-- V1 BUILD (reverse-engineered cost for every line). Same source as
-- ALS_INT_CI_SHIP_COST_PKG_V2_TRAN_DATA.sql with LP_use_tran_data = FALSE.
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
-- 07-Dec-2026  V1 - SHIP_COST = the cost RMS booked on tran 32 / 38 (reverse-engineered).
--
--   Checked against TRAN_DATA for shipment 593593 (IC transfer 3028628087, comp
--   IRU125818 13% value): booked 38 = 80.865 / 39.6045, previous SHIP_COST
--   80.8652 / 39.6004. Causes, from the UP_CHARGE_SQL / CURRENCY_SQL source:
--     - On SG / IC transfers CALC_COMP charges value comps on TSFDETAIL.TSF_PRICE,
--       not on WAC or shipment cost.
--     - CURRENCY_SQL.CONVERT_BY_LOCATION(...'C'...) rounds to the currency's cost
--       decimals: the up-charge came back as 11.56 / 5.67, not 11.5602 / 5.6659.
--     - With shipment passed as NULL (as ADJUST_SHORTAGE does), other value comps
--       are charged on the from-loc's CURRENT WAC, not the cost at ship time.
--   GET_UPCHRG_FROM_LOC is replaced by GET_CHRG_SPLIT, which applies CALC_COMP's
--   rules in the from-loc currency without rounding:
--     price-based value charges (SG / IC) = TSF_PRICE * rate   (only when TSF_PRICE is set)
--     other value charges                 = rate * booked cost (solved for); booked cost
--                                           is the WAC at the point of shipment, so this
--                                           covers SG / IC lines with no TSF_PRICE and a
--                                           transfer shipped over several shipments
--     specific charges                    = UP_CHARGE_SQL.CALC_COMP, comp currency
--                                           -> from-loc currency at SHIP DATE rate
--     booked cost = (UNIT_COST - specific - price-based) / (1 + sum of other rates)
--   C_SHIP_LINES now returns one row per SHIPSKU line (SEQ_NO, SHIP_DATE); the line
--   cost is not rounded before the quantity-weighted SHIP_COST.
--
-- 07-Dec-2026  V2 - SHIP_COST read from the 32 / 38 postings themselves (TRAN_DATA).
--
--   Same package as V1 (deploy ONE of the two). Each SHIPSKU line first looks up what
--   RMS actually posted, in this order, reading the next table ONLY when nothing is
--   found in the previous one (postings normally sit in TRAN_DATA):
--      TRAN_DATA          - current day, before the daily purge
--      IF_TRAN_DATA       - interface copy (lower environments)
--      TRAN_DATA_HISTORY  - last fallback (production after the purge)
--   Match: tran_code 32 / 38, location = charge from-loc (virtual WH), ref_no_1 =
--   distro, ref_no_2 = shipment, units > 0, tran_date ship_date - 1 .. ship_date + 7,
--   and item = SHIPSKU item (no ref_pack_no) or ref_pack_no = SHIPSKU item (packs are
--   posted per component).
--   There can be many rows per item (one per carton, no carton reference, units vary;
--   unit cost does not). TOTAL_COST is rounded to the currency decimals on EACH carton
--   row, so one carton alone can be off in the 4th decimal (e.g. 396.05 / 10 = 39.6050
--   vs 871.30 / 22 = 39.6045). The unit cost is therefore taken over all carton rows of
--   the shipment / distro / item in the table used (rows are never added across tables):
--      item  : SUM(total_cost) / SUM(units)
--      pack  : SUM over components of (SUM(total_cost) / SUM(units)) * qty in pack;
--              used only if every component of the pack (V_PACKSKU_QTY) is found.
--   Not rounded per line; SHIP_COST is rounded to 4 decimals once.
--
-- 11-Dec-2026  V2 performance + tran 38 amount.
--
--   Production: one day of shipments took about an hour. The lookup ran one TRAN_DATA
--   query per SHIPSKU line (REF_NO_1 / REF_NO_2 are not indexed in RMS: a full scan per
--   line), and each line not found went on to scan IF_TRAN_DATA and TRAN_DATA_HISTORY.
--   Now:
--     - all lines of the run are read first;
--     - each TRAN_DATA table is read ONCE per block of up to 500 shipments
--       (REF_NO_2 IN (...), tran_date window of the block), and only for shipments
--       that still have a line without a booked cost (LOAD_BOOKED_CHUNK);
--     - lines then pick their cost from memory (LP_booked_cache, BOOKED_KEY).
--   Tran 38 is priced from TOTAL_RETAIL (tran 32 from TOTAL_COST).
--   If nothing is found the line falls back to the V1 calculation (GET_CHRG_SPLIT).
--   A table that does not exist in the schema (ORA-00942) is skipped.
--   TRAN_DATA_HISTORY is large: the lookup needs tran_date partition pruning or an
--   index leading with ref_no_2 / ref_no_1 to be practical.
--
-- 11-Dec-2026  Driving cursor, TRAN_DATA lookup order, step statistics.
--
--   - Location filter: ALS_INT_CROSS_REF EXISTS replaced by WH.TSF_ENTITY_ID =
--     LP_tsf_entity_id (178) on the distro's from virtual WH (TSFHEAD.FROM_LOC /
--     ALLOC_HEADER.WH). The brand-level enablement of the cross-ref is no longer used.
--   - Driving cursor starts from the run's ASN shipments (RUN_SHIP) and no longer joins
--     TSFDETAIL (seq scalar), ALLOC_DETAIL or the virtual to-WH. They are only needed for
--     the V1 charge calculation and are read in GET_NET_COST_V1 for lines with no
--     posting. Not joining ALLOC_DETAIL also removes a duplication: an allocation to two
--     virtual WHs of the same physical WH matched each SHIPSKU line twice.
--   - Allocations to several virtual WHs of one physical WH: SHIPSKU holds only the
--     alloc_no. V2 takes SUM(amount) / SUM(units) over all 32 / 38 rows of the shipment /
--     alloc / item, i.e. the qty-weighted cost of both destinations. The V1 fallback
--     computes the net cost per destination and weights it by ALLOC_DETAIL.QTY_ALLOCATED.
--   - Booked lookup keyed on shipment / distro / item (32 / 38 are posted only at the
--     distro's from-loc). TRAN_DATA first; IF_TRAN_DATA only for shipments that still
--     have a line without a posting; lines already found are never replaced.
--   - TRAN_DATA_HISTORY is no longer read. SOP: if the batch has not run for more than
--     a day, or backdated shipments must be processed, Ops reload the tran 32 / 38 rows
--     of those shipments into IF_TRAN_DATA and then run this load.
--   - Step statistics: V$SESSION.ACTION, DBMS_OUTPUT and ALS_INT_CI_SHIP_COST_STEP_LOG
--     (optional table, ALS_INT_CI_SHIP_COST_STEP_LOG.sql). Steps: 1 watermark,
--     2 archive, 3 driving cursor, 4 TRAN_DATA, 5 IF_TRAN_DATA, 6 net cost + aggregate
--     (V1 time shown separately), 7 insert, 8 watermark + commit, 9 total.
--   - V1 and V2 are one source: the V1 file is this package with LP_use_tran_data FALSE.
--   - UAT run failed with ERROR_CURR_LOCATION S 800077: the from-loc type was taken
--     from TSFHEAD.FROM_LOC_TYPE. The from-loc is joined to WH (FW), so its type is
--     now always 'W' (as for allocations). Errors in the V1 fallback now name the
--     line (shipment / distro / item / from / ship-to) in the message and step log.
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Cache of the up-charge split per distro line / ship date, resolved once per run.
------------------------------------------------------------------------------------------
TYPE T_CHRG_CACHE IS TABLE OF NUMBER INDEX BY VARCHAR2(400);
LP_spec_cache   T_CHRG_CACHE;
LP_fixed_cache  T_CHRG_CACHE;
LP_pct_cache    T_CHRG_CACHE;
-- Booked amount per shipment / distro / item (only keys found).
-- Declared here: in a package body all variables must come before the first subprogram.
LP_booked_cache T_CHRG_CACHE;

------------------------------------------------------------------------------------------
-- Settings
--   LP_tsf_entity_id : only shipments whose distro from-WH (virtual) belongs to this
--                      transfer entity are loaded (replaces ALS_INT_CROSS_REF).
--   LP_use_tran_data : TRUE  = V2, cost from the tran 32 / 38 posting, V1 as fallback
--                      FALSE = V1, reverse-engineered cost for every line
------------------------------------------------------------------------------------------
LP_tsf_entity_id  CONSTANT NUMBER  := 178;
LP_use_tran_data  CONSTANT BOOLEAN := FALSE;   -- V1 build

------------------------------------------------------------------------------------------
-- Function : GET_CHRG_SPLIT
-- Purpose  : Reverse-engineers the up-charge that RMS added to SHIPSKU.UNIT_COST at ship
--            time, following UP_CHARGE_SQL.CALC_TSF_ALLOC_ITEM_LOC_CHRGS / CALC_COMP, and
--            returns it split so the caller can recover the cost RMS booked on tran
--            32 / 38 (the cost STOCK_ORDER_RECONCILE_SQL.ADJUST_SHORTAGE reverses at):
--
--              booked cost = (UNIT_COST - O_spec_from - O_fixed_from) / (1 + O_value_pct)
--
--            Charge rows, as CALC_TSF_ALLOC_ITEM_LOC_CHRGS reads them (up_chrg_type P + E):
--              'T' -> TSFDETAIL_CHRG on tsf_no / tsf_seq_no / from_loc / to_loc / item,
--                     transfer-level rows only (SHIPMENT IS NULL): ADJUST_SHORTAGE calls
--                     the engine with shipment / ship_seq_no NULL, and that is the cost it
--                     states the 32 / 38 postings were made at.
--              'A' -> ALLOC_CHRG on alloc_no / to_loc / item.
--              Buyer packs ('B'): component rows (PACK_ITEM = pack), weighted by component
--              qty, and by TRANSFER_COST_SQL.PCT_IN_PACK for value comps, as CALC_COMP does.
--
--            Per component, CALC_COMP's rules:
--              Value ('V'), transfer type SG / IC with TSFDETAIL.TSF_PRICE:
--                  charge = TSF_PRICE * rate / 100        -> O_fixed_from (from-loc currency)
--              Value ('V'), otherwise: a percentage of the from-loc cost at ship time,
--                  which is the booked cost itself        -> O_value_pct (fraction)
--              Specific ('S'): UP_CHARGE_SQL.CALC_COMP (comp currency, no FX inside),
--                  converted comp currency -> from-loc currency at the SHIP DATE rate,
--                  unrounded                              -> O_spec_from
--            Franchise transfers / allocations carry no up-charge (same as RMS).
--
--            Everything stays in the from-loc currency and is not rounded, so the value
--            charges do not take the primary-currency round trip (and its rounding to
--            currency decimals) that made the 04-Nov version drift from TRAN_DATA.
------------------------------------------------------------------------------------------
FUNCTION GET_CHRG_SPLIT
(
   O_error_message   IN OUT RTK_ERRORS.RTK_TEXT%TYPE,
   O_spec_from       IN OUT NUMBER,
   O_fixed_from      IN OUT NUMBER,
   O_value_pct       IN OUT NUMBER,
   I_distro_type     IN     SHIPSKU.DISTRO_TYPE%TYPE,
   I_distro_no       IN     SHIPSKU.DISTRO_NO%TYPE,
   I_tsf_seq_no      IN     TSFDETAIL.TSF_SEQ_NO%TYPE,
   I_ship_date       IN     SHIPMENT.SHIP_DATE%TYPE,
   I_item            IN     SHIPSKU.ITEM%TYPE,
   I_from_loc        IN     SHIPMENT.FROM_LOC%TYPE,
   I_from_loc_type   IN     SHIPMENT.FROM_LOC_TYPE%TYPE,
   I_to_loc          IN     SHIPMENT.TO_LOC%TYPE,
   I_to_loc_type     IN     SHIPMENT.TO_LOC_TYPE%TYPE
)
RETURN BOOLEAN
IS
   L_program          VARCHAR2(100) := 'ALS_INT_CI_SHIP_COST_PKG.GET_CHRG_SPLIT';
   L_key              VARCHAR2(400);
   L_from_store_type  STORE.STORE_TYPE%TYPE := 'X';
   L_to_store_type    STORE.STORE_TYPE%TYPE := 'X';
   L_from_currency    CURRENCIES.CURRENCY_CODE%TYPE;
   L_pack_ind         ITEM_MASTER.PACK_IND%TYPE;
   L_pack_type        ITEM_MASTER.PACK_TYPE%TYPE;
   L_buyer_pack       VARCHAR2(1) := 'N';
   L_tsf_type         TSFHEAD.TSF_TYPE%TYPE;
   L_tsf_price        TSFDETAIL.TSF_PRICE%TYPE;
   L_price_based      BOOLEAN := FALSE;
   L_weight           NUMBER;
   L_pct_in_pack      NUMBER;
   L_est_comp         NUMBER;
   L_cost_basis_comp  NUMBER;
   L_est_from         NUMBER;

   CURSOR C_STORE_TYPE(cv_store STORE.STORE%TYPE) IS
      SELECT STORE_TYPE FROM STORE WHERE STORE = cv_store;

   CURSOR C_TSF_INFO IS
      SELECT TH.TSF_TYPE,
             TD.TSF_PRICE
        FROM TSFHEAD   TH,
             TSFDETAIL TD
       WHERE TH.TSF_NO     = TD.TSF_NO
         AND TH.TSF_NO     = I_distro_no
         AND TD.ITEM       = I_item
       ORDER BY DECODE(TD.TSF_SEQ_NO, I_tsf_seq_no, 0, 1), TD.TSF_SEQ_NO;

   -- One row per charge component of the line (component item for buyer packs)
   CURSOR C_COMPS IS
      SELECT T.COMP_ID,
             T.ITEM            COMP_ITEM,
             T.PACK_ITEM,
             T.COMP_RATE,
             T.COMP_CURRENCY,
             E.CALC_BASIS,
             NVL(V.QTY, 1)     COMP_QTY
        FROM TSFDETAIL_CHRG T,
             ELC_COMP       E,
             V_PACKSKU_QTY  V
       WHERE I_distro_type   = 'T'
         AND T.TSF_NO        = I_distro_no
         AND T.TSF_SEQ_NO    = I_tsf_seq_no
         AND T.FROM_LOC      = I_from_loc
         AND T.TO_LOC        = I_to_loc
         AND (   (L_buyer_pack = 'N' AND T.ITEM = I_item AND T.PACK_ITEM IS NULL)
              OR (L_buyer_pack = 'Y' AND T.PACK_ITEM = I_item))
         AND T.SHIPMENT IS NULL
         AND E.COMP_ID       = T.COMP_ID
         AND E.UP_CHRG_TYPE IN ('P', 'E')
         AND V.PACK_NO(+)    = T.PACK_ITEM
         AND V.ITEM(+)       = T.ITEM
      UNION ALL
      SELECT A.COMP_ID,
             A.ITEM,
             A.PACK_ITEM,
             A.COMP_RATE,
             A.COMP_CURRENCY,
             E.CALC_BASIS,
             NVL(V.QTY, 1)
        FROM ALLOC_CHRG     A,
             ELC_COMP       E,
             V_PACKSKU_QTY  V
       WHERE I_distro_type   = 'A'
         AND A.ALLOC_NO      = I_distro_no
         AND A.TO_LOC        = I_to_loc
         AND (   (L_buyer_pack = 'N' AND A.ITEM = I_item AND A.PACK_ITEM IS NULL)
              OR (L_buyer_pack = 'Y' AND A.PACK_ITEM = I_item))
         AND E.COMP_ID       = A.COMP_ID
         AND E.UP_CHRG_TYPE IN ('P', 'E')
         AND V.PACK_NO(+)    = A.PACK_ITEM
         AND V.ITEM(+)       = A.ITEM;

BEGIN
   L_key := I_distro_type || '|' || I_distro_no || '|' || I_tsf_seq_no || '|' ||
            I_item        || '|' || I_from_loc  || '|' || I_to_loc     || '|' ||
            TO_CHAR(I_ship_date, 'YYYYMMDD');

   if LP_spec_cache.EXISTS(L_key) then
      O_spec_from  := LP_spec_cache(L_key);
      O_fixed_from := LP_fixed_cache(L_key);
      O_value_pct  := LP_pct_cache(L_key);
      return TRUE;
   end if;

   O_spec_from  := 0;
   O_fixed_from := 0;
   O_value_pct  := 0;

   -- Franchise transfer / allocation: no up-charge (UP_CHARGE_SQL.IS_FRANCHISE_TSF_ALLOC)
   if I_from_loc_type = 'S' then
      open C_STORE_TYPE(I_from_loc);
      fetch C_STORE_TYPE into L_from_store_type;
      close C_STORE_TYPE;
   end if;
   if I_to_loc_type = 'S' then
      open C_STORE_TYPE(I_to_loc);
      fetch C_STORE_TYPE into L_to_store_type;
      close C_STORE_TYPE;
   end if;

   if NOT ((L_from_store_type = 'F' and L_to_store_type != 'F') or
           (L_from_store_type != 'F' and L_to_store_type = 'F')) then

      if CURRENCY_SQL.GET_CURR_LOC(O_error_message,
                                   I_from_loc,
                                   I_from_loc_type,
                                   NULL,
                                   L_from_currency) = FALSE then
         return FALSE;
      end if;

      SELECT PACK_IND, PACK_TYPE
        INTO L_pack_ind, L_pack_type
        FROM ITEM_MASTER
       WHERE ITEM = I_item;

      if L_pack_ind = 'Y' and L_pack_type = 'B' then
         L_buyer_pack := 'Y';
      end if;

      -- CALC_COMP: value comps on SG / IC transfers are a percentage of TSF_PRICE
      if I_distro_type = 'T' then
         open C_TSF_INFO;
         fetch C_TSF_INFO into L_tsf_type, L_tsf_price;
         close C_TSF_INFO;
         L_price_based := (L_tsf_type in ('SG', 'IC') and L_tsf_price is NOT NULL);
      end if;

      FOR r IN C_COMPS LOOP

         if L_buyer_pack = 'Y' then
            -- CALC_COMP weights a component by its share of the pack (PCT_IN_PACK);
            -- CALC_TSF_ALLOC_ITEM_LOC_CHRGS multiplies by the component qty.
            if r.CALC_BASIS = 'V' then
               if TRANSFER_COST_SQL.PCT_IN_PACK(O_error_message,
                                                L_pct_in_pack,
                                                I_item,
                                                r.COMP_ITEM,
                                                I_from_loc) = FALSE then
                  return FALSE;
               end if;
               L_weight := L_pct_in_pack * r.COMP_QTY;
            else
               L_weight := r.COMP_QTY;
            end if;
         else
            L_weight := 1;
         end if;

         if r.CALC_BASIS = 'V' then

            if L_price_based then
               O_fixed_from := O_fixed_from + L_tsf_price * (r.COMP_RATE / 100) * L_weight;
            else
               O_value_pct  := O_value_pct  + (r.COMP_RATE / 100) * L_weight;
            end if;

         elsif r.CALC_BASIS = 'S' then

            if UP_CHARGE_SQL.CALC_COMP(O_error_message,
                                       L_est_comp,
                                       L_cost_basis_comp,
                                       r.COMP_ID,
                                       r.COMP_ITEM,
                                       I_from_loc,
                                       I_from_loc_type,
                                       I_to_loc,
                                       I_to_loc_type,
                                       I_distro_type,
                                       I_distro_no,
                                       CASE WHEN I_distro_type = 'T' THEN I_tsf_seq_no END,
                                       NULL,   -- shipment    (as ADJUST_SHORTAGE)
                                       NULL,   -- ship_seq_no (as ADJUST_SHORTAGE)
                                       NULL,
                                       'N',
                                       r.PACK_ITEM) = FALSE then
               return FALSE;
            end if;

            L_est_from := NVL(L_est_comp, 0);
            if L_est_from != 0 and r.COMP_CURRENCY != L_from_currency then
               -- comp currency -> from-loc currency, rate in force on the ship date, unrounded
               if CURRENCY_SQL.CONVERT(O_error_message,
                                       NVL(L_est_comp, 0),
                                       r.COMP_CURRENCY,
                                       L_from_currency,
                                       L_est_from,
                                       'C',
                                       I_ship_date,
                                       NULL,
                                       NULL,
                                       NULL,
                                       'N') = FALSE then
                  return FALSE;
               end if;
            end if;

            O_spec_from := O_spec_from + L_est_from * L_weight;

         else
            O_error_message := 'Up-charge ' || r.COMP_ID || ' has unsupported calc basis ' ||
                               NVL(r.CALC_BASIS, '<null>') || '. (' || L_program || ')';
            return FALSE;
         end if;

      END LOOP;
   end if;

   LP_spec_cache(L_key)  := O_spec_from;
   LP_fixed_cache(L_key) := O_fixed_from;
   LP_pct_cache(L_key)   := O_value_pct;

   return TRUE;

EXCEPTION
   WHEN OTHERS THEN
      O_error_message := SQL_LIB.CREATE_MSG('PACKAGE_ERROR', SQLERRM, L_program, TO_CHAR(SQLCODE));
      return FALSE;
END GET_CHRG_SPLIT;
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Function : BOOKED_KEY
-- Purpose  : Key of LP_booked_cache: shipment | distro | SHIPSKU item. Same expression
--            for the TRAN_DATA rows (REF_NO_2 | REF_NO_1 | NVL(REF_PACK_NO, ITEM)) and
--            the SHIPSKU lines. The location is not needed: tran 32 / 38 of a shipment /
--            distro is posted only at the distro's from-loc.
------------------------------------------------------------------------------------------
FUNCTION BOOKED_KEY
(
   I_shipment   IN NUMBER,
   I_distro_no  IN NUMBER,
   I_item       IN VARCHAR2
)
RETURN VARCHAR2
IS
BEGIN
   return TO_CHAR(I_shipment) || '|' || TO_CHAR(I_distro_no) || '|' || I_item;
END BOOKED_KEY;
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Function : LOAD_BOOKED_CHUNK
-- Purpose  : ONE set-based read of TRAN_DATA or IF_TRAN_DATA for a block of up to 500
--            shipments. Fills LP_booked_cache with the unit amount (from-loc currency)
--            RMS posted on tran 32 / 38, per shipment / distro / SHIPSKU item:
--               amount   : TOTAL_RETAIL for tran 38, TOTAL_COST for tran 32
--               item     : SUM(amount) / SUM(units) over its carton rows (and over all
--                          to-locations of the distro, e.g. an allocation to two
--                          virtual WHs of the same physical WH)
--               pack     : SUM over components of (SUM(amount) / SUM(units)) * qty in
--                          pack, only when every component (V_PACKSKU_QTY) is posted
--            Keys already in the cache (found in TRAN_DATA) are never overwritten.
--            Dynamic SQL so the package compiles where a table is absent; a missing
--            table (ORA-00942) is skipped. O_rows = keys added.
------------------------------------------------------------------------------------------
FUNCTION LOAD_BOOKED_CHUNK
(
   O_error_message   IN OUT RTK_ERRORS.RTK_TEXT%TYPE,
   O_rows            IN OUT NUMBER,
   I_table           IN     VARCHAR2,
   I_ship_list       IN     VARCHAR2,
   I_date_from       IN     DATE,
   I_date_to         IN     DATE
)
RETURN BOOLEAN
IS
   L_program     VARCHAR2(100) := 'ALS_INT_CI_SHIP_COST_PKG.LOAD_BOOKED_CHUNK';
   L_sql         VARCHAR2(32767);
   L_key         VARCHAR2(400);

   TYPE T_NUM_TAB IS TABLE OF NUMBER;
   TYPE T_VC_TAB  IS TABLE OF VARCHAR2(25);
   L_ship        T_NUM_TAB;
   L_distro      T_NUM_TAB;
   L_item        T_VC_TAB;
   L_cost        T_NUM_TAB;

   TABLE_NOT_FOUND  EXCEPTION;
   PRAGMA EXCEPTION_INIT(TABLE_NOT_FOUND, -942);
BEGIN
   L_sql := 'SELECT X.REF_NO_2, X.REF_NO_1, X.SHIP_ITEM, ' ||
            '       SUM(X.UNIT_COST * X.COMP_QTY) ' ||
            '  FROM (SELECT TD.REF_NO_2, TD.REF_NO_1, ' ||
            '               NVL(TD.REF_PACK_NO, TD.ITEM) SHIP_ITEM, ' ||
            '               TD.ITEM, ' ||
            '               SUM(CASE WHEN TD.TRAN_CODE = 38 THEN TD.TOTAL_RETAIL ' ||
            '                        ELSE TD.TOTAL_COST END) / SUM(TD.UNITS) UNIT_COST, ' ||
            '               MAX(NVL(V.QTY, 1)) COMP_QTY ' ||
            '          FROM ' || I_table || ' TD, V_PACKSKU_QTY V ' ||
            '         WHERE TD.REF_NO_2 IN (' || I_ship_list || ') ' ||
            '           AND TD.TRAN_CODE IN (32, 38) ' ||
            '           AND TD.UNITS     > 0 ' ||
            '           AND TD.TRAN_DATE BETWEEN :d_from AND :d_to ' ||
            '           AND V.PACK_NO(+) = TD.REF_PACK_NO ' ||
            '           AND V.ITEM(+)    = TD.ITEM ' ||
            '         GROUP BY TD.REF_NO_2, TD.REF_NO_1, ' ||
            '                  NVL(TD.REF_PACK_NO, TD.ITEM), TD.ITEM) X ' ||
            ' GROUP BY X.REF_NO_2, X.REF_NO_1, X.SHIP_ITEM ' ||
            'HAVING COUNT(*) = (SELECT GREATEST(COUNT(*), 1) FROM V_PACKSKU_QTY P ' ||
            '                    WHERE P.PACK_NO = X.SHIP_ITEM)';
   BEGIN
      EXECUTE IMMEDIATE L_sql
         BULK COLLECT INTO L_ship, L_distro, L_item, L_cost
         USING I_date_from, I_date_to;
   EXCEPTION
      WHEN TABLE_NOT_FOUND THEN
         return TRUE;
   END;

   FOR i IN 1 .. L_ship.COUNT LOOP
      L_key := BOOKED_KEY(L_ship(i), L_distro(i), L_item(i));
      if NOT LP_booked_cache.EXISTS(L_key) then
         LP_booked_cache(L_key) := L_cost(i);
         O_rows := O_rows + 1;
      end if;
   END LOOP;

   return TRUE;

EXCEPTION
   WHEN OTHERS THEN
      O_error_message := SQL_LIB.CREATE_MSG('PACKAGE_ERROR', SQLERRM || ' [' || I_table || ']',
                                            L_program, TO_CHAR(SQLCODE));
      return FALSE;
END LOAD_BOOKED_CHUNK;
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Function : GET_NET_COST_V1
-- Purpose  : V1 (reverse-engineered) net unit cost of one SHIPSKU line, for lines with
--            no tran 32 / 38 posting found. The charge tables are read only here, so the
--            driving cursor no longer joins TSFDETAIL / ALLOC_DETAIL.
--              'T' : to = TSFHEAD.TO_LOC, seq = MIN(TSFDETAIL.TSF_SEQ_NO) of the item.
--              'A' : SHIPSKU only holds the alloc_no. The to-locs are the ALLOC_DETAIL
--                    rows for the shipment's to-loc: the store itself, or EVERY virtual
--                    WH under the shipment's physical to-WH (an allocation can go to two
--                    virtual WHs of the same physical WH). The net cost is worked out per
--                    to-loc (charges can differ) and weighted by QTY_ALLOCATED.
--            net = (UNIT_COST - specific - price-based charges) / (1 + value %)
------------------------------------------------------------------------------------------
FUNCTION GET_NET_COST_V1
(
   O_error_message   IN OUT RTK_ERRORS.RTK_TEXT%TYPE,
   O_net_cost        IN OUT NUMBER,
   I_distro_type     IN     SHIPSKU.DISTRO_TYPE%TYPE,
   I_distro_no       IN     SHIPSKU.DISTRO_NO%TYPE,
   I_item            IN     SHIPSKU.ITEM%TYPE,
   I_unit_cost       IN     SHIPSKU.UNIT_COST%TYPE,
   I_ship_date       IN     SHIPMENT.SHIP_DATE%TYPE,
   I_ship_to_loc     IN     SHIPMENT.TO_LOC%TYPE,
   I_from_loc        IN     SHIPMENT.FROM_LOC%TYPE,
   I_from_loc_type   IN     SHIPMENT.FROM_LOC_TYPE%TYPE
)
RETURN BOOLEAN
IS
   L_program     VARCHAR2(100) := 'ALS_INT_CI_SHIP_COST_PKG.GET_NET_COST_V1';
   L_spec        NUMBER;
   L_fixed       NUMBER;
   L_pct         NUMBER;
   L_net         NUMBER;
   L_tsf_seq_no  TSFDETAIL.TSF_SEQ_NO%TYPE;
   L_to_loc      TSFHEAD.TO_LOC%TYPE;
   L_to_loc_type TSFHEAD.TO_LOC_TYPE%TYPE;
   L_ext         NUMBER := 0;
   L_wgt         NUMBER := 0;
   L_sum         NUMBER := 0;
   L_cnt         NUMBER := 0;

   CURSOR C_TSF IS
      SELECT TH.TO_LOC,
             TH.TO_LOC_TYPE,
             (SELECT MIN(TD.TSF_SEQ_NO)
                FROM TSFDETAIL TD
               WHERE TD.TSF_NO = TH.TSF_NO
                 AND TD.ITEM   = I_item)
        FROM TSFHEAD TH
       WHERE TH.TSF_NO = I_distro_no;

   CURSOR C_ALLOC_TO IS
      SELECT AD.TO_LOC,
             AD.TO_LOC_TYPE,
             NVL(AD.QTY_ALLOCATED, 0) QTY
        FROM ALLOC_DETAIL AD
       WHERE AD.ALLOC_NO = I_distro_no
         AND (   (AD.TO_LOC_TYPE = 'W'
                  AND AD.TO_LOC IN (SELECT VW.WH FROM WH VW WHERE VW.PHYSICAL_WH = I_ship_to_loc))
              OR (AD.TO_LOC_TYPE != 'W' AND AD.TO_LOC = I_ship_to_loc));
BEGIN
   O_net_cost := I_unit_cost;
   if I_unit_cost is NULL or I_from_loc is NULL then
      return TRUE;
   end if;

   if I_distro_type = 'T' then
      open C_TSF;
      fetch C_TSF into L_to_loc, L_to_loc_type, L_tsf_seq_no;
      close C_TSF;
      if L_to_loc is NOT NULL then
         if GET_CHRG_SPLIT(O_error_message, L_spec, L_fixed, L_pct,
                           I_distro_type, I_distro_no, L_tsf_seq_no, I_ship_date, I_item,
                           I_from_loc, I_from_loc_type, L_to_loc, L_to_loc_type) = FALSE then
            return FALSE;
         end if;
         O_net_cost := (I_unit_cost - L_spec - L_fixed) / (1 + L_pct);
      end if;

   elsif I_distro_type = 'A' then
      FOR r IN C_ALLOC_TO LOOP
         if GET_CHRG_SPLIT(O_error_message, L_spec, L_fixed, L_pct,
                           I_distro_type, I_distro_no, NULL, I_ship_date, I_item,
                           I_from_loc, I_from_loc_type, r.TO_LOC, r.TO_LOC_TYPE) = FALSE then
            return FALSE;
         end if;
         L_net := (I_unit_cost - L_spec - L_fixed) / (1 + L_pct);
         L_ext := L_ext + L_net * r.QTY;
         L_wgt := L_wgt + r.QTY;
         L_sum := L_sum + L_net;
         L_cnt := L_cnt + 1;
      END LOOP;
      if L_wgt > 0 then
         O_net_cost := L_ext / L_wgt;
      elsif L_cnt > 0 then
         O_net_cost := L_sum / L_cnt;
      end if;
   end if;

   return TRUE;

EXCEPTION
   WHEN OTHERS THEN
      O_error_message := SQL_LIB.CREATE_MSG('PACKAGE_ERROR', SQLERRM, L_program, TO_CHAR(SQLCODE));
      return FALSE;
END GET_NET_COST_V1;
------------------------------------------------------------------------------------------

------------------------------------------------------------------------------------------
-- Procedure : LOG_STEP
-- Purpose   : Step statistics. Each step is
--               - shown in V$SESSION.ACTION while it runs (DBMS_APPLICATION_INFO),
--               - written to DBMS_OUTPUT,
--               - inserted into ALS_INT_CI_SHIP_COST_STEP_LOG (autonomous transaction)
--                 when that table exists (see ALS_INT_CI_SHIP_COST_STEP_LOG.sql);
--                 if it does not, logging is skipped and the load is not affected.
------------------------------------------------------------------------------------------
PROCEDURE LOG_STEP
(
   I_run_id      IN NUMBER,
   I_step_no     IN NUMBER,
   I_step_name   IN VARCHAR2,
   I_row_count   IN NUMBER,
   I_start_cs    IN NUMBER,
   I_note        IN VARCHAR2 DEFAULT NULL
)
IS
   PRAGMA AUTONOMOUS_TRANSACTION;
   L_sec  NUMBER := ROUND((DBMS_UTILITY.GET_TIME - I_start_cs) / 100, 2);
BEGIN
   DBMS_OUTPUT.PUT_LINE(RPAD(I_step_no || ' ' || I_step_name, 34) ||
                        ' rows ' || LPAD(NVL(TO_CHAR(I_row_count), '-'), 9) ||
                        '  sec ' || LPAD(TO_CHAR(L_sec, 'FM99990.00'), 9) ||
                        CASE WHEN I_note IS NOT NULL THEN '  ' || I_note END);
   BEGIN
      EXECUTE IMMEDIATE
         'INSERT INTO ALS_INT_CI_SHIP_COST_STEP_LOG ' ||
         '(RUN_ID, STEP_NO, STEP_NAME, ROW_COUNT, ELAPSED_SEC, NOTE, LOG_DATETIME) ' ||
         'VALUES (:1, :2, :3, :4, :5, :6, SYSDATE)'
         USING I_run_id, I_step_no, I_step_name, I_row_count, L_sec, SUBSTR(I_note, 1, 400);
      COMMIT;
   EXCEPTION
      WHEN OTHERS THEN
         ROLLBACK;
   END;
END LOG_STEP;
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

   L_net_unit_cost     NUMBER;
   L_grp_key           VARCHAR2(400);
   L_idx               VARCHAR2(400);
   L_line_key          VARCHAR2(400);
   L_line_ctx          VARCHAR2(400);   -- line being costed, for error messages

   -- step statistics
   L_run_id            NUMBER := TO_NUMBER(TO_CHAR(SYSTIMESTAMP, 'YYYYMMDDHH24MISSFF3'));
   L_t0                NUMBER;
   L_t_run             NUMBER := DBMS_UTILITY.GET_TIME;
   L_t_v1              NUMBER := 0;
   L_cnt               NUMBER;
   L_found             NUMBER;
   L_v1_lines          NUMBER := 0;
   L_booked_lines      NUMBER := 0;

   UPCHRG_CALC_ERROR       EXCEPTION;

   ------------------------------------------------------------------
   -- Driving cursor: one row per SHIPSKU line of the shipments whose ASN was created
   -- in this run's window. Kept to what every line needs:
   --   RUN_SHIP  : the run's shipments from ALS_INT_ASN_STG (drives the query)
   --   SHIPMENT / SHIPSKU / WH (physical from, legacy name, currency) / item / division
   --   from virtual WH of the distro (TSFHEAD.FROM_LOC / ALLOC_HEADER.WH), filtered on
   --   WH.TSF_ENTITY_ID = LP_tsf_entity_id (replaces the ALS_INT_CROSS_REF lookup)
   -- TSFDETAIL, ALLOC_DETAIL and the charge tables are read only in GET_NET_COST_V1,
   -- for lines with no TRAN_DATA posting. ALLOC_DETAIL is no longer joined here, so an
   -- allocation to two virtual WHs of one physical WH cannot repeat a SHIPSKU line.
   ------------------------------------------------------------------
   CURSOR C_SHIP_LINES IS
      WITH RUN_SHIP AS
      (
         SELECT /*+ MATERIALIZE */ DISTINCT ASN.SHIPMENT_NO
           FROM ALS_INT_ASN_STG ASN
          WHERE ASN.DOC_TYPE         = 'TSF'
            AND ASN.ACTION_TYPE      = 'Create'
            AND ASN.CREATE_DATETIME  >  L_last_update_date
            AND ASN.CREATE_DATETIME  <= L_curr_watermark
      )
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
             NVL(SK.QTY_EXPECTED,0)          QTY_EXPECTED,
             SK.UNIT_COST,
             SH.SHIP_DATE,
             SH.TO_LOC                       SHIP_TO_LOC,
             SK.DISTRO_TYPE,
             SK.DISTRO_NO,
             TH.FROM_LOC                     CHRG_FROM_LOC,
             -- FW below proves the from-loc is a WH; TSFHEAD.FROM_LOC_TYPE is not used
             -- (a 'S' there made CURRENCY_SQL.GET_CURR_LOC fail: ERROR_CURR_LOCATION).
             'W'                             CHRG_FROM_LOC_TYPE
        FROM RUN_SHIP           RS,
             SHIPMENT           SH,
             SHIPSKU            SK,
             WH                 W,
             ALS_INT_HB_ATTRIBS HB,
             V_ITEM_MASTER      IM,
             DIVISION           DV,
             TSFHEAD            TH,
             WH                 FW
       WHERE SH.SHIPMENT      = RS.SHIPMENT_NO
         AND SK.SHIPMENT      = SH.SHIPMENT
         AND SH.FROM_LOC_TYPE = 'W'
         AND W.WH             = SH.FROM_LOC
         AND IM.ITEM          = SK.ITEM
         AND DV.DIVISION      = IM.DIVISION
         AND HB.RMS_ITEM_ID(+)= SK.ITEM
         AND SK.DISTRO_TYPE   = 'T'
         AND TH.TSF_NO        = SK.DISTRO_NO
         AND FW.WH            = TH.FROM_LOC
         AND FW.TSF_ENTITY_ID = LP_tsf_entity_id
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
             NVL(SK.QTY_EXPECTED,0)          QTY_EXPECTED,
             SK.UNIT_COST,
             SH.SHIP_DATE,
             SH.TO_LOC                       SHIP_TO_LOC,
             SK.DISTRO_TYPE,
             SK.DISTRO_NO,
             AH.WH                           CHRG_FROM_LOC,
             'W'                             CHRG_FROM_LOC_TYPE
        FROM RUN_SHIP           RS,
             SHIPMENT           SH,
             SHIPSKU            SK,
             WH                 W,
             ALS_INT_HB_ATTRIBS HB,
             V_ITEM_MASTER      IM,
             DIVISION           DV,
             ALLOC_HEADER       AH,
             WH                 FW
       WHERE SH.SHIPMENT      = RS.SHIPMENT_NO
         AND SK.SHIPMENT      = SH.SHIPMENT
         AND SH.FROM_LOC_TYPE = 'W'
         AND W.WH             = SH.FROM_LOC
         AND IM.ITEM          = SK.ITEM
         AND DV.DIVISION      = IM.DIVISION
         AND HB.RMS_ITEM_ID(+)= SK.ITEM
         AND SK.DISTRO_TYPE   = 'A'
         AND AH.ALLOC_NO      = SK.DISTRO_NO
         AND AH.ITEM          = SK.ITEM
         AND FW.WH            = AH.WH
         AND FW.TSF_ENTITY_ID = LP_tsf_entity_id;

   TYPE T_LINE_TAB IS TABLE OF C_SHIP_LINES%ROWTYPE;
   L_batch             T_LINE_TAB;
   L_lines             T_LINE_TAB := T_LINE_TAB();

   -- Shipments still to look up in a TRAN_DATA table, with their ship date
   TYPE T_TAB_LIST  IS TABLE OF VARCHAR2(30);
   L_tables            T_TAB_LIST := T_TAB_LIST('TRAN_DATA', 'IF_TRAN_DATA');
   TYPE T_DATE_MAP  IS TABLE OF DATE INDEX BY VARCHAR2(40);
   L_need              T_DATE_MAP;
   L_ship_key          VARCHAR2(40);
   L_ship_list         VARCHAR2(32767);
   L_list_cnt          PLS_INTEGER;
   L_d_from            DATE;
   L_d_to              DATE;

   ------------------------------------------------------------------
   -- Aggregation buffer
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
   LP_fixed_cache.DELETE;
   LP_pct_cache.DELETE;
   LP_booked_cache.DELETE;
   DBMS_APPLICATION_INFO.SET_MODULE('ALS_INT_CI_SHIP_COST_PKG', 'START');

   ------------------------------------------------------------------
   -- Step 1: watermark (current = SYSDATE - 60 seconds; previous from delta control)
   ------------------------------------------------------------------
   L_t0 := DBMS_UTILITY.GET_TIME;
   DBMS_APPLICATION_INFO.SET_ACTION('1 WATERMARK');
   L_curr_watermark :=
      SYSTIMESTAMP - NUMTODSINTERVAL(60,'SECOND');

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
   LOG_STEP(L_run_id, 1, 'WATERMARK', NULL, L_t0,
            TO_CHAR(L_last_update_date, 'DD-MON-YY HH24:MI:SS') || ' -> ' ||
            TO_CHAR(L_curr_watermark, 'DD-MON-YY HH24:MI:SS') ||
            CASE WHEN NOT LP_use_tran_data THEN ' (V1: TRAN_DATA lookup off)' END);

   ------------------------------------------------------------------
   -- Step 2: archive processed records and purge them from the main table
   ------------------------------------------------------------------
   L_t0 := DBMS_UTILITY.GET_TIME;
   DBMS_APPLICATION_INFO.SET_ACTION('2 ARCHIVE');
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
   LOG_STEP(L_run_id, 2, 'ARCHIVE', SQL%ROWCOUNT, L_t0);

   ------------------------------------------------------------------
   -- Step 3: driving cursor, all lines of the run (bulk, 1000 at a time)
   ------------------------------------------------------------------
   L_t0 := DBMS_UTILITY.GET_TIME;
   DBMS_APPLICATION_INFO.SET_ACTION('3 DRIVING CURSOR');
   OPEN C_SHIP_LINES;
   LOOP
      FETCH C_SHIP_LINES BULK COLLECT INTO L_batch LIMIT 1000;
      EXIT WHEN L_batch.COUNT = 0;
      FOR i IN 1 .. L_batch.COUNT LOOP
         L_lines.EXTEND;
         L_lines(L_lines.COUNT) := L_batch(i);
      END LOOP;
      EXIT WHEN C_SHIP_LINES%NOTFOUND;
   END LOOP;
   CLOSE C_SHIP_LINES;
   LOG_STEP(L_run_id, 3, 'DRIVING CURSOR', L_lines.COUNT, L_t0);

   ------------------------------------------------------------------
   -- Steps 4-5: booked cost, set-based. TRAN_DATA first; IF_TRAN_DATA only for the
   -- shipments that still have a line without a posting. Each table is read once per
   -- block of up to 500 shipments. TRAN_DATA_HISTORY is not read (see SOP in the
   -- change history).
   ------------------------------------------------------------------
   if LP_use_tran_data then
      FOR t IN 1 .. L_tables.COUNT LOOP
         L_t0    := DBMS_UTILITY.GET_TIME;
         DBMS_APPLICATION_INFO.SET_ACTION((3 + t) || ' BOOKED ' || L_tables(t));
         L_found := 0;
         L_need.DELETE;
         FOR i IN 1 .. L_lines.COUNT LOOP
            if L_lines(i).CHRG_FROM_LOC is NOT NULL
               and NOT LP_booked_cache.EXISTS(BOOKED_KEY(L_lines(i).SHIPMENT,
                                                         L_lines(i).DISTRO_NO,
                                                         L_lines(i).RMS_ITEM)) then
               L_need(TO_CHAR(L_lines(i).SHIPMENT)) := TRUNC(L_lines(i).SHIP_DATE);
            end if;
         END LOOP;
         L_cnt := L_need.COUNT;

         L_ship_key  := L_need.FIRST;
         L_ship_list := NULL;
         L_list_cnt  := 0;
         L_d_from    := NULL;
         L_d_to      := NULL;
         WHILE L_ship_key IS NOT NULL LOOP
            L_ship_list := L_ship_list || CASE WHEN L_list_cnt > 0 THEN ',' END || L_ship_key;
            L_list_cnt  := L_list_cnt + 1;
            L_d_from    := LEAST(NVL(L_d_from, L_need(L_ship_key)), L_need(L_ship_key));
            L_d_to      := GREATEST(NVL(L_d_to, L_need(L_ship_key)), L_need(L_ship_key));
            L_ship_key  := L_need.NEXT(L_ship_key);

            if L_list_cnt = 500 or L_ship_key IS NULL then
               if LOAD_BOOKED_CHUNK(O_error_message,
                                    L_found,
                                    L_tables(t),
                                    L_ship_list,
                                    L_d_from - 1,
                                    L_d_to + 7) = FALSE then
                  RAISE UPCHRG_CALC_ERROR;
               end if;
               L_ship_list := NULL;
               L_list_cnt  := 0;
               L_d_from    := NULL;
               L_d_to      := NULL;
            end if;
         END LOOP;
         LOG_STEP(L_run_id, 3 + t, 'BOOKED ' || L_tables(t), L_found, L_t0,
                  L_cnt || ' shipments queried, ' || L_found || ' item keys found');
      END LOOP;
   end if;

   ------------------------------------------------------------------
   -- Step 6: net cost per line (posting, else V1) and aggregation
   ------------------------------------------------------------------
   L_t0 := DBMS_UTILITY.GET_TIME;
   DBMS_APPLICATION_INFO.SET_ACTION('6 NET COST + AGGREGATE');
   FOR i IN 1 .. L_lines.COUNT LOOP

      L_line_key := BOOKED_KEY(L_lines(i).SHIPMENT, L_lines(i).DISTRO_NO, L_lines(i).RMS_ITEM);

      if L_lines(i).UNIT_COST is NULL then
         L_net_unit_cost := NULL;
      elsif LP_booked_cache.EXISTS(L_line_key) then
         -- the amount RMS posted on tran 32 / 38 for this shipment / distro / item
         L_net_unit_cost := LP_booked_cache(L_line_key);
         L_booked_lines  := L_booked_lines + 1;
      else
         -- not posted in TRAN_DATA / IF_TRAN_DATA: V1 calculation
         L_cnt := DBMS_UTILITY.GET_TIME;
         L_line_ctx := 'shipment ' || L_lines(i).SHIPMENT ||
                       ' distro '  || L_lines(i).DISTRO_TYPE || ' ' || L_lines(i).DISTRO_NO ||
                       ' item '    || L_lines(i).RMS_ITEM ||
                       ' from '    || L_lines(i).CHRG_FROM_LOC || '/' || L_lines(i).CHRG_FROM_LOC_TYPE ||
                       ' ship to ' || L_lines(i).SHIP_TO_LOC;
         if GET_NET_COST_V1(O_error_message,
                            L_net_unit_cost,
                            L_lines(i).DISTRO_TYPE,
                            L_lines(i).DISTRO_NO,
                            L_lines(i).RMS_ITEM,
                            L_lines(i).UNIT_COST,
                            L_lines(i).SHIP_DATE,
                            L_lines(i).SHIP_TO_LOC,
                            L_lines(i).CHRG_FROM_LOC,
                            L_lines(i).CHRG_FROM_LOC_TYPE) = FALSE then
            RAISE UPCHRG_CALC_ERROR;
         end if;
         L_t_v1     := L_t_v1 + (DBMS_UTILITY.GET_TIME - L_cnt);
         L_line_ctx := NULL;
         L_v1_lines := L_v1_lines + 1;
      end if;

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

      -- SHIP_COST = SUM(net_unit_cost * qty) / SUM(qty); lines without cost excluded
      if L_net_unit_cost is NOT NULL then
         L_agg_map(L_grp_key).COST_EXT := L_agg_map(L_grp_key).COST_EXT
                                          + (L_net_unit_cost * L_lines(i).QTY_EXPECTED);
         L_agg_map(L_grp_key).COST_QTY := L_agg_map(L_grp_key).COST_QTY + L_lines(i).QTY_EXPECTED;
         L_agg_map(L_grp_key).COST_SUM := L_agg_map(L_grp_key).COST_SUM + L_net_unit_cost;
         L_agg_map(L_grp_key).COST_CNT := L_agg_map(L_grp_key).COST_CNT + 1;
      end if;

   END LOOP;
   LOG_STEP(L_run_id, 6, 'NET COST + AGGREGATE', L_lines.COUNT, L_t0,
            L_booked_lines || ' lines from posting, ' || L_v1_lines || ' lines V1 (' ||
            TO_CHAR(ROUND(L_t_v1 / 100, 2), 'FM99990.00') || ' sec in V1 / charge tables)');

   ------------------------------------------------------------------
   -- Step 7: populate shipment cost stage
   ------------------------------------------------------------------
   L_t0 := DBMS_UTILITY.GET_TIME;
   DBMS_APPLICATION_INFO.SET_ACTION('7 INSERT');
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
   LOG_STEP(L_run_id, 7, 'INSERT ALS_INT_CI_SHIP_COST', L_rows_loaded, L_t0);

   ------------------------------------------------------------------
   -- Step 8: update delta control, commit
   ------------------------------------------------------------------
   L_t0 := DBMS_UTILITY.GET_TIME;
   DBMS_APPLICATION_INFO.SET_ACTION('8 WATERMARK + COMMIT');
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
   LOG_STEP(L_run_id, 8, 'WATERMARK + COMMIT', NULL, L_t0);
   LOG_STEP(L_run_id, 9, 'TOTAL', L_rows_loaded, L_t_run);

   LP_spec_cache.DELETE;
   LP_fixed_cache.DELETE;
   LP_pct_cache.DELETE;
   LP_booked_cache.DELETE;
   DBMS_APPLICATION_INFO.SET_MODULE(NULL, NULL);

   RETURN TRUE;

EXCEPTION
   WHEN UPCHRG_CALC_ERROR THEN
      -- O_error_message already populated
      if C_SHIP_LINES%ISOPEN then
         CLOSE C_SHIP_LINES;
      end if;
      ROLLBACK;
      LOG_STEP(L_run_id, 99, 'FAILED', NULL, L_t_run,
               SUBSTR(O_error_message || CASE WHEN L_line_ctx IS NOT NULL
                                              THEN ' | ' || L_line_ctx END, 1, 400));
      if L_line_ctx IS NOT NULL then
         O_error_message := SUBSTR(O_error_message || ' | ' || L_line_ctx, 1, 255);
      end if;
      LP_spec_cache.DELETE;
      LP_fixed_cache.DELETE;
      LP_pct_cache.DELETE;
      LP_booked_cache.DELETE;
      DBMS_APPLICATION_INFO.SET_MODULE(NULL, NULL);
      RETURN FALSE;

   WHEN OTHERS THEN
      if C_SHIP_LINES%ISOPEN then
         CLOSE C_SHIP_LINES;
      end if;

      ROLLBACK;
      O_error_message :=
         SQL_LIB.CREATE_MSG
         (
            'PACKAGE_ERROR',
            SQLERRM,
            L_program,
            TO_CHAR(SQLCODE)
         );
      LOG_STEP(L_run_id, 99, 'FAILED', NULL, L_t_run,
               SUBSTR(O_error_message || CASE WHEN L_line_ctx IS NOT NULL
                                              THEN ' | ' || L_line_ctx END, 1, 400));
      LP_spec_cache.DELETE;
      LP_fixed_cache.DELETE;
      LP_pct_cache.DELETE;
      LP_booked_cache.DELETE;
      DBMS_APPLICATION_INFO.SET_MODULE(NULL, NULL);

      RETURN FALSE;

END LOAD_SHIP_COST;

END ALS_INT_CI_SHIP_COST_PKG;
