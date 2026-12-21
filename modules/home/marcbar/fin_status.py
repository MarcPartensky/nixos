#!/usr/bin/env python3
"""One-line finances summary for ironbar (script module, poll).

Reads the fin Postgres database directly (it lives on this laptop,
trust auth on 127.0.0.1:5433) so the bar shows the exact same numbers
as fin.marcpartensky.com without minting a session token:

- total balance in EUR, converted with the newest fx_rates month,
  same SQL as fin's query::accounts;
- spend over the last 30 UTC days, rent (Logement) and aside buckets
  (Cash, Virements) excluded, pending excluded, same rules as fin's
  query::overview with include_rent=false.
"""

import glob
import shutil
import subprocess
import sys

SQL = """
select
  (select coalesce(sum(a.balance * coalesce(
      (select f.rate from fx_rates f where f.currency = a.currency
        and f.month = (select max(month) from fx_rates)), 1)), 0)
     from accounts a where a.balance is not null),
  (select coalesce(sum(-t.amount_eur), 0) from transactions t
     where t.ts >= ((now() at time zone 'UTC')::date - interval '29 days')
       and t.ts < ((now() at time zone 'UTC')::date + interval '1 day')
       and t.amount_eur < 0 and not t.pending
       and t.category not in ('Logement', 'Cash', 'Virements'));
""".strip()


def find_psql() -> str | None:
    found = shutil.which("psql")
    if found:
        return found
    candidates = sorted(glob.glob("/nix/store/*postgresql-17*/bin/psql"))
    return candidates[0] if candidates else None


def fr(amount: float, decimals: int = 0) -> str:
    text = f"{amount:,.{decimals}f}"
    return text.replace(",", " ").replace(".", ",")


def main() -> int:
    psql = find_psql()
    if psql is None:
        print("Solde ?")
        return 0
    try:
        out = subprocess.run(
            [psql, "-h", "127.0.0.1", "-p", "5433", "-U", "fin", "-d", "fin",
             "-At", "-F", "|", "-v", "ON_ERROR_STOP=1", "-c", SQL],
            capture_output=True, text=True, timeout=10, check=True,
        ).stdout.strip()
        balance, spend30 = (float(x) for x in out.split("|"))
    except Exception:
        print("Solde ?")
        return 0
    print(f"Solde {fr(balance)} € · Dép. {fr(spend30)} €/30 j")
    return 0


if __name__ == "__main__":
    sys.exit(main())
