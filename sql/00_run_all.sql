-- =============================================================================
-- 00_run_all.sql  —  build the whole solution on a FRESH load
-- =============================================================================
-- From the folder holding schema.sql, load.sql and this sql/ folder:
--
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f schema.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f load.sql
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f sql/00_run_all.sql
--
-- (Docker: docker exec -it -w /work <container> psql -U postgres -d kloudkart ...)
--
-- race_test.py fires 400 concurrent connections. Postgres allows 100 by
-- default, so raise it once (then restart the server/container):
--   ALTER SYSTEM SET max_connections = 500;
-- =============================================================================
\set ON_ERROR_STOP on
\echo '== 01 data fixes'
\ir 01_data_fixes.sql
\echo '== 02 constraints and indexes'
\ir 02_constraints_and_indexes.sql
\echo '== 03 place_order'
\ir 03_place_order.sql
\echo '== 04 reports'
\ir 04_reports.sql
\echo '== 05 improvement: stock drift'
\ir 05_improvement_stock_drift.sql
\echo '== done'
