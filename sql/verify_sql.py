"""Runs sql/schema.sql + seed_demo.sql + queries.sql on an in-memory SQLite DB
and checks the results, including that the SQL rule engine (Q3/Q4) agrees
with the real Python rule engine (backend/app/services/change_detection.py).

    cd backend && .venv/Scripts/python.exe ../sql/verify_sql.py

Exits non-zero on any mismatch. The schema is written for PostgreSQL, so the
only translation applied for SQLite is SERIAL -> INTEGER and the timestamp
type name; every query runs unchanged.
"""

import re
import sqlite3
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "backend"))

from app.models import SymbolQuote  # noqa: E402
from app.services import change_detection  # noqa: E402

NOW = "2026-09-07 12:00:00"
STALE_CUTOFF = "2026-09-07 11:57:00"  # now - 3 poll intervals (3 x 60s)
failures: list[str] = []


def check(label: str, ok: bool, detail: str = "") -> None:
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + (f"  {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(label)


def load_queries() -> dict[str, str]:
    text = (HERE / "queries.sql").read_text(encoding="utf-8")
    parts = re.split(r"^-- name: (\w+)\n", text, flags=re.M)
    return {parts[i]: parts[i + 1].strip() for i in range(1, len(parts), 2)}


def main() -> int:
    db = sqlite3.connect(":memory:")
    db.row_factory = sqlite3.Row
    schema = (HERE / "schema.sql").read_text(encoding="utf-8")
    schema = schema.replace("SERIAL PRIMARY KEY", "INTEGER PRIMARY KEY")
    schema = schema.replace("TIMESTAMP WITHOUT TIME ZONE", "TIMESTAMP")
    db.executescript(schema)
    db.executescript((HERE / "seed_demo.sql").read_text(encoding="utf-8"))
    q = load_queries()

    def run(name: str, **params):
        return [dict(r) for r in db.execute(q[name], params).fetchall()]

    print("Q1 watchlists with item counts")
    rows = run("Q1_watchlists_with_item_counts", user_id=1)
    check("non-empty list has 7 items", rows[0]["item_count"] == 7)
    check("empty watchlist still listed with 0 (outer join)", rows[1]["item_count"] == 0)

    print("Q2 poller symbol counts")
    rows = run("Q2_poller_symbols_and_watch_counts")
    check("7 distinct symbols, one fetch each", len(rows) == 7 and all(r["watch_count"] == 1 for r in rows))

    print("Q3 attention feed (SQL) vs Python rule engine")
    sql_rows = {r["symbol"]: r for r in run(
        "Q3_attention_feed", watchlist_id=1, sens_mult=1.0, stale_cutoff=STALE_CUTOFF)}
    expected = {
        "AAA": {"f_move"}, "BBB": {"f_intraday"}, "CCC": {"f_volume"},
        "DDD": {"f_hi_exact"}, "EEE": {"f_lo_near"},
    }
    check("flags exactly the 5 symbols built to fire", set(sql_rows) == set(expected), str(sorted(sql_rows)))
    for sym, want in expected.items():
        got = {k for k, v in sql_rows[sym].items() if k.startswith("f_") and v}
        check(f"{sym} fires exactly {sorted(want)}", got == want, str(got))
    check("quiet-but-stale FFF is NOT in the feed", "FFF" not in sql_rows)
    check("ordered by score desc", [r["score"] for r in sql_rows.values()] == sorted(
        [r["score"] for r in sql_rows.values()], reverse=True))

    # parity: run the real Python engine on the same rows
    for item in db.execute(
            "SELECT wi.symbol, wi.price_at_last_view pv, q.* FROM watchlist_items wi "
            "JOIN symbol_quotes q ON q.symbol = wi.symbol"):
        quote = SymbolQuote(
            symbol=item["symbol"], price=item["price"], prev_close=item["prev_close"],
            volume=item["volume"], avg_volume_20d=item["avg_volume_20d"],
            avg_daily_move_pct_20d=item["avg_daily_move_pct_20d"],
            week52_high=item["week52_high"], week52_low=item["week52_low"])
        py = change_detection.evaluate(item["pv"], quote, sensitivity="balanced")
        sql_score = sql_rows[item["symbol"]]["score"] if item["symbol"] in sql_rows else 0.0
        check(f"{item['symbol']}: SQL score {sql_score:.1f} == Python score {py['score']:.1f}",
              abs(sql_score - py["score"]) < 1e-9)
        check(f"{item['symbol']}: SQL attention == Python attention",
              (item["symbol"] in sql_rows) == py["attention"])

    for sens, mult in (("conservative", 1.4), ("aggressive", 0.7)):
        sql_s = {r["symbol"]: r["score"] for r in run(
            "Q3_attention_feed", watchlist_id=1, sens_mult=mult, stale_cutoff=STALE_CUTOFF)}
        ok = True
        for item in db.execute(
                "SELECT wi.symbol, wi.price_at_last_view pv, q.* FROM watchlist_items wi "
                "JOIN symbol_quotes q ON q.symbol = wi.symbol"):
            quote = SymbolQuote(
                symbol=item["symbol"], price=item["price"], prev_close=item["prev_close"],
                volume=item["volume"], avg_volume_20d=item["avg_volume_20d"],
                avg_daily_move_pct_20d=item["avg_daily_move_pct_20d"],
                week52_high=item["week52_high"], week52_low=item["week52_low"])
            py = change_detection.evaluate(item["pv"], quote, sensitivity=sens)["score"]
            ok &= abs(sql_s.get(item["symbol"], 0.0) - py) < 1e-9
        check(f"sensitivity '{sens}': SQL == Python for every symbol", ok)

    print("Q4 portfolio rule")
    rows = run("Q4_portfolio_rule", watchlist_id=1)
    check("3 symbols up >= 2% today -> fires 'up'", len(rows) == 1 and rows[0]["direction"] == "up"
          and rows[0]["symbols_moved"] == 3, str(rows))
    quotes = [SymbolQuote(symbol=r["symbol"], price=r["price"], prev_close=r["prev_close"])
              for r in db.execute("SELECT * FROM symbol_quotes")]
    py = change_detection.evaluate_portfolio(quotes)
    check("Python portfolio rule agrees (fires)", py["attention"] is True)
    check("empty watchlist -> portfolio rule silent", run("Q4_portfolio_rule", watchlist_id=2) == [])

    print("Q5 history timeline")
    rows = run("Q5_history_timeline", user_id=1)
    check("newest first", [r["seen_at"] for r in rows] == sorted((r["seen_at"] for r in rows), reverse=True))
    check("AAA moved 100 -> 108 since seen", abs(rows[0]["change_since_seen"] - 0.08) < 1e-9
          or abs(rows[1]["change_since_seen"] - 0.08) < 1e-9)

    print("Q6 related stocks")
    check("AAA's same-sector peers are BBB, CCC",
          [r["symbol"] for r in run("Q6_related_stocks_same_sector", symbol="AAA")] == ["BBB", "CCC"])

    print("Q7 stale audit + Q8 failure handling")
    stale = run("Q7_stale_quote_audit", stale_cutoff=STALE_CUTOFF)
    check("only FFF is stale", [r["symbol"] for r in stale] == ["FFF"])
    check("stale row keeps its last-known price (30.0)", stale[0]["last_known_price"] == 30.0)
    run("Q8_poller_record_failure", symbol="AAA")
    after = run("Q7_stale_quote_audit", stale_cutoff=STALE_CUTOFF)
    check("failed fetch marks AAA stale", {r["symbol"] for r in after} == {"AAA", "FFF"})
    price = db.execute("SELECT price FROM symbol_quotes WHERE symbol='AAA'").fetchone()[0]
    check("...but its price is NOT wiped (108.0)", price == 108.0)

    print("Q9 idempotent add")
    args = dict(watchlist_id=1, symbol="AAA", company_name="Alpha Corp", now=NOW, price=108.0)
    before = db.execute("SELECT COUNT(*) FROM watchlist_items").fetchone()[0]
    db.execute(q["Q9_add_symbol_idempotent"], args)
    check("duplicate add is a no-op", db.execute("SELECT COUNT(*) FROM watchlist_items").fetchone()[0] == before)
    db.execute(q["Q9_add_symbol_idempotent"], {**args, "symbol": "NEW1"})
    check("new symbol is inserted", db.execute("SELECT COUNT(*) FROM watchlist_items").fetchone()[0] == before + 1)

    print("Q10 mark seen (one transaction)")
    with db:
        db.execute(q["Q10_mark_seen_baseline"], dict(now=NOW, item_id=1))
        db.execute(q["Q10b_mark_seen_history_row"], dict(now=NOW, user_id=1, item_id=1))
    check("baseline moved to current price 108.0",
          db.execute("SELECT price_at_last_view FROM watchlist_items WHERE id=1").fetchone()[0] == 108.0)
    check("history row written at 108.0", db.execute(
        "SELECT price_at_seen FROM seen_events WHERE seen_at=? AND symbol='AAA'", (NOW,)).fetchone()[0] == 108.0)
    feed_after = {r["symbol"] for r in run(
        "Q3_attention_feed", watchlist_id=1, sens_mult=1.0, stale_cutoff=STALE_CUTOFF)}
    check("after 'mark seen', AAA drops out of the feed", "AAA" not in feed_after)

    print("Constraint checks")
    try:
        db.execute("INSERT INTO watchlist_items (watchlist_id, symbol, added_at) VALUES (1,'BBB',?)", (NOW,))
        check("UNIQUE(watchlist_id, symbol) rejects duplicate", False)
    except sqlite3.IntegrityError:
        check("UNIQUE(watchlist_id, symbol) rejects duplicate", True)

    print("\nIndex check: history query (user_id filter + seen_at sort)")
    plan = lambda: " | ".join(r[3] for r in db.execute(  # noqa: E731
        "EXPLAIN QUERY PLAN SELECT * FROM seen_events WHERE user_id=1 ORDER BY seen_at DESC LIMIT 30"))
    print("  current indexes :", plan())
    db.execute("CREATE INDEX ix_seen_events_user_seen ON seen_events (user_id, seen_at DESC)")
    print("  + composite idx :", plan())

    print(f"\n{'ALL CHECKS PASSED' if not failures else str(len(failures)) + ' CHECK(S) FAILED'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
