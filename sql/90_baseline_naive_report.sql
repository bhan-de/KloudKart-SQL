-- 90_baseline_naive_report.sql
-- The "before" measurement: a Monday report written the way it is usually
-- written first, with one correlated subquery per output column, run against
-- the schema as delivered (primary keys only, no other indexes, raw statuses).
-- Run on a FRESH LOAD, before 01_..05_, to reproduce the baseline timing.
-- It is deliberately naive. Do not use it in production.
\timing on
SET statement_timeout = '15min';

EXPLAIN (ANALYZE, BUFFERS, SUMMARY)
SELECT c.customer_id,
       c.full_name,
       (SELECT sum(o.total_amount) FROM orders o
         WHERE o.customer_id = c.customer_id
           AND lower(trim(o.status)) IN ('completed','complete'))           AS total_spent,
       (SELECT count(*) FROM orders o
         WHERE o.customer_id = c.customer_id
           AND lower(trim(o.status)) IN ('completed','complete'))           AS order_count,
       m.month_start,
       (SELECT coalesce(sum(o.total_amount),0) FROM orders o
         WHERE o.customer_id = c.customer_id
           AND lower(trim(o.status)) IN ('completed','complete')
           AND o.order_date >= m.month_start
           AND o.order_date <  m.month_start + interval '1 month')          AS month_spend,
       (SELECT coalesce(sum(o.total_amount),0) FROM orders o
         WHERE o.customer_id = c.customer_id
           AND lower(trim(o.status)) IN ('completed','complete')
           AND o.order_date >= date '2025-11-01'
           AND o.order_date <  m.month_start + interval '1 month')          AS running_total
FROM customers c
CROSS JOIN generate_series(date '2025-11-01', date '2026-10-01', interval '1 month') AS m(month_start)
ORDER BY total_spent DESC NULLS LAST, c.customer_id, m.month_start;

-- -----------------------------------------------------------------------------
-- Middle measurement: the REWRITTEN single-pass query (same logic as
-- monday_report in 04_reports.sql) on the SAME raw schema: no new indexes,
-- statuses still messy (so it cleans them inline). This isolates how much of
-- the gain comes from the query shape alone, before any index is added.
-- -----------------------------------------------------------------------------
RESET statement_timeout;
EXPLAIN (ANALYZE, BUFFERS, SUMMARY, TIMING OFF)
WITH o AS (
    SELECT customer_id, order_date, total_amount FROM orders
    WHERE lower(trim(status)) IN ('completed','complete') AND order_date < date '2026-11-30'
),
lifetime AS (SELECT customer_id, sum(total_amount) total_spent, count(*) order_count FROM o GROUP BY 1),
ranked AS (
    SELECT c.customer_id, coalesce(l.total_spent,0) total_spent, coalesce(l.order_count,0) order_count,
           rank() OVER (ORDER BY coalesce(l.total_spent,0) DESC) spend_rank
    FROM customers c LEFT JOIN lifetime l USING (customer_id)
),
monthly AS (
    SELECT customer_id, date_trunc('month', order_date)::date month_start, sum(total_amount) month_spend
    FROM o WHERE order_date >= date '2025-11-01' AND order_date < date '2026-11-01' GROUP BY 1, 2
),
months AS (SELECT gs::date month_start FROM generate_series(date '2025-11-01', date '2026-10-01', interval '1 month') gs)
SELECT r.customer_id, r.total_spent, r.order_count, r.spend_rank, m.month_start,
       coalesce(mo.month_spend,0) month_spend,
       sum(coalesce(mo.month_spend,0)) OVER (PARTITION BY r.customer_id ORDER BY m.month_start) running_total
FROM ranked r CROSS JOIN months m
LEFT JOIN monthly mo ON mo.customer_id = r.customer_id AND mo.month_start = m.month_start;
