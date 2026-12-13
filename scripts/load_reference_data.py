"""
Load reference tables, issuers, instruments, identifiers and bond terms into PostgreSQL.
Run AFTER security_master.sql has created the schema.

Usage: python load_reference_data.py
"""
import csv
from pathlib import Path

from common import get_conn

DATA = Path(__file__).resolve().parent.parent / "data"
VALID_FROM = "2015-01-01"

CURRENCIES = [("USD", "US Dollar"), ("EUR", "Euro"), ("GBP", "Pound Sterling"), ("JPY", "Yen")]
COUNTRIES = [("US", "United States"), ("GB", "United Kingdom"), ("DE", "Germany"),
             ("FR", "France"), ("JP", "Japan")]
EXCHANGES = [("XNYS", "New York Stock Exchange", "US"), ("XNAS", "Nasdaq", "US"),
             ("XLON", "London Stock Exchange", "GB"), ("XETR", "Xetra", "DE"),
             ("XPAR", "Euronext Paris", "FR"), ("XTKS", "Tokyo Stock Exchange", "JP")]


def blank(v):
    return v if v not in ("", None) else None


def main():
    conn = get_conn()
    cur = conn.cursor()

    cur.executemany("INSERT INTO ref_currency VALUES (%s,%s) ON CONFLICT DO NOTHING", CURRENCIES)
    cur.executemany("INSERT INTO ref_country VALUES (%s,%s) ON CONFLICT DO NOTHING", COUNTRIES)
    cur.executemany("INSERT INTO ref_exchange VALUES (%s,%s,%s) ON CONFLICT DO NOTHING", EXCHANGES)

    # issuers: map LEI -> issuer_id
    lei_to_id = {}
    with open(DATA / "issuers.csv") as f:
        for r in csv.DictReader(f):
            cur.execute(
                "INSERT INTO issuer (lei, issuer_name, country_code) VALUES (%s,%s,%s) "
                "ON CONFLICT (lei) DO UPDATE SET issuer_name = EXCLUDED.issuer_name "
                "RETURNING issuer_id", (r["lei"], r["issuer_name"], r["country_code"]))
            lei_to_id[r["lei"]] = cur.fetchone()[0]

    n = 0
    with open(DATA / "instruments.csv") as f:
        for r in csv.DictReader(f):
            cur.execute("INSERT INTO instrument (asset_class) VALUES (%s) RETURNING instrument_id",
                        (r["asset_class"],))
            iid = cur.fetchone()[0]

            cur.execute(
                """INSERT INTO instrument_version
                   (instrument_id, instrument_name, issuer_id, currency_code, primary_mic, status, valid_from)
                   VALUES (%s,%s,%s,%s,%s,%s,%s)""",
                (iid, r["name"], lei_to_id.get(r["issuer_lei"]), blank(r["currency"]),
                 blank(r["mic"]), r["status"], VALID_FROM))

            for id_type, col, with_mic in [("ISIN", "isin", False), ("CUSIP", "cusip", False),
                                            ("FIGI", "figi", False), ("TICKER", "ticker", True)]:
                if blank(r[col]):
                    cur.execute(
                        """INSERT INTO instrument_identifier
                           (instrument_id, id_type, id_value, mic, valid_from)
                           VALUES (%s,%s,%s,%s,%s)""",
                        (iid, id_type, r[col], r["mic"] if with_mic else None, VALID_FROM))

            if r["asset_class"] == "BOND":
                cur.execute(
                    """INSERT INTO bond_terms (instrument_id, issue_date, maturity_date, coupon_rate)
                       VALUES (%s,%s,%s,%s)""",
                    (iid, r["issue_date"], blank(r["maturity_date"]), blank(r["coupon"])))
            n += 1

    conn.commit()
    print(f"Loaded {n} instruments and {len(lei_to_id)} issuers.")
    cur.close(); conn.close()


if __name__ == "__main__":
    main()
