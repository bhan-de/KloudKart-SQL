-- =============================================================================
-- 91_rejected_alternatives_demo.sql  —  evidence for ADR-1 (NOT part of the build)
-- =============================================================================
-- Two designs we rejected, built so race_test.py can prove they fail.
-- Run ONE variant, run race_test.py, then re-run 03_place_order.sql to restore.
--
--   psql ... -v variant=naive   -f sql/91_rejected_alternatives_demo.sql
--   psql ... -v variant=trigger -f sql/91_rejected_alternatives_demo.sql
-- =============================================================================
\set ON_ERROR_STOP on

-- Variant A: "check, then act" — read the stock, decide, then write it.
-- This is how the current application oversold twice: both buyers read 1,
-- both decide "enough", both write 0, both get an order.
CREATE OR REPLACE FUNCTION place_order_naive(p_customer_id bigint, p_product_id bigint, p_quantity integer)
RETURNS TABLE (success boolean, order_id bigint, message text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE v_stock integer; v_price numeric; v_order bigint;
BEGIN
    SELECT stock_quantity, price INTO v_stock, v_price FROM products WHERE product_id = p_product_id;
    PERFORM pg_sleep(0.01);                         -- the application's think time
    IF v_stock < p_quantity THEN
        RETURN QUERY SELECT false, NULL::bigint, 'out of stock'; RETURN;
    END IF;
    UPDATE products SET stock_quantity = v_stock - p_quantity WHERE product_id = p_product_id;
    INSERT INTO orders (customer_id, order_date, status, total_amount)
    VALUES (p_customer_id, now(), 'pending', v_price * p_quantity) RETURNING orders.order_id INTO v_order;
    INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (v_order, p_product_id, p_quantity, v_price);
    INSERT INTO inventory_log (product_id, change_qty, reason, note, order_id) VALUES (p_product_id, -p_quantity, 'sale', 'naive', v_order);
    RETURN QUERY SELECT true, v_order, 'ok';
END $$;

-- Variant B: "a trigger will fix it" — the order is inserted, and a BEFORE
-- INSERT trigger on order_items checks stock and decrements it.
CREATE OR REPLACE FUNCTION trg_check_stock() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_stock integer;
BEGIN
    SELECT stock_quantity INTO v_stock FROM products WHERE product_id = NEW.product_id;
    IF v_stock < NEW.quantity THEN
        RAISE EXCEPTION 'out of stock';
    END IF;
    UPDATE products SET stock_quantity = stock_quantity - NEW.quantity WHERE product_id = NEW.product_id;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION place_order_trigger(p_customer_id bigint, p_product_id bigint, p_quantity integer)
RETURNS TABLE (success boolean, order_id bigint, message text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE v_price numeric; v_order bigint;
BEGIN
    SELECT price INTO v_price FROM products WHERE product_id = p_product_id;
    INSERT INTO orders (customer_id, order_date, status, total_amount)
    VALUES (p_customer_id, now(), 'pending', v_price * p_quantity) RETURNING orders.order_id INTO v_order;
    INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (v_order, p_product_id, p_quantity, v_price);
    INSERT INTO inventory_log (product_id, change_qty, reason, note, order_id) VALUES (p_product_id, -p_quantity, 'sale', 'trigger', v_order);
    RETURN QUERY SELECT true, v_order, 'ok';
END $$;

\if :{?variant}
\else
  \set variant naive
\endif
SELECT :'variant' = 'trigger' AS use_trigger \gset
\if :use_trigger
  DROP TRIGGER IF EXISTS check_stock ON order_items;
  CREATE TRIGGER check_stock BEFORE INSERT ON order_items FOR EACH ROW EXECUTE FUNCTION trg_check_stock();
  DROP FUNCTION IF EXISTS place_order(bigint, bigint, integer);
  ALTER FUNCTION place_order_trigger(bigint, bigint, integer) RENAME TO place_order;
\else
  DROP FUNCTION IF EXISTS place_order(bigint, bigint, integer);
  ALTER FUNCTION place_order_naive(bigint, bigint, integer) RENAME TO place_order;
\endif
