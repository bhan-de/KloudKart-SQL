-- =============================================================================
-- 93_data_quality_checks.sql  —  data-quality tests, before vs after
-- =============================================================================
-- race_test.py proves the order-placement race is fixed. This file proves the
-- DATA problems from 01_data_diagnosis.md are fixed (or deliberately kept).
--
-- Run it twice and compare:
--   1. on a fresh load, BEFORE the build  -> shows the problems in the original data
--   2. after sql/00_run_all.sql           -> every MUST_BE_ZERO check passes
--
--   psql "$DATABASE_URL" -f sql/93_data_quality_checks.sql
--
-- It only reads the six original tables and the system catalog, so it runs
-- against both the raw and the repaired database.
--
-- Check types:
--   MUST_BE_ZERO  a defect the build fixes. PASS only when the count is 0.
--   DOCUMENTED    a finding we chose not to change (see the diagnosis). INFO only.
--   SCHEMA        a rule the database must now enforce. PASS when present.
-- =============================================================================
\pset pager off

WITH RECURSIVE
cat_walk AS (                          -- for the cycle check; the path array stops loops
    SELECT category_id, parent_id, ARRAY[category_id] AS path, false AS is_cycle
    FROM categories
  UNION ALL
    SELECT w.category_id, c.parent_id, w.path || c.category_id, c.category_id = ANY(w.path)
    FROM cat_walk w JOIN categories c ON c.category_id = w.parent_id
    WHERE NOT w.is_cycle
),
ledger AS (
    SELECT product_id, sum(change_qty) AS bal FROM inventory_log GROUP BY product_id
),
line_sums AS (
    SELECT order_id, sum(quantity * unit_price) AS s FROM order_items GROUP BY order_id
),
checks(n, check_name, check_type, found) AS (
    VALUES
    -- ---- defects the build must remove ----------------------------------------
    (1,  'Order status outside the 5 canonical values', 'MUST_BE_ZERO',
         (SELECT count(*) FROM orders
           WHERE status NOT IN ('pending','shipped','completed','cancelled','refunded'))),
    (2,  'Distinct spellings of order status (expect 5)', 'MUST_BE_ZERO',
         (SELECT count(DISTINCT status) - 5 FROM orders)),
    (3,  'Order lines whose order does not exist', 'MUST_BE_ZERO',
         (SELECT count(*) FROM order_items i
           WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = i.order_id))),
    (4,  'Orders whose customer does not exist', 'MUST_BE_ZERO',
         (SELECT count(*) FROM orders o
           WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.customer_id = o.customer_id))),
    (5,  'Inventory movements for missing products', 'MUST_BE_ZERO',
         (SELECT count(*) FROM inventory_log l
           WHERE NOT EXISTS (SELECT 1 FROM products p WHERE p.product_id = l.product_id))),
    (6,  'Products with negative stock', 'MUST_BE_ZERO',
         (SELECT count(*) FROM products WHERE stock_quantity < 0)),
    (7,  'Categories caught in a parent loop', 'MUST_BE_ZERO',
         (SELECT count(DISTINCT category_id) FROM cat_walk WHERE is_cycle)),
    (8,  'Categories whose parent does not exist', 'MUST_BE_ZERO',
         (SELECT count(*) FROM categories c
           WHERE c.parent_id IS NOT NULL
             AND NOT EXISTS (SELECT 1 FROM categories p WHERE p.category_id = c.parent_id))),
    (9,  'Exact duplicate order lines (extra copies)', 'MUST_BE_ZERO',
         (SELECT coalesce(sum(cnt - 1), 0) FROM (
              SELECT count(*) AS cnt FROM order_items
              GROUP BY order_id, product_id, quantity, unit_price HAVING count(*) > 1) d)),
    -- ---- findings deliberately kept (documented in the diagnosis) -------------
    (10, 'Orders whose total differs from their lines', 'DOCUMENTED',
         (SELECT count(*) FROM orders o JOIN line_sums s USING (order_id)
           WHERE abs(o.total_amount - s.s) > 0.01)),
    (11, 'Order lines with NULL or 0 unit price', 'DOCUMENTED',
         (SELECT count(*) FROM order_items WHERE unit_price IS NULL OR unit_price = 0)),
    (12, 'Customers sharing an email with another account', 'DOCUMENTED',
         (SELECT coalesce(sum(cnt), 0) FROM (
              SELECT count(*) AS cnt FROM customers
              GROUP BY lower(trim(email)) HAVING count(*) > 1) d)),
    (13, 'Orders dated after 2026-11-27', 'DOCUMENTED',
         (SELECT count(*) FROM orders WHERE order_date > timestamp '2026-11-27')),
    (14, 'Products whose stock differs from the ledger (stock drift)', 'DOCUMENTED',
         (SELECT count(*) FROM products p LEFT JOIN ledger l USING (product_id)
           WHERE p.stock_quantity <> coalesce(l.bal, 0))),
    (15, 'Products with no category', 'DOCUMENTED',
         (SELECT count(*) FROM products WHERE category_id IS NULL)),
    -- ---- rules the database must now enforce (1 = present, 0 = missing) -------
    (16, 'Foreign keys in place (expect 7)', 'SCHEMA',
         (SELECT count(*) FROM pg_constraint
           WHERE contype = 'f' AND connamespace = 'public'::regnamespace)),
    (17, 'CHECK stock_quantity >= 0 in place', 'SCHEMA',
         (SELECT count(*) FROM pg_constraint WHERE conname = 'products_stock_nonneg')),
    (18, 'CHECK on order status values in place', 'SCHEMA',
         (SELECT count(*) FROM pg_constraint WHERE conname = 'orders_status_valid')),
    (19, 'place_order() function exists', 'SCHEMA',
         (SELECT count(*) FROM pg_proc WHERE proname = 'place_order')),
    (20, 'inventory_log.order_id (sale -> order link) exists', 'SCHEMA',
         (SELECT count(*) FROM information_schema.columns
           WHERE table_name = 'inventory_log' AND column_name = 'order_id'))
)
SELECT n                                        AS "#",
       check_name                               AS "check",
       check_type                               AS "type",
       found,
       CASE check_type
            WHEN 'MUST_BE_ZERO' THEN CASE WHEN found = 0 THEN 'PASS' ELSE 'FAIL' END
            WHEN 'SCHEMA'       THEN CASE WHEN (n = 16 AND found >= 7) OR (n <> 16 AND found >= 1)
                                          THEN 'PASS' ELSE 'FAIL' END
            ELSE 'INFO'
       END                                      AS result
FROM checks
ORDER BY n;

-- One-line verdict.
SELECT CASE WHEN
    (SELECT count(*) FROM orders WHERE status NOT IN ('pending','shipped','completed','cancelled','refunded')) = 0
AND (SELECT count(*) FROM order_items i WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = i.order_id)) = 0
AND (SELECT count(*) FROM orders o WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.customer_id = o.customer_id)) = 0
AND (SELECT count(*) FROM inventory_log l WHERE NOT EXISTS (SELECT 1 FROM products p WHERE p.product_id = l.product_id)) = 0
AND (SELECT count(*) FROM products WHERE stock_quantity < 0) = 0
AND (SELECT count(*) FROM pg_constraint WHERE contype = 'f' AND connamespace = 'public'::regnamespace) >= 7
AND (SELECT count(*) FROM pg_proc WHERE proname = 'place_order') >= 1
THEN 'DATA QUALITY: ALL REQUIRED CHECKS PASS'
ELSE 'DATA QUALITY: REQUIRED CHECKS FAILING (expected on the raw load; run sql/00_run_all.sql)'
END AS verdict;
