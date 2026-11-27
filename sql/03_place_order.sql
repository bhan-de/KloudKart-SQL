-- =============================================================================
-- 03_place_order.sql  —  order placement that cannot oversell
-- =============================================================================
-- Contract (fixed by race_test.py):
--   place_order(p_customer_id bigint, p_product_id bigint, p_quantity integer)
--   RETURNS TABLE (success boolean, order_id bigint, message text)
--
-- STRATEGY: one atomic, conditional UPDATE ("decrement only if enough stock").
--
--   UPDATE products SET stock_quantity = stock_quantity - q
--   WHERE product_id = p AND stock_quantity >= q
--   RETURNING price;
--
-- Why this is race-proof at the default READ COMMITTED isolation level:
--   * UPDATE takes a row lock on the product. A second buyer's UPDATE on the
--     same row WAITS until the first transaction commits or rolls back.
--   * When it resumes, Postgres RE-CHECKS the WHERE clause against the newly
--     committed row (not the old snapshot). If the first buyer took the last
--     unit, stock_quantity >= q is now false, zero rows are updated, and the
--     second buyer is told "out of stock".
--   * The check and the decrement are one statement, so there is no gap
--     between "look" and "take" for another buyer to slip into. That gap is
--     exactly the bug behind Nana's two oversells (read stock, then write it).
--   * No SERIALIZABLE isolation, so no serialization failures to retry, which
--     the contract forbids from reaching the client.
--
-- Everything (stock decrement, order, order line, ledger row) happens inside
-- one function call = one transaction: all of it commits, or none of it does.
-- The CHECK (stock_quantity >= 0) from 02_ is a safety net underneath.
--
-- SQL concepts: PL/pgSQL functions, RETURNS TABLE, UPDATE ... RETURNING,
-- row-level locks, READ COMMITTED re-check, INSERT ... RETURNING,
-- exception handling (BEGIN ... EXCEPTION).
-- =============================================================================
\set ON_ERROR_STOP on

CREATE OR REPLACE FUNCTION place_order(
    p_customer_id bigint,
    p_product_id  bigint,
    p_quantity    integer
)
RETURNS TABLE (success boolean, order_id bigint, message text)
LANGUAGE plpgsql
AS $$
#variable_conflict use_column
DECLARE
    v_price     numeric(12,2);
    v_order_id  bigint;
    v_remaining integer;
BEGIN
    -- 1. Validate input cheaply, before touching any lock.
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RETURN QUERY SELECT false, NULL::bigint, 'invalid quantity: must be a positive whole number';
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM customers c WHERE c.customer_id = p_customer_id) THEN
        RETURN QUERY SELECT false, NULL::bigint, format('unknown customer %s', p_customer_id);
        RETURN;
    END IF;

    -- 2. The atomic check-and-take. Waits on the row lock if another buyer is
    --    mid-purchase, then re-evaluates "stock_quantity >= p_quantity".
    UPDATE products p
       SET stock_quantity = p.stock_quantity - p_quantity
     WHERE p.product_id = p_product_id
       AND p.stock_quantity >= p_quantity
    RETURNING p.price, p.stock_quantity INTO v_price, v_remaining;

    IF NOT FOUND THEN
        IF NOT EXISTS (SELECT 1 FROM products p WHERE p.product_id = p_product_id) THEN
            RETURN QUERY SELECT false, NULL::bigint, format('unknown product %s', p_product_id);
        ELSE
            RETURN QUERY SELECT false, NULL::bigint,
                format('Out of stock: fewer than %s unit(s) of product %s available',
                       p_quantity, p_product_id);
        END IF;
        RETURN;
    END IF;

    -- 3. Record the sale. Same transaction as the decrement.
    INSERT INTO orders (customer_id, order_date, status, total_amount)
    VALUES (p_customer_id, now()::timestamp(0), 'pending', v_price * p_quantity)
    RETURNING orders.order_id INTO v_order_id;

    INSERT INTO order_items (order_id, product_id, quantity, unit_price)
    VALUES (v_order_id, p_product_id, p_quantity, v_price);

    -- 4. The audit trail: one movement per sale, linked to its order.
    INSERT INTO inventory_log (product_id, change_qty, reason, created_at, note, order_id)
    VALUES (p_product_id, -p_quantity, 'sale', now()::timestamp(0),
            format('place_order: %s left after sale', v_remaining), v_order_id);

    RETURN QUERY SELECT true, v_order_id, format('order %s placed', v_order_id);

EXCEPTION
    -- Safety net: if the CHECK constraint ever fires (e.g. a future code path
    -- bypasses step 2), the whole call rolls back and the caller still gets a
    -- clean "out of stock" instead of a crash.
    WHEN check_violation THEN
        RETURN QUERY SELECT false, NULL::bigint, 'Out of stock (stock check refused the sale)';
END;
$$;

COMMENT ON FUNCTION place_order(bigint, bigint, integer) IS
  'Atomically decrements stock (only if enough), creates order + line + inventory_log sale row. '
  'Returns success=false with "out of stock" when stock is insufficient. Never oversells.';
