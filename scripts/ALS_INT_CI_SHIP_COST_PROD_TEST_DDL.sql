/* =============================================================================
   ALS_INT_CI_SHIP_COST_PROD_TEST_DDL.sql        *** PRODUCTION TEST ONLY ***

   Run ONCE, connected as the test schema (DMF_USER_AME), before
   ALS_INT_CI_SHIP_COST_PROD_TEST_BLOCK.sql.

   Creates empty copies of the tables the load writes, and lets the read-only schema
   (RMS_RO) write to them. Structures are copied from RMSINT so column types match.
   Needs SELECT on the three RMSINT tables for this user; if that is not granted,
   ask the DBA to run the CTAS as a privileged user with the schema prefix.

   To clean up after the test: drop the four tables.
   ============================================================================= */

CREATE TABLE ALS_INT_CI_SHIP_COST      AS SELECT * FROM RMSINT.ALS_INT_CI_SHIP_COST      WHERE 1 = 0;
CREATE TABLE ALS_INT_CI_SHIP_COST_HIST AS SELECT * FROM RMSINT.ALS_INT_CI_SHIP_COST_HIST WHERE 1 = 0;
CREATE TABLE ALS_INT_RMS_DEL_CTL       AS SELECT * FROM RMSINT.ALS_INT_RMS_DEL_CTL       WHERE 1 = 0;

CREATE TABLE ALS_INT_CI_SHIP_COST_STEP_LOG
(
   RUN_ID        NUMBER(20)     NOT NULL,   -- YYYYMMDDHH24MISSFF3 of the run start
   STEP_NO       NUMBER(3)      NOT NULL,
   STEP_NAME     VARCHAR2(60)   NOT NULL,
   ROW_COUNT     NUMBER,
   ELAPSED_SEC   NUMBER(12,2),
   NOTE          VARCHAR2(400),
   LOG_DATETIME  DATE           NOT NULL
);

GRANT SELECT, INSERT, UPDATE, DELETE ON ALS_INT_CI_SHIP_COST          TO RMS_RO;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALS_INT_CI_SHIP_COST_HIST     TO RMS_RO;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALS_INT_RMS_DEL_CTL           TO RMS_RO;
GRANT SELECT, INSERT                 ON ALS_INT_CI_SHIP_COST_STEP_LOG TO RMS_RO;

/* Grants RMS_RO itself needs (DBA / owners), if not already in place:
     EXECUTE on RMS01.UP_CHARGE_SQL, RMS01.CURRENCY_SQL, RMS01.TRANSFER_COST_SQL,
                RMS01.SQL_LIB   (with synonyms in RMS_RO)
     SELECT  on RMS01.TRAN_DATA, RMS01.IF_TRAN_DATA, RMS01.V_PACKSKU_QTY and the RMS
                tables of the driving cursor; RMSINT.ALS_INT_ASN_STG, ALS_INT_HB_ATTRIBS
   UP_CHARGE_SQL and CURRENCY_SQL are AUTHID CURRENT_USER: run from RMS_RO they read
   their tables through RMS_RO's synonyms, so those must exist for the tables they use
   (e.g. CURRENCY_RATES, CURRENCIES, SYSTEM_OPTIONS, ITEM_SUPP_COUNTRY, ITEM_CHRG_DETAIL). */
