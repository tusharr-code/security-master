"""
Run the DQ rules (re-runnable) and compare detections against the seeded-error manifest.
Prints the numbers to quote in your README / resume.

Usage: python run_dq_and_report.py
"""
import csv
from collections import Counter, defaultdict
from pathlib import Path

from common import get_conn

DATA = Path(__file__).resolve().parent.parent / "data"

RULES = {
    "DQ001": """SELECT ii.instrument_id, 'Bad ISIN: ' || ii.id_value FROM instrument_identifier ii
                WHERE ii.id_type='ISIN' AND ii.valid_to='9999-12-31' AND NOT is_valid_isin(ii.id_value)""",
    "DQ002": """SELECT v.instrument_id, 'No current ISIN' FROM instrument_version v
                WHERE v.recorded_to='infinity' AND v.status='ACTIVE'
                  AND CURRENT_DATE >= v.valid_from AND CURRENT_DATE < v.valid_to
                  AND NOT EXISTS (SELECT 1 FROM instrument_identifier i
                      WHERE i.instrument_id=v.instrument_id AND i.id_type='ISIN'
                        AND CURRENT_DATE >= i.valid_from AND CURRENT_DATE < i.valid_to)""",
    "DQ004": """SELECT instrument_id, format('Issue %s, maturity %s', issue_date, maturity_date)
                FROM bond_terms WHERE maturity_date IS NOT NULL AND maturity_date <= issue_date""",
    "DQ005": """SELECT instrument_id, 'missing mandatory attribute' FROM instrument_version
                WHERE recorded_to='infinity' AND valid_to='9999-12-31'
                  AND (currency_code IS NULL OR primary_mic IS NULL OR issuer_id IS NULL)""",
}


def main():
    conn = get_conn()
    cur = conn.cursor()
    cur.execute("TRUNCATE dq_exception RESTART IDENTITY")
    for rule_id, sql in RULES.items():
        cur.execute(f"INSERT INTO dq_exception (rule_id, instrument_id, detail) SELECT '{rule_id}', * FROM ({sql}) q")
    conn.commit()

    # figi -> instrument_id
    cur.execute("SELECT id_value, instrument_id FROM instrument_identifier WHERE id_type='FIGI'")
    figi_to_id = dict(cur.fetchall())
    cur.execute("SELECT rule_id, instrument_id FROM dq_exception")
    detected = defaultdict(set)
    for rule_id, iid in cur.fetchall():
        detected[rule_id].add(iid)

    seeded = defaultdict(set)
    with open(DATA / "seeded_errors.csv") as f:
        for r in csv.DictReader(f):
            seeded[r["rule_id"]].add(figi_to_id[r["figi"]])

    print(f"{'Rule':<7}{'Seeded':>8}{'Caught':>8}{'Rate':>8}{'Extra flags':>13}")
    tot_s = tot_c = 0
    for rule_id in sorted(seeded):
        caught = len(seeded[rule_id] & detected[rule_id])
        extra = len(detected[rule_id] - seeded[rule_id])
        tot_s += len(seeded[rule_id]); tot_c += caught
        print(f"{rule_id:<7}{len(seeded[rule_id]):>8}{caught:>8}{caught/len(seeded[rule_id]):>8.1%}{extra:>13}")
    print(f"{'TOTAL':<7}{tot_s:>8}{tot_c:>8}{tot_c/tot_s:>8.1%}")
    cur.close(); conn.close()


if __name__ == "__main__":
    main()
