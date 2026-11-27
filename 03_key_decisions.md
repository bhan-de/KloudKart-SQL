# Kloud Kart: key decisions

This document answers the three questions in the brief: how overselling was solved and whether triggers alone would have, how the report was made fast, and where we assumed something the brief left open. The full reasoning, rejected alternatives and evidence for each are in the four ADRs in `adr/`.

## 1. Overselling: solved by an atomic conditional update ([ADR-001](adr/ADR-001-stop-overselling.md))

`place_order()` checks and decrements stock in **one statement** (`UPDATE ... SET stock = stock - q WHERE stock >= q`). Postgres locks the product row, makes the second buyer wait, and re-checks the condition against the committed stock, so only one buyer can take the last unit. The order, its line and the ledger movement are written in the same transaction. A `CHECK (stock_quantity >= 0)` constraint is the safety net.

**Result:** `race_test.py` passes unmodified, 5 runs out of 5. The flash sale sold exactly 50 of 50 units to 400 buyers, with 0 errors, in about 1.4 s.

**Would triggers alone have fixed it? No.** We built it and ran the same test:

| Design | Two buyers, last unit (25 rounds) | Flash sale (400 buyers, 50 units) |
|---|---|---|
| Today's check-then-act | Failed 25/25: **both** buyers won | **400 sold** from 50 units |
| Trigger checks stock before insert | Failed 25/25: loser got a **crash**, not "out of stock" | 50 sold, **350 errors** |
| **Atomic conditional update (ours)** | **Passed 25/25** | **50 sold, 350 clean refusals, 0 errors** |

A trigger runs the same read-then-write logic, so it inherits the same race. It only avoided overselling because our CHECK constraint caught it, and then it failed the "instant, clear out of stock" requirement.

## 2. A fast Monday report ([ADR-002](adr/ADR-002-fast-monday-report.md))

The slow report is the shape of the query, not the size of the server. Per-customer correlated subqueries re-scan the whole orders table about 2 million times. We rewrote it as a single pass: CTEs that aggregate once, `generate_series` for the 12 months, `SUM() OVER` for the running total and `RANK() OVER` for the ranking. A partial covering index supports it.

| Version | Time |
|---|---|
| Naive correlated subqueries (before) | did not finish in 15 min (about 3 h extrapolated) |
| Naive + index on `customer_id` | 10.4 s |
| Rewritten single pass, no new indexes | 1.3 s |
| Final `monday_report()` (485,040 rows) | 1.35 to 1.50 s |
| Final `monday_top100()` | about 0.1 s |

Details are in ADR-002. **The bigger server someone priced would not fix this:** a query that rescans the table millions of times stays slow on any hardware.

## 3. Category rollup ([ADR-004](adr/ADR-004-category-rollup.md)) and data policy ([ADR-003](adr/ADR-003-data-cleaning-policy.md))

The rollup uses a recursive CTE with `CYCLE` detection, so there is no hard-coded depth and a future category loop can't hang it. It runs in about 5 ms. Bad data is quarantined, never deleted, and then constraints stop it coming back.

## How the decisions are verified

Four test files back these decisions, so each one is proven rather than claimed:
- `race_test.py` (the race)
- `sql/93_data_quality_checks.sql` (data clean vs the original load)
- `sql/94_constraint_tests.sql` (17 kinds of bad write refused)
- `sql/95_report_reconciliation.sql` (fast reports equal plain queries, compared with `EXCEPT` both ways)

The point of the last one: a fast report is only valuable if it is also right.

## 4. Where we assumed something the brief left open

| Open point | Decision | Cost to Nana if we're wrong |
|---|---|---|
| Time zone of timestamps | GMT (Accra local time, UTC+0, no daylight saving) | Orders near midnight at a month boundary land in the wrong month |
| What counts as revenue | Completed orders only | Spend is understated for shipped orders not yet marked complete (12,848 orders) |
| Source of truth for spend | `orders.total_amount` (what the customer paid) | 1,935 orders differ from their lines. If lines were right, those customers' spend and rank shift |
| "Trailing 12 months" | The 12 complete calendar months before the report date | A report run mid-month excludes the current partial month by design |
| Report date vs future-dated orders | Orders after the report date are ignored | None for the report. The 15 future orders still need a business explanation |
| Low-stock threshold | Fixed: 10 units or fewer, defined once | About 48% of products are flagged today. The number may need tuning once stock drift is fixed |
| Duplicate customer accounts | Flagged, not merged | Spend is split for 533 people. One top-100 position changes if they are merged |
| Unattributable rows | Quarantined, reversible | If the 999xxx customers are real, GHS 0.67 M of orders is missing until restored |
| Category loop and dangling parent | 'Promotions' and 'Clearance' made roots | 6 products could sit under the wrong parent until marketing confirms |
| When stock is taken | At order placement (`pending`), not at shipping | Cancellations must add a `return` movement, or stock stays reserved |
| Concurrency limit | `max_connections` raised to 500 for the test | Without a pooler (PgBouncer), connections, not stock logic, fail first on flash-sale day |

## 5. What survives flash-sale volume, and what a naive build would have cost

**Survives:**
- **Overselling:** at 400 buyers on one product, the row lock serialises them at about 1 ms each, and different products don't block each other.
- **Fast reads:** the report and rollup are read-only and fast, so they don't hold locks that would slow checkout.
- **Audit trail:** the ledger gets one row per sale, linked to the order.

**Watch:**
- **Connection count:** use a pooler.
- **Partial index upkeep:** the report index is only touched by completed orders, so new `pending` orders don't pay for it at checkout.

**What a naive build would have cost:**
- **No locking:** 350 phantom sales in a single 50-unit flash sale, each one a refund and a bad review.
- **Trigger-only:** 350 customers seeing an error page instead of "out of stock".
- **Exact-match status filter:** a Monday report showing 20% of real revenue.
- **Recursive rollup with no cycle guard:** a query that never returns.
- **A bigger server:** a monthly bill that doesn't fix the query.
