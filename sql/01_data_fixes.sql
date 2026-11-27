-- =============================================================================
-- 01_data_fixes.sql  —  Kloud Kart: repair the data the constraints will need
-- =============================================================================
-- Run after schema.sql + load.sql. Idempotent enough to run once per fresh load.
--
-- Principle: nothing is silently deleted. Rows that cannot be repaired are
-- MOVED to a `quarantine` schema with the reason, so an auditor (or Nana's
-- team) can inspect or restore them. Repairs to stock go through
-- inventory_log as 'correction' movements, so the ledger stays complete.
--
-- SQL concepts used here: CREATE SCHEMA, CREATE TABLE AS, DELETE ... USING,
-- anti-joins with NOT EXISTS, UPDATE with CASE, window function ROW_NUMBER().
-- =============================================================================
\set ON_ERROR_STOP on
BEGIN;

-- Fresh-load script: rebuild the quarantine area from scratch each run.
DROP SCHEMA IF EXISTS quarantine CASCADE;
CREATE SCHEMA quarantine;

-- -----------------------------------------------------------------------------
-- F1. Order status: 15 spellings of 5 statuses  ->  one canonical lowercase set
-- -----------------------------------------------------------------------------
-- Keep the original text for audit, then normalise. CASE maps the two real
-- spelling variants; trim/lower handle case and the stray leading space.
ALTER TABLE orders ADD COLUMN IF NOT EXISTS status_raw text;
UPDATE orders SET status_raw = status WHERE status_raw IS NULL;

UPDATE orders
SET status = CASE lower(trim(status))
               WHEN 'complete' THEN 'completed'
               WHEN 'canceled' THEN 'cancelled'
               ELSE lower(trim(status))
             END;

-- -----------------------------------------------------------------------------
-- F2. Order lines whose order header does not exist (692 lines, 689 orders)
-- -----------------------------------------------------------------------------
-- Anti-join: lines with no matching order. They cannot be attributed to a
-- customer or a date, so they are quarantined, not guessed at.
CREATE TABLE quarantine.order_items AS
SELECT i.*, 'order header missing'::text AS quarantine_reason, now() AS quarantined_at
FROM order_items i
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = i.order_id);

DELETE FROM order_items i
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = i.order_id);

-- -----------------------------------------------------------------------------
-- F3. Orders whose customer does not exist (210 orders, customer ids 999xxx)
-- -----------------------------------------------------------------------------
CREATE TABLE quarantine.orders AS
SELECT o.*, 'customer missing'::text AS quarantine_reason, now() AS quarantined_at
FROM orders o
WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.customer_id = o.customer_id);

INSERT INTO quarantine.order_items
SELECT i.*, 'parent order quarantined (customer missing)', now()
FROM order_items i
JOIN quarantine.orders q ON q.order_id = i.order_id;

DELETE FROM order_items i USING quarantine.orders q WHERE i.order_id = q.order_id;
DELETE FROM orders o      USING quarantine.orders q WHERE o.order_id = q.order_id;

-- -----------------------------------------------------------------------------
-- F4. Duplicated order lines (exact copies loaded twice)
-- -----------------------------------------------------------------------------
-- Same order, product, quantity and price appearing twice, the copy carrying a
-- much higher order_item_id. After removing the copy, 527 of 613 affected
-- orders reconcile to orders.total_amount exactly, which is the evidence these
-- are double inserts and not two genuine lines. Lines that differ in quantity
-- or price (39 pairs) are left alone: they may be genuine.
-- ROW_NUMBER() numbers each copy within its group; keep #1, quarantine the rest.
CREATE TABLE quarantine.order_items_duplicates AS
SELECT i.*, 'exact duplicate line'::text AS quarantine_reason, now() AS quarantined_at
FROM (
    SELECT *, row_number() OVER (PARTITION BY order_id, product_id, quantity, unit_price
                                 ORDER BY order_item_id) AS rn
    FROM order_items
) i
WHERE i.rn > 1;

