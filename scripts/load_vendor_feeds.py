"""
Load the two vendor CSV feeds into staging tables (truncate-and-load), then rebuild the golden copy.

Usage: python load_vendor_feeds.py
"""
from pathlib import Path

from common import get_conn

DATA = Path(__file__).resolve().parent.parent / "data"
COLS = "isin, name, currency, mic, maturity_date, coupon"

GOLDEN_SQL = """
INSERT INTO golden_copy (isin, field_name, golden_value, source_vendor, had_conflict)
SELECT DISTINCT ON (l.isin, l.field_name)
       l.isin, l.field_name, l.val, l.vendor, c.had_conflict
FROM v_vendor_long l
JOIN field_source_priority p ON p.field_name = l.field_name AND p.vendor = l.vendor
JOIN (SELECT isin, field_name, COUNT(DISTINCT val) > 1 AS had_conflict
      FROM v_vendor_long WHERE val IS NOT NULL GROUP BY isin, field_name) c
  ON c.isin = l.isin AND c.field_name = l.field_name
WHERE l.val IS NOT NULL
ORDER BY l.isin, l.field_name, p.priority
ON CONFLICT (isin, field_name) DO UPDATE
   SET golden_value = EXCLUDED.golden_value, source_vendor = EXCLUDED.source_vendor,
       had_conflict = EXCLUDED.had_conflict, built_at = now()
"""


def main():
    conn = get_conn()
    cur = conn.cursor()
    for table, csv_file in [("stg_vendor_a", "vendor_a.csv"), ("stg_vendor_b", "vendor_b.csv")]:
        cur.execute(f"TRUNCATE {table}")
        with open(DATA / csv_file) as f:
            cur.copy_expert(f"COPY {table} ({COLS}) FROM STDIN WITH (FORMAT csv, HEADER true)", f)
        cur.execute(f"SELECT COUNT(*) FROM {table}")
        print(f"{table}: {cur.fetchone()[0]} rows")

    cur.execute(GOLDEN_SQL)
    cur.execute("SELECT COUNT(*) FROM v_recon_breaks")
    print(f"Breaks found: {cur.fetchone()[0]}")
    cur.execute("SELECT COUNT(*) FROM golden_copy")
    print(f"Golden copy rows: {cur.fetchone()[0]}")
    conn.commit()
    cur.close(); conn.close()


if __name__ == "__main__":
    main()
