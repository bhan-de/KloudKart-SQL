-- =============================================================================
-- 95_report_reconciliation.sql  —  prove the FAST reports give the RIGHT numbers
-- =============================================================================
-- A fast report is worthless if it is wrong. Each check below recomputes the
-- same figures with a plain, obviously-correct query straight over the base
-- tables (slow, but easy to read and trust), then diffs the two.
--
-- Run after sql/00_run_all.sql:   psql "$DATABASE_URL" -f sql/95_report_reconciliation.sql
-- Read-only.
--
-- SQL concepts:
--   EXCEPT              rows in the first result that are not in the second.
--                       (A EXCEPT B) and (B EXCEPT A) both empty  =>  A and B
--                       hold exactly the same rows: a diff tool for queries.
--   Correlated subquery the "obviously correct" (slow) way to compute per row.
-- =============================================================================
\pset pager off
\set as_of '2026-11-30'

CREATE TEMP TABLE recon (n int, check_name text, mismatches bigint);

-- Materialise the fast results once.
CREATE TEMP TABLE fast_report AS SELECT * FROM monday_report(:'as_of'::date);
CREATE TEMP TABLE fast_top100 AS SELECT * FROM monday_top100(:'as_of'::date);
CREATE INDEX ON fast_report (customer_id, month_start);   -- keeps check 3 quick
ANALYZE fast_report;

-- ---- 1. Lifetime total + order count per customer --------------------------
WITH fast AS (
    SELECT DISTINCT customer_id, total_spent, order_count FROM fast_report
),
plain AS (
    SELECT c.customer_id,
           coalesce((SELECT sum(o.total_amount) FROM orders o
                      WHERE o.customer_id = c.customer_id AND o.status = 'completed'
                        AND o.order_date < :'as_of'::date), 0) AS total_spent,
           (SELECT count(*) FROM orders o
             WHERE o.customer_id = c.customer_id AND o.status = 'completed'
               AND o.order_date < :'as_of'::date) AS order_count
    FROM customers c
)
INSERT INTO recon
SELECT 1, 'Lifetime total + order count, every customer (fast vs plain, both ways)',
       (SELECT count(*) FROM (SELECT * FROM fast EXCEPT SELECT * FROM plain) a)
     + (SELECT count(*) FROM (SELECT * FROM plain EXCEPT SELECT * FROM fast) b);

-- ---- 2. Monthly spend per customer per month -------------------------------
WITH fast AS (
    SELECT customer_id, month_start, month_spend FROM fast_report WHERE month_spend <> 0
),
plain AS (
    SELECT customer_id, date_trunc('month', order_date)::date AS month_start, sum(total_amount) AS month_spend
    FROM orders
    WHERE status = 'completed'
      AND order_date >= date '2025-11-01' AND order_date < date '2026-11-01'
    GROUP BY 1, 2
)
INSERT INTO recon
SELECT 2, 'Monthly spend, trailing 12 months (fast vs plain, both ways)',
       (SELECT count(*) FROM (SELECT * FROM fast EXCEPT SELECT * FROM plain) a)
     + (SELECT count(*) FROM (SELECT * FROM plain EXCEPT SELECT * FROM fast) b);

-- ---- 3. Running total = sum of that customer's months so far ---------------
INSERT INTO recon
SELECT 3, 'Running total equals sum of months up to that month',
       count(*)
FROM fast_report f
WHERE f.running_total <> (SELECT sum(g.month_spend) FROM fast_report g
                           WHERE g.customer_id = f.customer_id AND g.month_start <= f.month_start);

-- ---- 4. Shape: every customer has exactly 12 months ------------------------
INSERT INTO recon
SELECT 4, 'Every customer appears with exactly 12 months',
       (SELECT count(*) FROM (SELECT customer_id FROM fast_report GROUP BY 1 HAVING count(*) <> 12) x)
     + abs((SELECT count(DISTINCT customer_id) FROM fast_report) - (SELECT count(*) FROM customers));

