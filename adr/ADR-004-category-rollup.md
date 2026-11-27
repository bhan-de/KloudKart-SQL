# ADR-004: Low-stock rollup with a recursive CTE and cycle detection

**Status:** Accepted · **Date:** 27 Nov 2026 · **Implements:** `category_paths`, `category_closure`, `low_stock_rollup`, `low_stock_products` in `sql/04_reports.sql`

## Context

Nana wants low stock "at a glance, rolled up through the nested category tree (Electronics → Phones → Phone Accessories → Cases), in a couple of seconds". Today the tree is 4 levels deep, but marketing keeps adding subcategories, and the brief forbids hard-coding the depth. The tree also contained a cycle (9001↔9002), which would make a naive recursive query loop forever. Low stock was decided as **10 units or fewer**.

## Decision

- **`category_paths`** is a recursive CTE. It starts at the roots (`parent_id IS NULL`) and repeatedly joins children, building `depth` and a breadcrumb (`Electronics > Phones > ...`). Depth is discovered, never assumed.
- **`category_closure`** is a recursive CTE that produces every (ancestor, descendant) pair, including each category paired with itself. A product in *Cases* counts towards *Phone Accessories*, *Phones* and *Electronics* in one join.
- Both use Postgres's **`CYCLE ... SET is_cycle USING visited`** clause. If someone creates a loop again, the recursion stops at the repeat instead of hanging. The foreign key and `CHECK (parent_id <> category_id)` stop the simplest mistakes at write time.
- **`low_stock_rollup`** gives one row per category, with products, low stock (`<= 10`), out of stock (`= 0`) and % low, using `count(*) FILTER (WHERE ...)` (conditional aggregates in one pass).
- **`low_stock_products`** is the drill-down list. Uncategorised products show as "(uncategorised)" so they are never invisible.
- The threshold lives in one place, `low_stock_threshold()` (returns 10), so changing it is a one-line edit.

## Evidence

Tested by re-creating the 9001↔9002 loop inside a transaction: the rollup still returned in milliseconds, with the two looping categories dropped out instead of hanging. The whole rollup runs in **about 4 to 6 ms** (`EXPLAIN ANALYZE`, `sql/92_timings_after.sql`), against a 2-second budget. The tree has 94 categories and 4,023 products.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| Self-joins `c1 JOIN c2 JOIN c3 JOIN c4` | Hard-codes the depth. The 5th level marketing adds is silently dropped. Forbidden by the brief. |
| Store a materialised path or closure table, maintained by triggers | Faster at millions of categories, but adds triggers to maintain on every category change. At 94 categories recursion takes milliseconds, so it isn't worth the moving parts. It is the upgrade path if the tree grows by orders of magnitude. |
| `ltree` extension | Neat, but it requires an extension plus path maintenance, and changes the table. Not needed at this size. |
| Materialized view of the rollup | Stock changes with every sale, so a cached rollup is stale exactly when it matters (flash sales). A live query at about 5 ms needs no cache. |
| Recursive CTE without cycle protection | Never terminates on the real data: 9001 → 9002 → 9001 repeats forever with UNION ALL. |

## Consequences

- New subcategories appear automatically at any depth.
- **Cost if wrong:** if the tree grew to tens of thousands of nodes, recursion would slow down. The fix is a closure table, and the views' output wouldn't change.
- With today's stock, about 48% of products are "low". That is a signal the threshold or the stock counts need attention (see `stock_drift`), not a bug in the rollup.
