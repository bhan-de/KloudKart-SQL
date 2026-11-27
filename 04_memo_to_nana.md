# Memo

**To:** Nana Adjei, Operations · **Date:** 27 November 2026 · **Re:** Overselling, the Monday report, low stock, and what we found in your data

**In short:** the two oversells can't happen again, and we've tested that at flash-sale volume. Adwoa's report now runs in under two seconds instead of 40 minutes. You have a live low-stock view by category and a full trail of stock movements. Everything runs on your existing server at no extra cost. Two things need your decision: a stock count on 144 products, and what to do about duplicate customer accounts.

## What we built

1. **No more overselling.** When two customers want the last unit, the system now lets exactly one have it. The other is told "out of stock" straight away. We simulated 400 customers rushing for 50 units, five times over. Exactly 50 were sold every time, with no errors. We also tested the "triggers" idea you were given. On its own it would have shown 350 of those customers an error page instead of a clear message.
2. **A Monday report in seconds.** For every customer it shows total spent, number of orders, spend in each of the last 12 months, a running total, and a top-100 ranking. A separate top-100 list returns in a tenth of a second. The old report was slow because of how it was written, not because the server is too small. **You don't need the bigger server.**
3. **Low stock at a glance.** One view shows how many products in each category, and in everything underneath it, have 10 units or fewer, plus which ones. It updates instantly and copes with however many subcategory levels marketing adds.
4. **A stock trail an auditor can follow.** Every sale now records which order it came from. Any product's history can be read line by line, with its running stock level.
5. **Extra: a stock-drift alarm.** A daily list of products where the stock figure doesn't match the record of movements, sorted by value. This is the reason your counts can't be trusted (see below).

## What we found in your data (full list in the diagnosis)

- **The overselling had already left marks:** 14 products showed less than zero stock. We reset them to zero, with a note in the trail.
- **Your order statuses were written 15 different ways** ("Completed", "COMPLETED", "complete", and one with an invisible space). A report filtering on just "completed" would have shown only a fifth of your real revenue. This is now fixed and locked down.
- **144 products' stock figures don't match their movement history.** That is 2,553 units, worth about GHS 3.9 million at list price. Some corrections were noted as "recount, not applied".
- **533 customers have two accounts** under the same email, so their spending is split and they may get marketing twice.
- **About 2,000 records couldn't be linked** to a real customer, order or product, for example orders from customer numbers that don't exist, and duplicated order lines. We set them aside, not deleted, so your team can review them.

## What we recommend next

1. **Count the 144 drifting products** (the drift list puts the most valuable first), then correct them through the system so the trail stays complete.
2. **Decide whether to merge duplicate customer accounts.** We flagged them but didn't merge them, because that is a business call.
3. **Before the first flash sale, add a free connection manager (PgBouncer) on the same server.** At 400 simultaneous shoppers, the number of connections is the next limit, not stock.
4. **Make cancellations return stock through the system,** and record discounts on order lines so totals and items agree.

## What we can't personally stand behind

- **Which stock figure is right** for the 144 drifting products. Only a physical count can tell.
- **The 210 orders from unknown customer numbers** (GHS 0.67 M). They may be test accounts or a gap in another system. They are set aside until someone confirms.
- **1,935 orders whose total differs from their items.** We used the total charged, as agreed. If discounts were applied wrongly, some customers' spend is off.
- **Your real-world volume.** We tested on the extract (about 330 orders a day) plus a simulated flash sale. Your live 4,000 a day should be fine on this design, but we haven't run it against your production server.
