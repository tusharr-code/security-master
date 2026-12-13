"""
Generate a synthetic instrument universe, two simulated vendor feeds, and a manifest
of deliberately seeded errors (so you can report a real DQ detection rate).

Outputs (in ../data):
  issuers.csv, instruments.csv, vendor_a.csv, vendor_b.csv, seeded_errors.csv

Usage: python generate_sample_data.py [N_INSTRUMENTS]   (default 2000)
All data is synthetic; ISINs have valid check digits unless deliberately corrupted.
"""
import csv
import random
import string
import sys
from datetime import date, timedelta
from pathlib import Path

from common import isin_with_check_digit

random.seed(42)
DATA = Path(__file__).resolve().parent.parent / "data"
DATA.mkdir(exist_ok=True)

N = int(sys.argv[1]) if len(sys.argv) > 1 else 2000

MARKETS = [  # country, currency, MIC
    ("US", "USD", "XNYS"), ("US", "USD", "XNAS"), ("GB", "GBP", "XLON"),
    ("DE", "EUR", "XETR"), ("FR", "EUR", "XPAR"), ("JP", "JPY", "XTKS"),
]
ALNUM = string.ascii_uppercase + string.digits


def rand_str(n, alphabet=ALNUM):
    return "".join(random.choices(alphabet, k=n))


# ---- issuers --------------------------------------------------------
issuers = []
for i in range(max(N // 4, 10)):
    country = random.choice(MARKETS)[0]
    issuers.append({
        "lei": rand_str(18) + "00",  # synthetic, not a real LEI
        "issuer_name": f"Synthetic Holdings {i:04d} Corp",
        "country_code": country,
    })
with open(DATA / "issuers.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=["lei", "issuer_name", "country_code"])
    w.writeheader(); w.writerows(issuers)

# ---- instruments ----------------------------------------------------
instruments, used_tickers = [], set()
for i in range(N):
    issuer = random.choice(issuers)
    country, ccy, mic = random.choice([m for m in MARKETS if m[0] == issuer["country_code"]])
    asset_class = random.choices(["EQUITY", "BOND"], weights=[60, 40])[0]
    isin = isin_with_check_digit(country + rand_str(9))
    ticker = rand_str(4, string.ascii_uppercase)
    while ticker in used_tickers:
        ticker = rand_str(4, string.ascii_uppercase)
    used_tickers.add(ticker)

    issue = date(2015, 1, 1) + timedelta(days=random.randint(0, 3000))
    row = {
        "figi": "BBG" + rand_str(9),
        "isin": isin,
        "cusip": isin[2:11] if country == "US" else "",
        "ticker": ticker,
        "asset_class": asset_class,
        "name": f"{issuer['issuer_name'].replace(' Corp', '')} {'Common Stock' if asset_class == 'EQUITY' else 'Notes'} {i}",
        "issuer_lei": issuer["lei"],
        "currency": ccy,
        "mic": mic,
        "issue_date": issue.isoformat() if asset_class == "BOND" else "",
        "maturity_date": (issue + timedelta(days=random.randint(730, 7300))).isoformat() if asset_class == "BOND" else "",
        "coupon": f"{random.uniform(0.5, 7.5):.4f}" if asset_class == "BOND" else "",
        "status": "ACTIVE",
    }
    instruments.append(row)

# ---- vendor feeds (built from the CLEAN universe, before errors are seeded) --------
def vendor_row(r):
    return {k: r[k] for k in ["isin", "name", "currency", "mic", "maturity_date", "coupon"]}

vendor_a = [vendor_row(r) for r in instruments if random.random() > 0.02]   # ~2% missing
vendor_b = [vendor_row(r) for r in instruments if random.random() > 0.03]   # ~3% missing
for r in vendor_a:
    if random.random() < 0.05: r["name"] = r["name"].upper()
    if random.random() < 0.03 and r["coupon"]: r["coupon"] = f"{float(r['coupon']) + 0.25:.4f}"
    if random.random() < 0.02 and r["maturity_date"]:
        r["maturity_date"] = (date.fromisoformat(r["maturity_date"]) + timedelta(days=1)).isoformat()
for r in vendor_b:
    if random.random() < 0.04: r["mic"] = random.choice(MARKETS)[2]
    if random.random() < 0.03: r["currency"] = random.choice(["USD", "EUR", "GBP"])
    if random.random() < 0.03: r["name"] = r["name"].replace("Common Stock", "Ordinary Shares")

for name, rows in [("vendor_a.csv", vendor_a), ("vendor_b.csv", vendor_b)]:
    with open(DATA / name, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["isin", "name", "currency", "mic", "maturity_date", "coupon"])
        w.writeheader(); w.writerows(rows)

# ---- seed known errors into the master data; log them in a manifest ---------------
manifest = []   # (figi, rule_id, description)
for r in instruments:
    x = random.random()
    if x < 0.03:                                    # DQ001: corrupt ISIN check digit
        last = int(r["isin"][-1])
        r["isin"] = r["isin"][:-1] + str((last + random.randint(1, 9)) % 10)
        manifest.append((r["figi"], "DQ001", "ISIN check digit corrupted"))
    elif x < 0.05 and r["asset_class"] == "BOND":   # DQ004: maturity before issue
        r["maturity_date"] = (date.fromisoformat(r["issue_date"]) - timedelta(days=30)).isoformat()
        manifest.append((r["figi"], "DQ004", "Maturity before issue"))
    elif x < 0.07:                                  # DQ005: missing currency
        r["currency"] = ""
        manifest.append((r["figi"], "DQ005", "Currency missing"))
    elif x < 0.08:                                  # DQ002: no ISIN
        r["isin"] = ""
        manifest.append((r["figi"], "DQ002", "ISIN missing"))

with open(DATA / "instruments.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(instruments[0].keys()))
    w.writeheader(); w.writerows(instruments)
with open(DATA / "seeded_errors.csv", "w", newline="") as f:
    w = csv.writer(f); w.writerow(["figi", "rule_id", "description"]); w.writerows(manifest)

print(f"Wrote {len(instruments)} instruments, {len(issuers)} issuers, "
      f"vendor A={len(vendor_a)}, vendor B={len(vendor_b)}, seeded errors={len(manifest)}")
