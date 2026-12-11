# Drift — SQL solution

Drift is an explainable stock watchlist: it shows what changed **since the
user's last visit**, using transparent rules instead of an opaque model. This
folder is the relational/SQL side of it: the schema, the queries, and a
script that proves they behave like the application.

| File | What it is |
|---|---|
| [`schema.sql`](schema.sql) | PostgreSQL DDL for the 7 tables, keys, constraints, indexes, annotated |
| [`queries.sql`](queries.sql) | 11 queries incl. the five-rule engine written in SQL |
| [`seed_demo.sql`](seed_demo.sql) | Small dataset where each symbol is built to fire (or not fire) one rule |
| [`verify_sql.py`](verify_sql.py) | Loads all of the above and runs 47 checks |

Run it: `cd backend && .venv/Scripts/python.exe ../sql/verify_sql.py` → `ALL CHECKS PASSED`.

## Data model

```
users 1──* watchlists 1──* watchlist_items *──1 symbol_quotes (shared, 1 row per symbol)
users 1──* sessions
users 1──* seen_events          (append-only history, denormalised)
symbol_sectors                  (symbol → sector tag, for "related stocks")
```

Key design decisions:

- **Market data is shared, not per-user.** `symbol_quotes` has one row per
  symbol, written only by a background poller (`SELECT symbol, COUNT(*) …
  GROUP BY symbol` decides what to fetch). Many users watching one stock cost
  one fetch.
- **The user's baseline lives on the item.** `watchlist_items.price_at_last_view`
  is the anchor for "what changed". It moves only when the user explicitly
  marks the symbol seen — never on a poll — so the diff always reflects a real
  visit.
- **Integrity in the database, not just the app.** `UNIQUE (watchlist_id,
  symbol)` makes duplicate adds impossible; foreign keys tie everything to a
  user; `Q9` uses `ON CONFLICT DO NOTHING` so adds are idempotent.
- **History survives deletes.** `seen_events` copies `symbol`/`company_name`
  instead of foreign-keying the item, so removing a stock doesn't erase the
  record of when you looked at it.
- **"Mark as seen" is atomic.** `Q10` updates the baseline and appends the
  history row in one transaction so they can't disagree.

## Stale data instead of wrong numbers

When a market-data fetch fails, the poller changes **only** `fetch_ok`
(`Q8`). The last-known price stays in place and is returned flagged
`is_stale`, so the UI shows "old price, marked stale" rather than blanking it
or presenting it as current. A quote is stale if `fetch_ok = FALSE`, it was
never fetched, or it's older than 3 poll intervals (`Q3` / `Q7`). `Q7` audits
which quotes are stale and how many watchlist items they affect.

## The five rules, in SQL (`Q3`, `Q4`)

| Rule | Condition (balanced sensitivity) | Weight |
|---|---|---|
| Price move since last view | `|Δ| ≥ max(1%, 1.5 × the stock's own 20-day avg move)` | 2.0 |
| Intraday fallback (no baseline yet) | `|day Δ| ≥ max(2%, same threshold)` | 1.6 |
| Unusual volume | volume ≥ 2× its 20-day average | 1.0 |
| 52-week high / low | exact hit, or within 3% | 1.5 / 0.9 |
| Portfolio move (`Q4`) | 3+ symbols moved ≥ 2% the same direction today | 1.0 |

`Q3` is a chain of CTEs (`base → thr → calc → flags`) that joins each item to
its shared quote and computes one 0/1 flag per rule, then a weighted score.
Sensitivity (conservative 1.4 / balanced 1.0 / aggressive 0.7) is a bind
parameter.

## How it was checked

`verify_sql.py` runs the SQL against the seed data and also runs the **real
Python rule engine** (`backend/app/services/change_detection.py`) on the same
rows. For every symbol, at all three sensitivity levels, the SQL score equals
the Python score. It also checks the outer join keeps empty watchlists, that a
failed fetch marks a quote stale without wiping its price, that duplicate adds
are rejected, and that after "mark seen" a symbol drops out of the feed.

## Honest scope notes

- **The app talks to the database through SQLAlchemy (ORM)**, not hand-written
  SQL strings. Raw SQL in the app is limited to a column-migration helper. The
  queries here are the SQL those ORM calls correspond to; `Q3`/`Q4` are a SQL
  re-expression of the Python rule engine (which stays the source of truth),
  proven equal by the script.
- **Verified on SQLite, designed for PostgreSQL.** The deployed app runs on
  PostgreSQL (Render). `verify_sql.py` runs on SQLite because no Postgres
  instance was available; the only translation is `SERIAL → INTEGER`. The
  queries use only portable SQL (CTEs, joins, `GROUP BY/HAVING`, `CASE`,
  `ON CONFLICT`), but they have not been executed against a live Postgres here.
- **`Q3` omits one piece of app behaviour:** the app also suppresses volume /
  52-week rules that were already true when you last marked the symbol seen
  (stored as JSON in `fired_rules_at_last_view`).
- **Proposed, not in the app:** a composite index
  `seen_events (user_id, seen_at DESC)`. The history query currently filters on
  `user_id` and then sorts; the script's `EXPLAIN QUERY PLAN` shows it removes
  the temp-sort step (`USE TEMP B-TREE FOR ORDER BY`). Not applied to the
  models, because the table is small today.
