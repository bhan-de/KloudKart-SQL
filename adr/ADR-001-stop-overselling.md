# ADR-001: Stop overselling with an atomic conditional update

**Status:** Accepted · **Date:** 27 Nov 2026 · **Implements:** `sql/03_place_order.sql`, `CHECK (stock_quantity >= 0)` in `sql/02_constraints_and_indexes.sql`

## Context

Two orders for the last unit landed at the same moment and both succeeded, twice last month. The data shows the damage: 14 products have negative stock. The application reads the stock, decides there is enough, then writes the new stock. Between the read and the write, another buyer can read the same number. This is called a *check-then-act race*.

Requirements (`race_test.py`, run unmodified):
- Exactly one of two simultaneous buyers gets the last unit. The other gets a clear "out of stock".
- No unhandled errors, including serialization failures.
- Stock is never below zero.
- The order and its stock movement are written together or not at all.
- Every sale is logged.
- It must survive 400 attempts on one product in about 10 s.

## Decision

`place_order()` takes the stock with **one statement that checks and decrements at the same time**:

```sql
UPDATE products
   SET stock_quantity = stock_quantity - p_quantity
 WHERE product_id = p_product_id
   AND stock_quantity >= p_quantity
RETURNING price;
```

- **Zero rows updated** means "out of stock". The function returns `success = false` and a message containing "out of stock".
- **One row updated** means the order, its line and an `inventory_log` sale row (with the new `order_id`) are inserted in the same transaction.
- Postgres runs at its default **READ COMMITTED** isolation. The UPDATE locks the product row, so a second buyer waits. When the lock is released, Postgres **re-checks the WHERE clause against the newly committed stock**. If the first buyer took the last unit, the condition is false and the second buyer is refused.
- A `CHECK (stock_quantity >= 0)` constraint sits underneath as a safety net, for any future code path that forgets the rule. The function catches `check_violation` and still answers "out of stock".

## Evidence

`race_test.py` passed **5 of 5 full runs**. Test 2 (400 buyers, 50 units) sold exactly 50, with 350 clean refusals, 0 errors and about 1.4 s wall clock.

## Alternatives considered (and run against the same test: `sql/91_rejected_alternatives_demo.sql`)

| Alternative | Result in `race_test.py` | Why rejected |
|---|---|---|
| **Check-then-act** (what the app does today: `SELECT` stock, then `UPDATE` to the computed value) | **Failed 25/25 rounds**: both buyers won. Flash sale: **400 sold from 50 units**. | This is the bug itself. Each buyer overwrites the other's update (a "lost update"), so even the CHECK constraint can't see it. |
| **"Triggers will fix it"**: a BEFORE INSERT trigger on `order_items` checks stock, then decrements | **Failed 25/25 rounds**: never oversold (only because our CHECK constraint stopped it), but the loser got a **crash** (`CheckViolation` / raised exception), not "out of stock". Flash sale: 350 of 400 calls errored. | A trigger runs the same check-then-act logic and the same race. It only helps if it also locks the row or relies on a constraint, and then the caller still needs clean error handling. **Triggers alone would not have fixed it.** Without the CHECK constraint, it would have oversold. |
| `SELECT ... FOR UPDATE` then `UPDATE` | Would pass. | Correct, but two statements where one suffices, and it holds the lock slightly longer. We chose the simpler form. Same locking idea. |
| `SERIALIZABLE` isolation | Would raise serialization failures under contention. | They must be caught and retried in a loop. More code, more wasted work at 400 concurrent buyers, and the contract forbids failures reaching the client. |
| Advisory locks / a queue table / application-side mutex | — | Extra moving parts, and an app-side lock doesn't protect other writers (admin tools, imports). The database row is the single source of truth. |
| `CHECK` constraint alone | Prevents negatives. | The loser gets an exception, not a message. It is necessary as a safety net but not sufficient. |

## Consequences

- **Flash sales:** buyers of the *same* product queue on one row lock, each holding it for about 1 ms. 400 buyers clear in about 1.4 s on a laptop. Different products don't block each other.
- **Connections:** 400 simultaneous buyers means 400 connections. Postgres allows 100 by default. We raised `max_connections` to 500 for the test. In production, a connection pooler such as PgBouncer (free, runs on the same server, so no new bill) is the recommended next step. Without one, connection limits, not stock logic, become the failure point on flash-sale day.
- **Stock is reserved at order time** (status `pending`). Cancellations should add a `return` movement (recommendation).
- **Cost if wrong:** if another code path writes stock directly without this function, the CHECK constraint still prevents negatives, but that path's users see errors. All stock writes should go through `place_order()` or a sibling function.