DELETE FROM order_items i
USING quarantine.order_items_duplicates d
WHERE i.order_item_id = d.order_item_id;

-- -----------------------------------------------------------------------------
-- F5. Inventory movements for products that do not exist (120 rows, ids 99xxx)
-- -----------------------------------------------------------------------------
CREATE TABLE quarantine.inventory_log AS
SELECT l.*, 'product missing'::text AS quarantine_reason, now() AS quarantined_at
FROM inventory_log l
WHERE NOT EXISTS (SELECT 1 FROM products p WHERE p.product_id = l.product_id);

DELETE FROM inventory_log l
WHERE NOT EXISTS (SELECT 1 FROM products p WHERE p.product_id = l.product_id);

-- -----------------------------------------------------------------------------
-- F6. Category tree: a two-node cycle and a dangling parent
-- -----------------------------------------------------------------------------
-- 9001 'Seasonal Promotions' -> 9002 'Promotions' -> 9001 ... (cycle)
-- 9003 'Clearance' -> 8999 (does not exist)
-- Decision: 'Promotions' becomes a root and 'Seasonal Promotions' stays its
-- child (the name says which is the parent); 'Clearance' becomes a root.
CREATE TABLE quarantine.category_repairs (
    category_id integer, old_parent_id integer, new_parent_id integer,
    reason text, repaired_at timestamptz DEFAULT now()
);
INSERT INTO quarantine.category_repairs (category_id, old_parent_id, new_parent_id, reason) VALUES
    (9002, 9001, NULL, 'broke 9001<->9002 cycle: Promotions made a root'),
    (9003, 8999, NULL, 'parent 8999 does not exist: Clearance made a root');
UPDATE categories SET parent_id = NULL WHERE category_id IN (9002, 9003);

-- -----------------------------------------------------------------------------
-- F7. Negative stock (14 products): evidence of past overselling
-- -----------------------------------------------------------------------------
-- A stock level below zero is physically impossible. We bring each to zero
-- with an explicit, auditable correction movement, so the ledger explains the
-- jump, then the CHECK constraint in 02_ can be added.
INSERT INTO inventory_log (log_id, product_id, change_qty, reason, created_at, note)
SELECT (SELECT max(log_id) FROM inventory_log) + row_number() OVER (ORDER BY product_id),
       product_id, -stock_quantity, 'correction', now()::timestamp(0),
       'reset negative stock to 0 (oversold); physical count required'
FROM products
WHERE stock_quantity < 0;

UPDATE products SET stock_quantity = 0 WHERE stock_quantity < 0;

-- -----------------------------------------------------------------------------
-- Findings deliberately NOT changed (documented in the diagnosis):
--   * 2,398 orders whose total_amount differs from their lines: total_amount is
--     the agreed source of truth (discounts/fees not itemised).
--   * 300 order lines with no usable price (148 NULL, 152 = 0.00): the order
--     totals already include the real price, so total_amount stays the truth.
--   * 533 customers registered twice under the same email: merging people is
--     a business decision; flagged in the report view, not merged.
--   * 15 orders dated in the future (Dec 2026 to Aug 2027): kept, but every
--     report filters on an as-of date so they cannot inflate it.
--   * 144 products whose stock_quantity disagrees with the ledger: surfaced
--     by the stock_drift view (05_), not overwritten, because we cannot tell
--     which side is right without a physical count.
-- -----------------------------------------------------------------------------

COMMIT;

SELECT 'quarantine.orders' AS what, count(*) FROM quarantine.orders
UNION ALL SELECT 'quarantine.order_items', count(*) FROM quarantine.order_items
UNION ALL SELECT 'quarantine.order_items_duplicates', count(*) FROM quarantine.order_items_duplicates
UNION ALL SELECT 'quarantine.inventory_log', count(*) FROM quarantine.inventory_log
UNION ALL SELECT 'category repairs', count(*) FROM quarantine.category_repairs;
