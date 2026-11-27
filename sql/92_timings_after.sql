-- 92_timings_after.sql — the "after" measurements (run after 00_run_all.sql)
\timing on
\pset pager off
-- Full Monday report: every customer x 12 months (about 485,000 rows)
EXPLAIN (ANALYZE, BUFFERS, SUMMARY, TIMING OFF) SELECT * FROM monday_report(date '2026-11-30');
-- Top 100
EXPLAIN (ANALYZE, SUMMARY, TIMING OFF) SELECT * FROM monday_top100(date '2026-11-30');
-- Low-stock rollup through the whole category tree
EXPLAIN (ANALYZE, BUFFERS, SUMMARY, TIMING OFF) SELECT * FROM low_stock_rollup ORDER BY low_stock DESC;
