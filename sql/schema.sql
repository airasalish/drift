-- Drift: relational schema (PostgreSQL)
--
-- This is the DDL SQLAlchemy emits for backend/app/models.py on the
-- PostgreSQL dialect, annotated by hand. In the app it is created by
-- Base.metadata.create_all(); this file is the same schema as plain SQL.
--
-- Design in one paragraph: users own watchlists, watchlists own items.
-- Market data is NOT stored per user: symbol_quotes is one shared row per
-- symbol, written only by the background poller and read by every user who
-- watches that symbol (so 1,000 users watching AAPL cost one fetch, not
-- 1,000). "What changed since you last looked" is a join between a user's
-- own baseline (watchlist_items.price_at_last_view) and the shared quote.

-- Accounts. password_hash is NULL for the one seeded demo account (no-password login).
CREATE TABLE users (
    id            SERIAL PRIMARY KEY,
    name          VARCHAR NOT NULL UNIQUE,
    password_hash VARCHAR,
    sensitivity   VARCHAR NOT NULL            -- 'conservative' | 'balanced' | 'aggressive'
);

-- Opaque bearer tokens. A row per login; deleting the row revokes the session.
CREATE TABLE sessions (
    token      VARCHAR PRIMARY KEY,
    user_id    INTEGER NOT NULL REFERENCES users (id),
    created_at TIMESTAMP WITHOUT TIME ZONE NOT NULL
);

CREATE TABLE watchlists (
    id         SERIAL PRIMARY KEY,
    user_id    INTEGER NOT NULL REFERENCES users (id),
    name       VARCHAR NOT NULL,
    created_at TIMESTAMP WITHOUT TIME ZONE NOT NULL
);

-- One symbol on one watchlist. price_at_last_view / last_viewed_at are the
-- user's personal baseline; they move ONLY when the user marks the symbol
-- seen, never on a background poll, so the diff always reflects a real visit.
CREATE TABLE watchlist_items (
    id                       SERIAL PRIMARY KEY,
    watchlist_id             INTEGER NOT NULL REFERENCES watchlists (id),
    symbol                   VARCHAR NOT NULL,
    note                     VARCHAR,
    company_name             VARCHAR,
    company_website          VARCHAR,
    added_at                 TIMESTAMP WITHOUT TIME ZONE NOT NULL,
    added_price              FLOAT,
    last_viewed_at           TIMESTAMP WITHOUT TIME ZONE,
    price_at_last_view       FLOAT,
    fired_rules_at_last_view VARCHAR,         -- JSON array of rule keys already true at last view
    CONSTRAINT uq_watchlist_symbol UNIQUE (watchlist_id, symbol)   -- a symbol can't be added twice
);
CREATE INDEX ix_watchlist_items_symbol ON watchlist_items (symbol); -- poller groups by symbol

-- Append-only log: one row per "mark as seen". Denormalised on purpose
-- (symbol/company_name copied, no FK to watchlist_items) so removing a
-- symbol later does not erase the user's history.
CREATE TABLE seen_events (
    id            SERIAL PRIMARY KEY,
    user_id       INTEGER NOT NULL REFERENCES users (id),
    symbol        VARCHAR NOT NULL,
    company_name  VARCHAR,
    seen_at       TIMESTAMP WITHOUT TIME ZONE NOT NULL,
    price_at_seen FLOAT
);
CREATE INDEX ix_seen_events_user_id ON seen_events (user_id);
CREATE INDEX ix_seen_events_seen_at ON seen_events (seen_at);

-- Shared market-data cache: ONE row per symbol, written by the poller only.
-- fetch_ok = FALSE means the last fetch failed: the last-known price is kept
-- but flagged stale instead of being shown as if it were current.
CREATE TABLE symbol_quotes (
    symbol                 VARCHAR PRIMARY KEY,
    currency               VARCHAR,
    price                  FLOAT,
    prev_close             FLOAT,
    volume                 FLOAT,
    avg_volume_20d         FLOAT,
    avg_daily_move_pct_20d FLOAT,              -- fraction, 0.02 == 2%
    week52_high            FLOAT,
    week52_low             FLOAT,
    fetched_at             TIMESTAMP WITHOUT TIME ZONE,
    fetch_ok               BOOLEAN NOT NULL,
    watch_count            INTEGER NOT NULL,   -- how many items watch it (ready for popularity-weighted polling)
    spark_closes_json      VARCHAR,
    similar_moves_json     VARCHAR
);

-- Hand-checked sector tags, used for "related stocks" (same sector only, not correlation).
CREATE TABLE symbol_sectors (
    symbol VARCHAR PRIMARY KEY,
    sector VARCHAR NOT NULL
);