-- ---- 5. Grand total ties out ------------------------------------------------
INSERT INTO recon
SELECT 5, 'Grand total of lifetime spend = completed revenue before as-of date',
       CASE WHEN (SELECT sum(DISTINCT_t) FROM (SELECT DISTINCT customer_id, total_spent AS DISTINCT_t FROM fast_report) x)
               = (SELECT sum(total_amount) FROM orders WHERE status = 'completed' AND order_date < :'as_of'::date)
            THEN 0 ELSE 1 END;

-- ---- 6. Top-100 = the 100 highest spenders, by a plain ORDER BY ... LIMIT ---
WITH plain AS (
    SELECT customer_id, sum(total_amount) AS total_spent
    FROM orders WHERE status = 'completed' AND order_date < :'as_of'::date
    GROUP BY customer_id ORDER BY total_spent DESC LIMIT 100
)
INSERT INTO recon
SELECT 6, 'Top-100 customers and totals (fast vs plain ORDER BY/LIMIT, both ways)',
       (SELECT count(*) FROM (SELECT customer_id, total_spent FROM fast_top100 EXCEPT SELECT * FROM plain) a)
     + (SELECT count(*) FROM (SELECT * FROM plain EXCEPT SELECT customer_id, total_spent FROM fast_top100) b);

-- ---- 7. Top-100 agrees with the full report's ranking -----------------------
INSERT INTO recon
SELECT 7, 'Top-100 ranks match the full report''s ranks',
       count(*)
FROM fast_top100 t
JOIN (SELECT DISTINCT customer_id, spend_rank FROM fast_report) r USING (customer_id)
WHERE t.spend_rank <> r.spend_rank;

-- ---- 8. Low-stock rollup: each category = plain count over its subtree -------
-- The plain version walks the tree independently (its own recursive query)
-- and counts low-stock products under each category.
WITH RECURSIVE sub AS (
    SELECT category_id AS top_id, category_id FROM categories
  UNION
    SELECT s.top_id, c.category_id FROM sub s JOIN categories c ON c.parent_id = s.category_id
),
plain AS (
    SELECT s.top_id AS category_id,
           count(p.product_id)                                   AS products,
           count(p.product_id) FILTER (WHERE p.stock_quantity <= 10) AS low_stock,
           count(p.product_id) FILTER (WHERE p.stock_quantity = 0)   AS out_of_stock
    FROM sub s LEFT JOIN products p ON p.category_id = s.category_id
    GROUP BY s.top_id
),
fast AS (SELECT category_id, products, low_stock, out_of_stock FROM low_stock_rollup)
INSERT INTO recon
SELECT 8, 'Low-stock rollup per category (fast vs independent plain walk, both ways)',
       (SELECT count(*) FROM (SELECT * FROM fast EXCEPT SELECT * FROM plain) a)
     + (SELECT count(*) FROM (SELECT * FROM plain EXCEPT SELECT * FROM fast) b);

-- ---- 9. Top of each tree = every categorised low-stock product, once ---------
INSERT INTO recon
SELECT 9, 'Root categories'' low-stock counts add up to all categorised low-stock products',
       abs((SELECT sum(low_stock) FROM low_stock_rollup WHERE depth = 1)
         - (SELECT count(*) FROM products WHERE stock_quantity <= 10 AND category_id IS NOT NULL));

SELECT n AS "#", check_name AS "check", mismatches,
       CASE WHEN mismatches = 0 THEN 'PASS' ELSE 'FAIL' END AS result
FROM recon ORDER BY n;

SELECT CASE WHEN sum(mismatches) = 0
            THEN format('RECONCILIATION: ALL %s CHECKS PASS (fast reports match plain queries)', count(*))
            ELSE format('RECONCILIATION: %s CHECKS FAILING', count(*) FILTER (WHERE mismatches <> 0)) END AS verdict
FROM recon;
