-- Small, deliberate dataset: every symbol exists to trigger (or deliberately
-- NOT trigger) one rule, so the query results can be checked by eye.
-- Percentages are fractions (0.02 == 2%). "Now" for the staleness demo is
-- 2026-09-07 12:00:00 and the stale cutoff is 3 poll intervals (180s) earlier.

INSERT INTO users (id, name, password_hash, sensitivity) VALUES (1, 'demo', NULL, 'balanced');

INSERT INTO watchlists (id, user_id, name, created_at) VALUES
  (1, 1, 'My Watchlist', '2026-09-01 09:00:00'),
  (2, 1, 'Empty list',   '2026-09-02 09:00:00');

-- symbol, last-view baseline price (NULL => never viewed)
INSERT INTO watchlist_items
  (id, watchlist_id, symbol, company_name, added_at, added_price, last_viewed_at, price_at_last_view) VALUES
  (1, 1, 'AAA', 'Alpha Corp',   '2026-09-01 09:00:00', 100, '2026-09-05 10:00:00', 100),  -- up 8% since you looked
  (2, 1, 'BBB', 'Beta Inc',     '2026-09-06 09:00:00', 100, NULL,                  NULL), -- new: no baseline, intraday fallback
  (3, 1, 'CCC', 'Gamma Ltd',    '2026-09-01 09:00:00', 50,  '2026-09-05 10:00:00', 50),   -- volume spike only
  (4, 1, 'DDD', 'Delta Co',     '2026-09-01 09:00:00', 200, '2026-09-05 10:00:00', 200),  -- exactly at 52w high
  (5, 1, 'EEE', 'Epsilon plc',  '2026-09-01 09:00:00', 51,  '2026-09-05 10:00:00', 51),   -- within 3% of 52w low
  (6, 1, 'FFF', 'Zeta SA',      '2026-09-01 09:00:00', 30,  '2026-09-05 10:00:00', 30),   -- quiet, but its fetch FAILED
  (7, 1, 'GGG', 'Eta AG',       '2026-09-01 09:00:00', 40,  '2026-09-05 10:00:00', 40);   -- quiet, up 2.5% today (portfolio rule)

INSERT INTO symbol_quotes
  (symbol, currency, price, prev_close, volume, avg_volume_20d, avg_daily_move_pct_20d,
   week52_high, week52_low, fetched_at, fetch_ok, watch_count) VALUES
  ('AAA','USD',108.0,105.0, 1000000,1000000,0.02, 150,  60, '2026-09-07 11:59:30', TRUE, 1),
  ('BBB','USD',103.5,100.0, 1000000,1000000,0.01, 150,  60, '2026-09-07 11:59:30', TRUE, 1),
  ('CCC','USD', 50.5, 50.0, 2500000,1000000,0.02,  90,  20, '2026-09-07 11:59:30', TRUE, 1),
  ('DDD','USD',200.0,199.0, 1000000,1000000,0.02, 200,  90, '2026-09-07 11:59:30', TRUE, 1),
  ('EEE','USD', 51.0, 51.0, 1000000,1000000,0.02, 120,  50, '2026-09-07 11:59:30', TRUE, 1),
  -- FFF: last good fetch was long ago and the latest attempt failed.
  -- The last-known price is KEPT (not nulled) but flagged stale.
  ('FFF','USD', 30.0, 30.0, 1000000,1000000,0.02,  60,  10, '2026-09-07 09:00:00', FALSE, 1),
  ('GGG','USD', 41.0, 40.0, 1000000,1000000,0.02,  80,  20, '2026-09-07 11:59:30', TRUE, 1);

INSERT INTO symbol_sectors (symbol, sector) VALUES
  ('AAA','tech'), ('BBB','tech'), ('CCC','tech'), ('DDD','auto-ev'), ('EEE','auto-ev');

INSERT INTO seen_events (id, user_id, symbol, company_name, seen_at, price_at_seen) VALUES
  (1, 1, 'AAA', 'Alpha Corp', '2026-09-05 10:00:00', 100),
  (2, 1, 'CCC', 'Gamma Ltd',  '2026-09-05 10:00:00', 50),
  (3, 1, 'AAA', 'Alpha Corp', '2026-09-03 10:00:00', 95);
