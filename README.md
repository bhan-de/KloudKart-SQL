# Kloud Kart: stop overselling, speed up the Monday report

Plain PostgreSQL only: no new infrastructure and no new monthly bill. Everything below runs top to bottom against a fresh load of the supplied bundle.

## Results at a glance

| Nana's criterion | Result | Where |
|---|---|---|
| No overselling | `race_test.py` passes **unmodified, 5 of 5 runs**. Flash sale: 400 buyers, 50 units → exactly 50 sold, 350 clean "out of stock", 0 errors, about 1.4 s | `sql/03_place_order.sql`, ADR-001 |
| Fast Monday report | Naive version **did not finish in 15 min** (extrapolated about 3 h) → about **1.4 s** for the full report (40,420 customers × 12 months = 485,040 rows); top-100 in about **0.1 s** | `sql/04_reports.sql`, ADR-002 |
| Low-stock rollup through the category tree | About **5 ms**, any depth, protected against category loops | `sql/04_reports.sql`, ADR-004 |
| Audit trail | Every sale writes an `inventory_log` row linked to its `order_id`. `stock_audit_trail` shows a running balance per product | `sql/02_…`, `sql/03_…`, `sql/04_…` |
| Improvement beyond the brief | `stock_drift` alarm: 144 products, 2,553 units (about GHS 3.9 M) where stock ≠ ledger | `sql/05_…`, `05_improvement_stock_drift.md` |

Timings: PostgreSQL 16, 4-core cloud container, `EXPLAIN ANALYZE`.

## Folder

| Path | Deliverable |
|---|---|
| `01_data_diagnosis.md` | 1. Data diagnosis: every problem, how detected, cost, ranked by danger |
| `sql/` | 2. Working SQL solution (run order below) |
| `03_key_decisions.md` | 3. Key decisions: overselling and the triggers question, report speed, assumptions |
| `04_memo_to_nana.md` | 4. One-page memo to Nana |
| `05_improvement_stock_drift.md` | 5. Improvement beyond the brief |
| `sql/93_data_quality_checks.sql` | Data-quality tests, before vs after (see Tests) |
| `sql/94_constraint_tests.sql` | Constraint tests: bad writes must be rejected |
| `sql/95_report_reconciliation.sql` | Reconciliation: fast reports vs plain queries |
| `adr/ADR-001…004` | Architecture decision records: overselling, report speed, cleaning policy, category rollup |

## How to run

This folder is self-contained: the supplied `schema.sql`, `load.sql`, `race_test.py` and `data/` are included unchanged. Run everything from this folder:

```bash
# 0. Allow enough connections for the 400-buyer flash-sale test (once, then restart)
psql "$DATABASE_URL" -c "ALTER SYSTEM SET max_connections = 500;"     # Docker: docker restart <container>

# 1. Fresh load (as supplied)
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f schema.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f load.sql

# (optional) the "before" picture: run on the fresh load, BEFORE step 2
psql "$DATABASE_URL" -f sql/93_data_quality_checks.sql     # data-quality tests: shows the problems
psql "$DATABASE_URL" -f sql/90_baseline_naive_report.sql   # slow report timing

# 2. Build the solution
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f sql/00_run_all.sql

# 3. Prove it
python race_test.py                                       # concurrency test
psql "$DATABASE_URL" -f sql/93_data_quality_checks.sql     # data-quality tests: all required checks PASS
psql "$DATABASE_URL" -f sql/94_constraint_tests.sql        # bad writes are refused (rolled back, no changes)
psql "$DATABASE_URL" -f sql/95_report_reconciliation.sql   # fast reports = plain queries
psql "$DATABASE_URL" -f sql/92_timings_after.sql           # report timings
```

Docker (bundle folder mounted at `/work`):

```bash
docker exec -it -w /work <container> psql -U postgres -d kloudkart -v ON_ERROR_STOP=1 -f sql/00_run_all.sql
export DATABASE_URL=postgresql://postgres:<password>@localhost:5432/kloudkart
python race_test.py
```

## Tests

Four test files prove the solution, each answering a different question:

