#!/usr/bin/env python3
"""Summarise what Stripe charged you, fee line by fee line, and compare it with the standard card rate.

Run it on your own machine. The key never leaves it and nothing is printed that identifies a customer
(no names, emails, card numbers). It only reads: balance transactions and, through them, the charge.

1. Stripe dashboard > Developers > API keys > "Create restricted key". Give it READ on:
   Balance transactions, Charges. Leave everything else as None. Name it "fee report". (Delete it afterwards.)
2. Run:   python3 scripts/stripe_fee_report.py --country GB --rate 1.5 --fixed 0.20
   (it asks for the key without echoing it; or set STRIPE_READ_KEY). Use your account's standard rate for a
   domestic card: US 2.9 and 0.30, UK 1.5 and 0.20, and so on. Look it up on Stripe's pricing page for your country.
   Add --since 2026-10-01 to limit the period, --detail to list every payment.
3. Paste the summary back; it is safe to share.

Offline test: --from-file sample.json (a list of balance transactions as the API returns them, with the charge expanded).
"""
import argparse
import getpass
import json
import os
import subprocess
import sys
import urllib.parse
from collections import defaultdict
from datetime import datetime, timezone

API = "https://api.stripe.com/v1/balance_transactions"

# What a fee line usually means. Stripe's own label is always printed too; this only adds a hint.
HINTS = [
    ("invoic", "Stripe Invoicing: the invoice Stripe creates for a payment (our checkout switches this on)"),
    ("currency conversion", "Currency conversion: the charge currency differs from your payout currency"),
    ("radar", "Radar: fraud screening"),
    ("tax", "Stripe Tax"),
    ("billing", "Stripe Billing (subscriptions)"),
    ("instant", "Instant payouts"),
    ("connect", "Stripe Connect"),
    ("processing", "Standard payment processing fee (percentage + fixed amount)"),
    ("international", "International card surcharge"),
]


def hint(label):
    low = (label or "").lower()
    for key, text in HINTS:
        if key in low:
            return text
    return "Not recognised: ask Stripe what this line is"


def fetch(key, since, limit_pages=50):
    rows, after = [], None
    for _ in range(limit_pages):
        args = ["curl", "-sS", "-g", "-u", f"{key}:", "-G", API, "--data-urlencode", "limit=100",
                "--data-urlencode", "expand[]=data.source"]
        if since:
            args += ["--data-urlencode", f"created[gte]={int(since.timestamp())}"]
        if after:
            args += ["--data-urlencode", f"starting_after={after}"]
        out = subprocess.run(args, capture_output=True, text=True)
        try:
            data = json.loads(out.stdout)
        except json.JSONDecodeError:
            sys.exit("Could not read Stripe's reply. Check your internet connection and the key.")
        if "error" in data:
            sys.exit("Stripe said: " + data["error"].get("message", "error"))
        rows += data["data"]
        if not data.get("has_more"):
            break
        after = data["data"][-1]["id"]
    return rows


def money(cents, cur="usd"):
    return f"{cents / 100:,.2f} {cur.upper()}"


def card_info(src):
    """Only non-identifying card facts: country, funding type, brand."""
    if not isinstance(src, dict):
        return {}
    c = ((src.get("payment_method_details") or {}).get("card")) or {}
    return {"country": c.get("country"), "funding": c.get("funding"), "brand": c.get("brand")}


def summarise(rows, rate, fixed, home_country, detail):
    pays = [r for r in rows if r.get("type") in ("charge", "payment")]
    if not pays:
        sys.exit("No payments found in that period.")
    gross = sum(r["amount"] for r in pays)
    fees = sum(r["fee"] for r in pays)
    cur = pays[0].get("currency", "usd")
    print(f"Payments analysed: {len(pays)}   mode: {'live' if pays[0].get('livemode', True) else 'test'}")
    print(f"Gross {money(gross, cur)}   fees {money(fees, cur)}   effective rate {100 * fees / gross:.2f}%\n")

    by_line = defaultdict(lambda: [0, 0])
    for r in pays:
        for f in r.get("fee_details", []):
            k = (f.get("description") or f.get("type") or "unlabelled")
            by_line[k][0] += 1
            by_line[k][1] += f["amount"]
    print("Fee lines (Stripe's own label) | payments | total | % of gross | what it usually is")
    for k, (n, amt) in sorted(by_line.items(), key=lambda kv: -kv[1][1]):
        print(f"  {k} | {n} | {money(amt, cur)} | {100 * amt / gross:.2f}% | {hint(k)}")

    base = sum(round(r["amount"] * rate / 100) + round(fixed * 100) for r in pays)
    print(f"\nStandard card rate you entered ({rate}% + {fixed:.2f}): would be {money(base, cur)}"
          f"   actual {money(fees, cur)}   difference {money(fees - base, cur)} ({100 * (fees - base) / gross:+.2f}% of gross)")

    groups = defaultdict(lambda: [0, 0, 0])
    for r in pays:
        info = card_info(r.get("source"))
        dom = "unknown card country" if not info.get("country") else ("domestic" if info["country"] == home_country else "international")
        key = f"{dom}, {info.get('funding') or '?'}"
        converted = " + currency converted" if (isinstance(r.get("source"), dict) and r["source"].get("currency") and r["source"]["currency"] != r.get("currency")) else ""
        g = groups[key + converted]
        g[0] += 1
        g[1] += r["amount"]
        g[2] += r["fee"]
    print("\nBy card type | payments | gross | fees | rate")
    for k, (n, a, f) in sorted(groups.items(), key=lambda kv: -kv[1][1]):
        print(f"  {k} | {n} | {money(a, cur)} | {money(f, cur)} | {100 * f / a:.2f}%")

    if detail:
        print("\nEach payment | date | gross | fee | rate | lines")
        for r in sorted(pays, key=lambda x: x["created"]):
            d = datetime.fromtimestamp(r["created"], timezone.utc).strftime("%Y-%m-%d")
            lines = "; ".join(f"{(f.get('description') or f.get('type'))}: {money(f['amount'], cur)}" for f in r.get("fee_details", []))
            print(f"  {d} | {money(r['amount'], cur)} | {money(r['fee'], cur)} | {100 * r['fee'] / r['amount']:.2f}% | {lines}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rate", type=float, default=2.9, help="standard percentage for a domestic card (default 2.9)")
    ap.add_argument("--fixed", type=float, default=0.30, help="standard fixed fee per payment (default 0.30)")
    ap.add_argument("--country", default="US", help="your account's country code, to tell domestic cards from international (default US)")
    ap.add_argument("--since", help="only payments on or after this date, YYYY-MM-DD")
    ap.add_argument("--detail", action="store_true", help="list every payment")
    ap.add_argument("--from-file", help="read balance transactions from a JSON file instead of calling Stripe")
    ap.add_argument("--currency", help="unused label kept for readability")
    a = ap.parse_args()
    if a.from_file:
        rows = json.load(open(a.from_file))
    else:
        key = os.environ.get("STRIPE_READ_KEY") or getpass.getpass("Restricted read-only key (rk_...): ").strip()
        if not key.startswith("rk_") and not key.startswith("sk_"):
            sys.exit("That does not look like a Stripe key.")
        since = datetime.strptime(a.since, "%Y-%m-%d").replace(tzinfo=timezone.utc) if a.since else None
        rows = fetch(key, since)
    summarise(rows, a.rate, a.fixed, a.country, a.detail)


if __name__ == "__main__":
    main()
