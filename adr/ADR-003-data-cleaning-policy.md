# ADR-003: Data cleaning policy: quarantine, constrain, document

**Status:** Accepted · **Date:** 27 Nov 2026 · **Implements:** `sql/01_data_fixes.sql`, `sql/02_constraints_and_indexes.sql` · **Evidence:** `01_data_diagnosis.md`

## Context

The extract has never been audited. The diagnosis found 14 problems that threaten the numbers, plus hygiene issues and several things that only *look* wrong. We need clean enough data to add foreign keys and checks, without destroying evidence or "fixing" what isn't broken. Nana's team lives with the result after we leave.

## Decision

Every finding gets exactly one of four treatments:

| Treatment | When | Applied to |
|---|---|---|
| **Normalise in place** (keep original) | The value is right but written inconsistently | Order status → 5 canonical values. The original is kept in `orders.status_raw`. |
| **Quarantine** (move to the `quarantine` schema with a reason; never delete) | The row cannot be attributed or is a provable duplicate | 692 orphan lines; 210 orders from missing customers (and their 471 lines); 575 exact duplicate lines; 120 movements for missing products |
| **Correct through the ledger** | Stock is physically impossible | 14 negative stock levels reset to 0 by `correction` movements with a note, so the ledger explains the jump |
| **Document and surface, don't change** | We cannot know the right answer, or it is a business decision | Total vs lines (total wins, as agreed); duplicate customer accounts (flagged in the report); 144 stock-drift products (`stock_drift` view); future-dated orders (filtered by an as-of date); missing unit prices |

Then the rules are enforced so the problems can't come back: `NOT NULL`, `CHECK` (status list, movement reasons and their sign, non-negative stock and price), **foreign keys** on every reference, and identity columns for new ids.

Decisions on the open points:
- Timestamps are GMT.
- Revenue means completed orders only.
- `orders.total_amount` is the truth for spend.
- Category cycle 9001↔9002 broken by making 'Promotions' the root. 'Clearance' (parent 8999 missing) is made a root.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| Delete bad rows | Irreversible, and an auditor can't see what was removed. Quarantine costs only disk space. |
| Leave the data dirty and clean it inside every report | Every future query must repeat the same CASE logic, and one that forgets is 80% wrong (the status finding). Fix it once, then constrain. |
| Merge duplicate customers by email | Merging people is irreversible and needs business rules (which phone or city wins?). We flag them instead, and it is a recommendation for Nana. |
| Recompute `total_amount` from lines | The lines are the less reliable side (duplicates, missing prices), and the total is what the customer paid. |
| Overwrite `stock_quantity` with the ledger sum | Neither side is provably right without a physical count. It would hide the drift. |
| Use `NOT VALID` foreign keys and leave orphans in place | Keeps bad rows inside reports. Quarantine gives fully validated keys. |

## Consequences

- All foreign keys are fully validated. Future bad references are refused at write time.
- About 2.0 k rows sit in `quarantine`. Nana's team can review them and restore any row that turns out to be valid (for example, if the 999xxx customers are real accounts in another system).
- **Cost if wrong:** if quarantined orders were real sales, about GHS 0.67 M (orders) and 0.83 M (orphan lines) is missing from reports until restored. That is visible and reversible, which is why we quarantined instead of deleting.
