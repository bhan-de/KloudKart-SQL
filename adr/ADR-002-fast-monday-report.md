# ADR-002: Make the Monday report fast by rewriting the query, not buying a server

**Status:** Accepted · **Date:** 27 Nov 2026 · **Implements:** `monday_report()`, `monday_top100()` in `sql/04_reports.sql`, indexes in `sql/02_constraints_and_indexes.sql` · **Evidence:** `sql/90_baseline_naive_report.sql`, `sql/92_timings_after.sql`

## Context

Adwoa's weekly report takes about 40 minutes and some Mondays doesn't finish. Nana wants, for every customer:
- total spent and order count
- monthly spend for the trailing 12 months
- a running per-customer total
- a top-100 ranking

All of it in seconds on an ordinary laptop. A bigger server has been priced. Agreed definitions: completed orders only, `orders.total_amount` is the truth, GMT, and the trailing 12 *complete* months before the report date.

## Diagnosis: why it is slow

The usual first version computes each column with a **correlated subquery**: "for this customer, for this month, go and sum their orders". The output is 40,420 customers × 12 months = 485,040 rows, with 4 subqueries each, which is about **1.9 million** separate searches of the orders table. With no index on `orders.customer_id` (the schema has only primary keys), each search reads all 159,384 orders. On top of that, the messy statuses force `lower(trim(status))` on every row, every time. The work grows with *customers × months × orders*. Faster hardware divides that by a small constant, so the report stays slow.

## Decision

1. **Rewrite as a single pass** (`monday_report`):
    - CTE `lifetime`: `GROUP BY customer_id` once, giving total and count.
    - CTE `monthly`: `GROUP BY customer_id, month` once.
    - `generate_series` builds the 12 month buckets, so months with no spend still appear as 0.
    - `CROSS JOIN customers × months`, then `LEFT JOIN` the aggregates.
    - Window functions: `SUM(month_spend) OVER (PARTITION BY customer ORDER BY month)` for the running total, and `RANK() OVER (ORDER BY total_spent DESC)` for the ranking, computed over one row per customer.
2. **Fix statuses once** (ADR-003), so the report filters on `status = 'completed'` and needs no string functions.
3. **Index for the query:** a partial covering index `orders (customer_id, order_date) INCLUDE (total_amount) WHERE status = 'completed'`. It holds only the rows the report reads, already in customer and date order.
4. **A separate `monday_top100()`** for the most common question. It aggregates once and returns 100 rows, without building the full 485k-row grid.

## Evidence (same machine, `EXPLAIN ANALYZE`)

| Version | Time |
|---|---|
| **Before:** naive correlated subqueries, raw schema (primary keys only) | **Did not finish: cancelled at the 15-minute limit.** A 10-customer sample took 2.8 s, which extrapolates to **about 3 hours** for 40,420 customers |
| Naive query + an index on `orders(customer_id)` ("just add an index") | 10.4 s |
| Rewritten single-pass query, raw schema, **no new indexes**, statuses cleaned inline | **1.3 s** |
| **After:** `monday_report()` on the cleaned schema with indexes (full 485,040 rows, plus duplicate-email flag) | **1.35 to 1.50 s** (3 runs) |
| `monday_report()` with the report indexes dropped | about 1.7 s (measured while other load was running) |
| **After:** `monday_top100()` | **94 to 105 ms** (3 runs); about 0.24 s without the indexes |

**Reading:** going from about 3 hours to about 1.4 s is a speed-up of several thousand times, and almost all of it comes from the **query shape**. The rewrite on the untouched raw schema already takes 1.3 s. "Just add an index" helps (3 hours down to 10 s), but it is still the wrong shape. On the full report, the final version is no faster than the bare rewrite, because it does extra work (flagging duplicate emails, returning names and emails) and reads most completed orders anyway, so the index can't skip much. The index pays off on selective questions: the top-100 runs about 2.5× faster with it. That is the honest picture: the index is not the hero, the rewrite is.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| **Bigger server** (already priced) | It doesn't change the 1.9 million searches, so it is a monthly bill for a constant-factor gain. |
| **Materialized view refreshed nightly** | It would make reads instant, but the live query already takes 1.5 s, and a cached copy goes stale and needs a refresh job. Keep it in reserve: if volume grows 10× (the real 4,000 orders a day), `CREATE MATERIALIZED VIEW ... AS SELECT * FROM monday_report(...)` plus a refresh each Monday at 06:00 is a one-line change. |
| **Summary table maintained by triggers on every order** | Adds write cost to checkout, exactly where flash-sale contention hurts, to save about 1.5 s once a week. Wrong trade. |
| **Indexes only, keep the correlated query** | An index on `orders(customer_id)` would turn each search from a full scan into a lookup, but it is still 1.9 million lookups. That is better, but the wrong shape. |
| `ROW_NUMBER()` for the ranking | It would break ties arbitrarily, so two customers with equal spend get different ranks. `RANK()` is fairer, and a tie at #100 may return 101 rows (documented). |

## Consequences

- The report is a function with a date parameter, `monday_report(date '2026-11-30')`, so last week's report can be re-run exactly.
- Customers sharing an email are flagged (`shares_email_with`) rather than silently merged.
- **Cost if wrong:** at 12× the volume (4,000 orders a day), the single pass scales roughly linearly, to an estimated 10 to 20 s. That is still within "seconds", and the materialized-view fallback above is ready.
