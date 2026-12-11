-- Drift: the queries behind the product, as plain SQL.
--
-- The app issues most of these through SQLAlchemy (see the "app code" note
-- on each); the rule-engine query (Q3/Q4) is a SQL re-expression of
-- backend/app/services/change_detection.py, checked against that Python for
-- equality by sql/verify_sql.py. Placeholders are :named parameters.
-- Written to run on PostgreSQL and SQLite (verify_sql.py runs them on SQLite).

-- name: Q1_watchlists_with_item_counts
-- app code: routers/watchlist.py (list watchlists). OUTER JOIN so an empty
-- watchlist still appears with a count of 0.
SELECT w.id, w.name, w.created_at, COUNT(wi.id) AS item_count
FROM watchlists w
LEFT JOIN watchlist_items wi ON wi.watchlist_id = w.id
WHERE w.user_id = :user_id
GROUP BY w.id, w.name, w.created_at
ORDER BY w.created_at;

-- name: Q2_poller_symbols_and_watch_counts
-- app code: services/poller.py. Only symbols somebody actually watches are
-- fetched, once each, no matter how many users watch them.
SELECT symbol, COUNT(id) AS watch_count
FROM watchlist_items
GROUP BY symbol
ORDER BY symbol;

-- name: Q3_attention_feed
-- "What changed since you last looked": the rule engine as SQL.
--   price_move  (since last view, else intraday-from-prev-close fallback)
--   unusual_volume, week52_high / week52_low (exact hit or within 3%)
-- Weights match the Python: move 2.0 (intraday 1.6), volume 1.0, 52w exact 1.5, 52w near 0.9.
-- Threshold = max(1%, 1.5 x sensitivity x symbol's own 20-day average move).
-- :sens_mult is 1.4 / 1.0 / 0.7 for conservative / balanced / aggressive.
-- :stale_cutoff is "now minus 3 poll intervals", computed by the caller.
-- (The app also suppresses volume/52w rules already true at last view via
--  fired_rules_at_last_view; that JSON bookkeeping is left out of this query.)
WITH base AS (
    SELECT wi.id AS item_id, wi.symbol, wi.price_at_last_view AS pv,
           q.price, q.prev_close, q.volume, q.avg_volume_20d,
           COALESCE(q.avg_daily_move_pct_20d, 0) AS avg_move,
           q.week52_high AS hi, q.week52_low AS lo, q.fetched_at, q.fetch_ok
    FROM watchlist_items wi
    JOIN symbol_quotes q ON q.symbol = wi.symbol
    WHERE wi.watchlist_id = :watchlist_id AND q.price IS NOT NULL
),
thr AS (
    SELECT base.*,
           CASE WHEN 1.5 * :sens_mult * avg_move > 0.01
                THEN 1.5 * :sens_mult * avg_move ELSE 0.01 END AS move_thr
    FROM base
),
calc AS (
    SELECT thr.*,
           CASE WHEN pv IS NOT NULL AND pv > 0 THEN (price - pv) / pv END AS pct_since_view,
           CASE WHEN (pv IS NULL OR pv <= 0) AND prev_close > 0
                THEN (price - prev_close) / prev_close END AS pct_today,
           CASE WHEN avg_volume_20d > 0 THEN volume / avg_volume_20d END AS vol_ratio
    FROM thr
),
flags AS (
    SELECT calc.*,
           CASE WHEN ABS(pct_since_view) >= move_thr THEN 1 ELSE 0 END AS f_move,
           CASE WHEN ABS(pct_today) >= (CASE WHEN move_thr > 0.02 THEN move_thr ELSE 0.02 END)
                THEN 1 ELSE 0 END AS f_intraday,
           CASE WHEN vol_ratio >= 2.0 THEN 1 ELSE 0 END AS f_volume,
           CASE WHEN hi IS NOT NULL AND price >= hi THEN 1 ELSE 0 END AS f_hi_exact,
           CASE WHEN hi IS NOT NULL AND price < hi AND price >= hi * 0.97 THEN 1 ELSE 0 END AS f_hi_near,
           CASE WHEN lo IS NOT NULL AND price <= lo THEN 1 ELSE 0 END AS f_lo_exact,
           CASE WHEN lo IS NOT NULL AND price > lo AND price <= lo * 1.03 THEN 1 ELSE 0 END AS f_lo_near
    FROM calc
)
SELECT symbol,
       f_move, f_intraday, f_volume, f_hi_exact, f_hi_near, f_lo_exact, f_lo_near,
       2.0 * f_move + 1.6 * f_intraday + 1.0 * f_volume
         + 1.5 * (f_hi_exact + f_lo_exact) + 0.9 * (f_hi_near + f_lo_near) AS score,
       CASE WHEN fetch_ok = FALSE OR fetched_at IS NULL OR fetched_at < :stale_cutoff
            THEN 1 ELSE 0 END AS is_stale
FROM flags
WHERE f_move + f_intraday + f_volume + f_hi_exact + f_hi_near + f_lo_exact + f_lo_near > 0
ORDER BY score DESC, symbol;

-- name: Q4_portfolio_rule
-- Portfolio rule: 3+ symbols on the watchlist moved >= 2% TODAY in the same
-- direction. Grouped aggregate + HAVING. 'up' wins if both directions
-- qualify, same as the Python (ORDER BY direction DESC, LIMIT 1).
SELECT CASE WHEN q.price > q.prev_close THEN 'up' ELSE 'down' END AS direction,
       COUNT(*) AS symbols_moved,
       AVG((q.price - q.prev_close) / q.prev_close) AS avg_move
FROM watchlist_items wi
JOIN symbol_quotes q ON q.symbol = wi.symbol
WHERE wi.watchlist_id = :watchlist_id
  AND q.price IS NOT NULL AND q.prev_close > 0
  AND ABS((q.price - q.prev_close) / q.prev_close) >= 0.02
GROUP BY CASE WHEN q.price > q.prev_close THEN 'up' ELSE 'down' END
HAVING COUNT(*) >= 3
ORDER BY direction DESC
LIMIT 1;

-- name: Q5_history_timeline
-- app code: SeenEvent query ordered by seen_at DESC LIMIT 30. Extended here
-- with a LEFT JOIN to the live quote to show "moved since you saw it".
SELECT e.symbol, e.company_name, e.seen_at, e.price_at_seen,
       q.price AS price_now,
       (q.price - e.price_at_seen) / e.price_at_seen AS change_since_seen
FROM seen_events e
LEFT JOIN symbol_quotes q ON q.symbol = e.symbol
WHERE e.user_id = :user_id
ORDER BY e.seen_at DESC
LIMIT 30;

-- name: Q6_related_stocks_same_sector
-- Self-join on symbol_sectors: other symbols tagged with the same sector.
SELECT s2.symbol
FROM symbol_sectors s1
JOIN symbol_sectors s2 ON s2.sector = s1.sector AND s2.symbol <> s1.symbol
WHERE s1.symbol = :symbol
ORDER BY s2.symbol;

-- name: Q7_stale_quote_audit
-- Which cached quotes are stale right now, and how many watchlist items
-- are affected. Stale = last fetch failed, never fetched, or older than the cutoff.
SELECT q.symbol, q.price AS last_known_price, q.fetched_at,
       COUNT(wi.id) AS items_affected
FROM symbol_quotes q
LEFT JOIN watchlist_items wi ON wi.symbol = q.symbol
WHERE q.fetch_ok = FALSE OR q.fetched_at IS NULL OR q.fetched_at < :stale_cutoff
GROUP BY q.symbol, q.price, q.fetched_at
ORDER BY items_affected DESC, q.symbol;

-- name: Q8_poller_record_failure
-- Failed fetch: ONLY the flag changes. price stays at its last-known value,
-- so the UI can show it marked stale instead of blanking it or lying.
UPDATE symbol_quotes SET fetch_ok = FALSE WHERE symbol = :symbol;

-- name: Q9_add_symbol_idempotent
-- UNIQUE (watchlist_id, symbol) makes double-adds impossible at the database
-- level, not just in application code.
INSERT INTO watchlist_items (watchlist_id, symbol, company_name, added_at, added_price)
VALUES (:watchlist_id, :symbol, :company_name, :now, :price)
ON CONFLICT (watchlist_id, symbol) DO NOTHING;

-- name: Q10_mark_seen_baseline
-- Moves the user's baseline to the current shared quote. Run together with
-- Q10b in ONE transaction so the baseline and the history row cannot disagree.
UPDATE watchlist_items
SET last_viewed_at = :now,
    price_at_last_view = (SELECT price FROM symbol_quotes WHERE symbol = watchlist_items.symbol)
WHERE id = :item_id;

-- name: Q10b_mark_seen_history_row
INSERT INTO seen_events (user_id, symbol, company_name, seen_at, price_at_seen)
SELECT :user_id, wi.symbol, wi.company_name, :now, q.price
FROM watchlist_items wi
LEFT JOIN symbol_quotes q ON q.symbol = wi.symbol
WHERE wi.id = :item_id;
