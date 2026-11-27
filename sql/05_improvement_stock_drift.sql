-- =============================================================================
-- 05_improvement_stock_drift.sql  —  beyond the brief: a stock-drift alarm
-- =============================================================================
-- Nana: "my stock counts no longer match reality closely enough to trust."
-- The inventory log is a full ledger: for 3,879 of 4,023 products, adding up
-- every movement gives exactly the stock_quantity on the product. For the
-- other 144 products it does not. Something changed the stock without a
-- movement (or a movement was logged and never applied: 40 corrections are
-- literally noted "recount, not applied").
--
-- stock_drift lists every product where the counter and the ledger disagree,
-- biggest gap first, with the last movement and any correction notes, so the
-- warehouse knows exactly which shelves to count. Once the trail is complete,
-- it should return zero rows; any new row means stock moved without a record.
--
-- SQL concepts: aggregates in a CTE, FILTER, string_agg, ordered-set-style
-- summaries, comparison of two sources of truth.
-- =============================================================================
\set ON_ERROR_STOP on

CREATE OR REPLACE VIEW stock_drift AS
WITH ledger AS (
    SELECT product_id,
           sum(change_qty)                                       AS ledger_balance,
           max(created_at)                                       AS last_movement_at,
           count(*) FILTER (WHERE reason = 'correction')         AS corrections,
           string_agg(DISTINCT note, '; ') FILTER (WHERE reason = 'correction' AND note IS NOT NULL)
                                                                 AS correction_notes
    FROM inventory_log
    GROUP BY product_id
)
SELECT p.product_id,
       p.product_name,
       p.stock_quantity                           AS counter_says,
       coalesce(l.ledger_balance, 0)              AS ledger_says,
       p.stock_quantity - coalesce(l.ledger_balance, 0) AS drift,
       abs(p.stock_quantity - coalesce(l.ledger_balance, 0)) * p.price AS drift_value,
       l.last_movement_at,
       l.corrections,
       l.correction_notes
FROM products p
LEFT JOIN ledger l USING (product_id)
WHERE p.stock_quantity <> coalesce(l.ledger_balance, 0);

-- A one-line health number for a dashboard or a morning check.
CREATE OR REPLACE VIEW stock_drift_summary AS
SELECT count(*)                      AS products_drifting,
       coalesce(sum(abs(drift)), 0)  AS units_unexplained,
       coalesce(sum(drift_value), 0) AS value_unexplained
FROM stock_drift;
