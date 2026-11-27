# Improvement beyond the brief: a stock-drift alarm

**Implements:** `sql/05_improvement_stock_drift.sql` (views `stock_drift`, `stock_drift_summary`)

## The problem it solves

Nana says his stock counts "no longer match reality closely enough to trust". The brief asks us to *stop new overselling*, but it doesn't say how to find the stock that is *already wrong*. Oversell protection is only as good as the number it protects. If `stock_quantity` says 5 and the shelf holds 0, `place_order()` will correctly sell 5 units that don't exist.

The inventory log is a complete ledger. For **3,879 of 4,023 products**, adding up every movement since the first restock gives exactly `stock_quantity`. For the other **144 products** it doesn't. **2,553 units** (about **GHS 3.9 M at list price**) changed without a matching movement. The correction notes explain why: 40 say *"recount, not applied"*, and others say *"see WhatsApp msg"*, *"POS mismatch"* or *"??"*.

## What it does

```sql
SELECT * FROM stock_drift ORDER BY drift_value DESC;   -- which shelves to count first
SELECT * FROM stock_drift_summary;                     -- one health number
```

Each row shows the product, what the counter says, what the ledger says, the gap in units and in cedis, the last movement, and any correction notes. It is sorted by value, so the warehouse counts the most expensive discrepancies first.

## Why it is worth it to Nana and Adwoa

- **Nana** gets a prioritised count list instead of a store-wide stocktake. Fix 144 products, not 4,023.
- **It becomes an ongoing alarm.** Now that every sale through `place_order()` writes a movement, a healthy database shows **zero** drift. Any new row means stock moved without a record: a bug, a manual edit, or theft. That is a daily check that costs one query.
- **Adwoa** can trust the low-stock rollup once drift is cleared, because the rollup reads the same counter.
- **Auditors** get a direct test of the trail's completeness, which is the requirement Nana asked for.

## Why we didn't just fix the numbers

We can't know which side is right without a physical count. The ledger may be missing a delivery, or the counter may have been edited by hand. Overwriting either would hide the evidence. The view surfaces it, and the count decides.

**Cost:** about 20 lines of SQL, no new tables, no new infrastructure, under 100 ms to run.
