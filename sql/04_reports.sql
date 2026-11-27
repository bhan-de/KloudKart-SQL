-- =============================================================================
-- 04_reports.sql  —  the Monday customer report and the low-stock rollup
-- =============================================================================
-- SQL concepts: CTEs (WITH), aggregates + GROUP BY, FILTER, generate_series,
-- CROSS JOIN, LEFT JOIN, window functions (SUM() OVER, RANK() OVER),
-- recursive CTEs with the CYCLE clause, SQL functions, views.
-- =============================================================================
\set ON_ERROR_STOP on

-- -----------------------------------------------------------------------------
-- Agreed decisions (see decisions log):
--   * revenue = completed orders only; orders.total_amount is the truth
--   * timestamps are GMT; months are calendar months in GMT
--   * "trailing 12 months" = the 12 COMPLETE calendar months before the
--     report date (a report run on Mon 30 Nov 2026 covers Nov 2025 to Oct 2026)
--   * orders dated after the report date are ignored (15 future-dated orders)
--   * low stock = 10 units or fewer (one hard-coded value, defined once below)
-- -----------------------------------------------------------------------------

-- =============================================================================
-- 1. MONDAY CUSTOMER REPORT
-- =============================================================================
-- One row per customer per month (12 rows per customer), carrying:
--   total_spent, order_count  - lifetime, completed orders up to the report date
--   spend_rank                - RANK() by total_spent (1 = biggest spender)
--   month_start, month_spend  - spend in that month (0 if none)
--   running_total             - cumulative spend through the 12-month window
--   shares_email_with         - other customer_ids registered with the same
--                               email (possible duplicate account), else NULL
CREATE OR REPLACE FUNCTION monday_report(p_as_of date DEFAULT current_date)
RETURNS TABLE (
    customer_id       integer,
    full_name         text,
    email             text,
    total_spent       numeric,
    order_count       bigint,
    spend_rank        bigint,
    month_start       date,
    month_spend       numeric,
    running_total     numeric,
    shares_email_with integer[]
)
LANGUAGE sql STABLE
AS $$
WITH bounds AS (                      -- the 12-month window, computed once
    SELECT (date_trunc('month', p_as_of) - interval '12 months')::date AS win_start,
            date_trunc('month', p_as_of)::date                         AS win_end
),
lifetime AS (                         -- aggregate: one row per customer
    SELECT o.customer_id,
           sum(o.total_amount) AS total_spent,
           count(*)            AS order_count
    FROM orders o
    WHERE o.status = 'completed'
      AND o.order_date < p_as_of
    GROUP BY o.customer_id
),
monthly AS (                          -- aggregate: one row per customer per month
    SELECT o.customer_id,
           date_trunc('month', o.order_date)::date AS month_start,
           sum(o.total_amount)                     AS month_spend
    FROM orders o, bounds b
    WHERE o.status = 'completed'
      AND o.order_date >= b.win_start
      AND o.order_date <  b.win_end
    GROUP BY 1, 2
),
ranked AS (                           -- window function over CUSTOMERS (one row each)
    SELECT c.customer_id,
           coalesce(l.total_spent, 0) AS total_spent,
           coalesce(l.order_count, 0) AS order_count,
           rank() OVER (ORDER BY coalesce(l.total_spent, 0) DESC) AS spend_rank
    FROM customers c
    LEFT JOIN lifetime l ON l.customer_id = c.customer_id
),
months AS (                           -- the 12 month buckets, even empty ones
    SELECT gs::date AS month_start
    FROM bounds b,
         generate_series(b.win_start, b.win_end - interval '1 month', interval '1 month') AS gs
),
dup_email AS (                        -- customers sharing an email address
    SELECT c1.customer_id,
           array_agg(c2.customer_id ORDER BY c2.customer_id) AS others
    FROM customers c1
    JOIN customers c2
      ON lower(trim(c2.email)) = lower(trim(c1.email))
     AND c2.customer_id <> c1.customer_id
    GROUP BY c1.customer_id
)
SELECT c.customer_id,
       c.full_name,
       c.email,
       r.total_spent,
       r.order_count,
       r.spend_rank,
       m.month_start,
       coalesce(mo.month_spend, 0)                                  AS month_spend,
       sum(coalesce(mo.month_spend, 0))
           OVER (PARTITION BY c.customer_id ORDER BY m.month_start) AS running_total,
       d.others                                                     AS shares_email_with
FROM customers c
CROSS JOIN months m                                    -- every customer x every month
JOIN ranked r            ON r.customer_id  = c.customer_id
LEFT JOIN monthly   mo ON mo.customer_id = c.customer_id AND mo.month_start = m.month_start
LEFT JOIN dup_email d  ON d.customer_id  = c.customer_id
$$;

COMMENT ON FUNCTION monday_report(date) IS
  'Weekly customer-spending report: per customer x 12 trailing complete months; '
  'lifetime total, order count, rank, monthly spend, running total. Completed orders only.';

