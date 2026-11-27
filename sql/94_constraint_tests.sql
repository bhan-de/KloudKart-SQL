-- =============================================================================
-- 94_constraint_tests.sql  —  prove the database now REFUSES bad data
-- =============================================================================
-- 93_ checks that today's data is clean. This file checks that tomorrow's data
-- stays clean: it tries to write each kind of bad row the diagnosis found and
-- expects the database to reject it.
--
-- Run after sql/00_run_all.sql:   psql "$DATABASE_URL" -f sql/94_constraint_tests.sql
-- Everything runs inside one transaction that is ROLLED BACK: no data changes.
--
-- SQL concepts:
--   DO $$ ... $$        an anonymous PL/pgSQL block (a one-off script, no function)
--   BEGIN ... EXCEPTION WHEN <error> THEN ...
--                       catch a specific error class; the failed statement is
--                       undone (a savepoint), the block carries on
--   SQLSTATE classes    23514 check_violation, 23503 foreign_key_violation,
--                       23502 not_null_violation
-- =============================================================================
\pset pager off
BEGIN;

CREATE TEMP TABLE constraint_results (n int, test text, expected text, got text, result text)
ON COMMIT DROP;

-- A small helper (temporary: lives only in this session): run one statement
-- that SHOULD fail, and record whether it failed with the expected error.
CREATE FUNCTION pg_temp.expect_reject(p_n int, p_test text, p_sql text, p_expected text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        EXECUTE p_sql;
        -- reached only if the bad write was ACCEPTED
        INSERT INTO constraint_results VALUES (p_n, p_test, p_expected, 'accepted', 'FAIL');
    EXCEPTION
        WHEN check_violation       THEN INSERT INTO constraint_results VALUES (p_n, p_test, p_expected, 'check_violation',
                                         CASE WHEN p_expected = 'check_violation' THEN 'PASS' ELSE 'FAIL' END);
        WHEN foreign_key_violation THEN INSERT INTO constraint_results VALUES (p_n, p_test, p_expected, 'foreign_key_violation',
                                         CASE WHEN p_expected = 'foreign_key_violation' THEN 'PASS' ELSE 'FAIL' END);
        WHEN not_null_violation    THEN INSERT INTO constraint_results VALUES (p_n, p_test, p_expected, 'not_null_violation',
                                         CASE WHEN p_expected = 'not_null_violation' THEN 'PASS' ELSE 'FAIL' END);
        WHEN OTHERS                THEN INSERT INTO constraint_results VALUES (p_n, p_test, p_expected, SQLSTATE || ' ' || SQLERRM, 'FAIL');
    END;
END $$;

DO $$
DECLARE
    c int := (SELECT min(customer_id) FROM customers);
    p int := (SELECT min(product_id)  FROM products);
    o int := (SELECT min(order_id)    FROM orders);
BEGIN
    -- Overselling / stock
    PERFORM pg_temp.expect_reject(1, 'Set stock below zero',
        format('UPDATE products SET stock_quantity = -1 WHERE product_id = %s', p), 'check_violation');
    PERFORM pg_temp.expect_reject(2, 'Product with zero price',
        'INSERT INTO products (product_id, product_name, price, stock_quantity) VALUES (-1, ''bad'', 0, 5)', 'check_violation');
    PERFORM pg_temp.expect_reject(3, 'Product with NULL stock',
        'INSERT INTO products (product_id, product_name, price, stock_quantity) VALUES (-2, ''bad'', 10, NULL)', 'not_null_violation');

    -- Status free text
    PERFORM pg_temp.expect_reject(4, 'Order with status '' Completed'' (old spelling)',
        format('INSERT INTO orders (customer_id, order_date, status, total_amount) VALUES (%s, now(), '' Completed'', 10)', c), 'check_violation');
    PERFORM pg_temp.expect_reject(5, 'Order with NULL status',
        format('INSERT INTO orders (customer_id, order_date, status, total_amount) VALUES (%s, now(), NULL, 10)', c), 'not_null_violation');
    PERFORM pg_temp.expect_reject(6, 'Order with negative total',
        format('INSERT INTO orders (customer_id, order_date, status, total_amount) VALUES (%s, now(), ''pending'', -5)', c), 'check_violation');

    -- Orphans
    PERFORM pg_temp.expect_reject(7, 'Order for a customer that does not exist',
        'INSERT INTO orders (customer_id, order_date, status, total_amount) VALUES (999999, now(), ''pending'', 10)', 'foreign_key_violation');
    PERFORM pg_temp.expect_reject(8, 'Order line for an order that does not exist',
        format('INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (-1, %s, 1, 10)', p), 'foreign_key_violation');
    PERFORM pg_temp.expect_reject(9, 'Order line for a product that does not exist',
        format('INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (%s, -1, 1, 10)', o), 'foreign_key_violation');
    PERFORM pg_temp.expect_reject(10, 'Movement for a product that does not exist',
        'INSERT INTO inventory_log (product_id, change_qty, reason) VALUES (99122, -1, ''sale'')', 'foreign_key_violation');
    PERFORM pg_temp.expect_reject(11, 'Delete a customer who has orders',
        format('DELETE FROM customers WHERE customer_id = (SELECT customer_id FROM orders WHERE order_id = %s)', o), 'foreign_key_violation');

    -- Order lines
    PERFORM pg_temp.expect_reject(12, 'Order line with quantity 0',
        format('INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (%s, %s, 0, 10)', o, p), 'check_violation');
    PERFORM pg_temp.expect_reject(13, 'Order line with negative price',
        format('INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (%s, %s, 1, -10)', o, p), 'check_violation');

    -- Ledger
    PERFORM pg_temp.expect_reject(14, 'Movement with unknown reason ''misc''',
        format('INSERT INTO inventory_log (product_id, change_qty, reason) VALUES (%s, 1, ''misc'')', p), 'check_violation');
    PERFORM pg_temp.expect_reject(15, 'A ''sale'' that ADDS stock',
        format('INSERT INTO inventory_log (product_id, change_qty, reason) VALUES (%s, 5, ''sale'')', p), 'check_violation');

    -- Category tree
    PERFORM pg_temp.expect_reject(16, 'Category that is its own parent',
        'UPDATE categories SET parent_id = category_id WHERE category_id = 101', 'check_violation');
    PERFORM pg_temp.expect_reject(17, 'Category whose parent does not exist',
        'UPDATE categories SET parent_id = 8999 WHERE category_id = 9003', 'foreign_key_violation');
END $$;

-- Positive control: a GOOD order through place_order() must still work.
INSERT INTO constraint_results
SELECT 18, 'Positive control: place_order() accepts a valid order', 'success = true',
       CASE WHEN r.success THEN 'success = true' ELSE 'success = false: ' || r.message END,
       CASE WHEN r.success THEN 'PASS' ELSE 'FAIL' END
FROM place_order((SELECT min(customer_id) FROM customers),
                 (SELECT product_id FROM products WHERE stock_quantity >= 1 ORDER BY product_id LIMIT 1), 1) r;

SELECT n AS "#", test, expected, got, result FROM constraint_results ORDER BY n;

SELECT CASE WHEN count(*) FILTER (WHERE result = 'FAIL') = 0
            THEN format('CONSTRAINT TESTS: ALL %s PASS', count(*))
            ELSE format('CONSTRAINT TESTS: %s FAILING', count(*) FILTER (WHERE result = 'FAIL')) END AS verdict
FROM constraint_results;

ROLLBACK;   -- nothing written by this file survives