| Test | Question it answers | Result |
|---|---|---|
| `race_test.py` (supplied, unmodified) | Can two buyers take the same last unit? | PASS, 6 of 6 runs |
| `sql/93_data_quality_checks.sql` | Is the data clean now, compared with the original load? | 9 of 9 defects at 0, 5 of 5 rules present (table below) |
| `sql/94_constraint_tests.sql` | Will the database *refuse* bad data from now on? | 17 of 17 bad writes rejected with the right error, plus 1 positive control passed. All rolled back |
| `sql/95_report_reconciliation.sql` | Do the fast reports give the *same numbers* as plain, obviously-correct queries? | 9 of 9 checks match (`EXCEPT` both ways: lifetime totals, monthly spend, running totals, grand total, top-100, ranks, category rollup) |

Data-quality checks, original load vs after the build:

| # | Check | Original load | After build | Result |
|---|---|---|---|---|
| 1 | Order statuses outside the 5 canonical values | 116,394 | 0 | PASS |
| 2 | Extra spellings of status (beyond 5) | 10 | 0 | PASS |
| 3 | Order lines with no order | 692 | 0 | PASS |
| 4 | Orders with no customer | 210 | 0 | PASS |
| 5 | Movements for missing products | 120 | 0 | PASS |
| 6 | Products with negative stock | 14 | 0 | PASS |
| 7 | Categories in a parent loop | 2 | 0 | PASS |
| 8 | Categories with a missing parent | 1 | 0 | PASS |
| 9 | Exact duplicate order lines | 578 | 0 | PASS |
| 10 | Orders whose total differs from lines | 2,398 | 1,907 | INFO (documented: total is the truth) |
| 11 | Lines with NULL or 0 unit price | 300 | 299 | INFO (documented) |
| 12 | Customers sharing an email | 1,068 | 1,068 | INFO (flagged in the report, not merged) |
| 13 | Orders dated in the future | 15 | 15 | INFO (excluded by the report's as-of date) |
| 14 | Products where stock ≠ ledger | 144 | 144 | INFO (`stock_drift` view; needs a physical count) |
| 15 | Products with no category | 37 | 37 | INFO (shown as "(uncategorised)") |
| 16 | Foreign keys in place | 0 | 7 | PASS |
| 17 | `CHECK (stock_quantity >= 0)` | missing | present | PASS |
| 18 | `CHECK` on status values | missing | present | PASS |
| 19 | `place_order()` exists | missing | present | PASS |
| 20 | `inventory_log.order_id` link | missing | present | PASS |

Verdict after the build: **DATA QUALITY: ALL REQUIRED CHECKS PASS**. The INFO rows are findings we deliberately didn't change; each is explained in `01_data_diagnosis.md`.

## Using the results

```sql
SELECT * FROM monday_report(date '2026-11-30');           -- every customer x 12 months
SELECT * FROM monday_top100(date '2026-11-30');           -- the top 100
SELECT * FROM low_stock_rollup ORDER BY depth, low_stock DESC;
SELECT * FROM low_stock_products ORDER BY category;
SELECT * FROM stock_audit_trail WHERE product_id = 5005 ORDER BY created_at, log_id;
SELECT * FROM stock_drift ORDER BY drift_value DESC;      -- improvement
SELECT * FROM place_order(100001, 5001, 1);               -- place an order
```

## Schema changes (documented for Nana's team)

- `orders.status` is normalised to `pending | shipped | completed | cancelled | refunded`, with a CHECK. The original text is in `orders.status_raw`.
- New column `inventory_log.order_id`, a foreign key to `orders` (`ON DELETE SET NULL`).
- Identity defaults on `orders.order_id`, `order_items.order_item_id` and `inventory_log.log_id`.
- Foreign keys on every reference, plus NOT NULL and CHECK constraints (see `sql/02_…`).
- Indexes on the foreign keys, a partial covering index for the report, and a partial index for low stock.
- Schema `quarantine` holds every row moved out during cleaning, with the reason. Nothing was deleted.
- `max_connections` is raised to 500 (a server setting). A connection pooler is recommended for production.