-- One row per customer, top 100 by lifetime spend, with the trailing-12-month
-- spend. Built directly (not on top of monday_report) so it only touches the
-- customers it returns. RANK() keeps ties together, so a tie at #100 can
-- return slightly more than 100 rows.
CREATE OR REPLACE FUNCTION monday_top100(p_as_of date DEFAULT current_date)
RETURNS TABLE (
    spend_rank   bigint,
    customer_id  integer,
    full_name    text,
    email        text,
    total_spent  numeric,
    order_count  bigint,
    trailing_12m numeric
)
LANGUAGE sql STABLE
AS $$
WITH lifetime AS (
    SELECT o.customer_id,
           sum(o.total_amount) AS total_spent,
           count(*)            AS order_count,
           sum(o.total_amount) FILTER (
               WHERE o.order_date >= date_trunc('month', p_as_of) - interval '12 months'
                 AND o.order_date <  date_trunc('month', p_as_of)) AS trailing_12m
    FROM orders o
    WHERE o.status = 'completed'
      AND o.order_date < p_as_of
    GROUP BY o.customer_id
),
ranked AS (
    SELECT l.*, rank() OVER (ORDER BY l.total_spent DESC) AS spend_rank
    FROM lifetime l
)
SELECT r.spend_rank, c.customer_id, c.full_name, c.email,
       r.total_spent, r.order_count, coalesce(r.trailing_12m, 0)
FROM ranked r
JOIN customers c ON c.customer_id = r.customer_id
WHERE r.spend_rank <= 100
ORDER BY r.spend_rank, c.customer_id
$$;

-- =============================================================================
-- 2. LOW-STOCK ROLLUP THROUGH THE CATEGORY TREE
-- =============================================================================
-- The threshold, hard-coded once. IMMUTABLE lets Postgres inline it.
CREATE OR REPLACE FUNCTION low_stock_threshold() RETURNS integer
LANGUAGE sql IMMUTABLE AS $$ SELECT 10 $$;

-- category_paths: every category with its depth and full breadcrumb.
-- Recursive CTE: start at the roots (no parent), then repeatedly join children.
-- Depth is discovered, never hard-coded. The CYCLE clause stops the recursion
-- if someone ever creates a loop again (marketing adds categories by hand).
CREATE OR REPLACE VIEW category_paths AS
WITH RECURSIVE walk AS (
    SELECT c.category_id, c.category_name, c.parent_id,
           1 AS depth,
           c.category_name::text AS full_path
    FROM categories c
    WHERE c.parent_id IS NULL
  UNION ALL
    SELECT c.category_id, c.category_name, c.parent_id,
           w.depth + 1,
           w.full_path || ' > ' || c.category_name
    FROM walk w
    JOIN categories c ON c.parent_id = w.category_id
) CYCLE category_id SET is_cycle USING visited
SELECT category_id, category_name, parent_id, depth, full_path
FROM walk
WHERE NOT is_cycle;

-- category_closure: (ancestor, descendant) for every pair, including each
-- category with itself. This is what lets a product in "Cases" count towards
-- "Phone Accessories", "Phones" and "Electronics" all at once.
CREATE OR REPLACE VIEW category_closure AS
WITH RECURSIVE up AS (
    SELECT category_id AS descendant_id, category_id AS ancestor_id, parent_id
    FROM categories
  UNION ALL
    SELECT u.descendant_id, c.category_id, c.parent_id
    FROM up u
    JOIN categories c ON c.category_id = u.parent_id
) CYCLE ancestor_id SET is_cycle USING visited
SELECT descendant_id, ancestor_id FROM up WHERE NOT is_cycle;

-- The rollup Nana looks at: one row per category, counts include everything
-- beneath it. FILTER (WHERE ...) is a conditional aggregate: count only rows
-- that match, in the same pass.
CREATE OR REPLACE VIEW low_stock_rollup AS
SELECT cp.depth,
       cp.full_path                                                     AS category,
       cp.category_id,
       count(p.product_id)                                              AS products,
       count(p.product_id) FILTER (WHERE p.stock_quantity <= low_stock_threshold()) AS low_stock,
       count(p.product_id) FILTER (WHERE p.stock_quantity = 0)          AS out_of_stock,
       round(100.0 * count(p.product_id) FILTER (WHERE p.stock_quantity <= low_stock_threshold())
             / nullif(count(p.product_id), 0), 1)                       AS pct_low
FROM category_paths cp
JOIN category_closure cc ON cc.ancestor_id = cp.category_id
LEFT JOIN products p     ON p.category_id  = cc.descendant_id
GROUP BY cp.depth, cp.full_path, cp.category_id;

-- Drill-down: which products are low, and where they sit in the tree.
-- Products with no category (37 in the extract) show as '(uncategorised)'.
CREATE OR REPLACE VIEW low_stock_products AS
SELECT coalesce(cp.full_path, '(uncategorised)') AS category,
       p.product_id, p.product_name, p.stock_quantity, p.price
FROM products p
LEFT JOIN category_paths cp ON cp.category_id = p.category_id
WHERE p.stock_quantity <= low_stock_threshold();

-- =============================================================================
-- 3. AUDIT TRAIL: every stock movement, walkable product by product
-- =============================================================================
-- Running balance per product with a window function: SUM() OVER the product's
-- movements in time order. An auditor can pick any product and read, line by
-- line, how its stock got to where it is, and which order caused each sale
-- (for sales placed through place_order()).
CREATE OR REPLACE VIEW stock_audit_trail AS
SELECT l.product_id,
       p.product_name,
       l.created_at,
       l.log_id,
       l.reason,
       l.change_qty,
       sum(l.change_qty) OVER (PARTITION BY l.product_id
                               ORDER BY l.created_at, l.log_id)  AS balance_after,
       l.order_id,
       l.note
FROM inventory_log l
JOIN products p USING (product_id);
