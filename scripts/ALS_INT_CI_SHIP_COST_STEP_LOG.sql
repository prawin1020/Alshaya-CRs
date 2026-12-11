/* =============================================================================
   ALS_INT_CI_SHIP_COST_STEP_LOG.sql  (optional, run once in RMSINT)

   Step statistics of ALS_INT_CI_SHIP_COST_PKG.LOAD_SHIP_COST. The package writes here
   only if the table exists; without it the load runs unchanged (statistics then only
   in DBMS_OUTPUT and V$SESSION.ACTION).
   ============================================================================= */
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

CREATE INDEX ALS_INT_CI_SHIP_COST_STEP_LOG_I1 ON ALS_INT_CI_SHIP_COST_STEP_LOG (RUN_ID);

-- Read access for the support user, if needed:
-- GRANT SELECT ON ALS_INT_CI_SHIP_COST_STEP_LOG TO RMS_RO;

/* Last 10 runs, step by step:
SELECT run_id, step_no, step_name, row_count, elapsed_sec, note, log_datetime
  FROM als_int_ci_ship_cost_step_log
 WHERE run_id IN (SELECT run_id FROM (SELECT DISTINCT run_id FROM als_int_ci_ship_cost_step_log
                                       ORDER BY run_id DESC) WHERE ROWNUM <= 10)
 ORDER BY run_id DESC, step_no;
*/
