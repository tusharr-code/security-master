"""Shared helpers: DB connection and ISIN check-digit logic."""
import os
import psycopg2

DATABASE_URL = os.environ.get(
    "DATABASE_URL", "dbname=security_master user=postgres host=localhost"
)


def get_conn():
    return psycopg2.connect(DATABASE_URL)


def isin_is_valid(isin: str) -> bool:
    """Luhn check over the letter-expanded ISIN (mirrors is_valid_isin() in SQL)."""
    if len(isin) != 12 or not isin[:2].isalpha() or not isin[-1].isdigit():
        return False
    expanded = "".join(str(ord(c) - 55) if c.isalpha() else c for c in isin)
    total, dbl = 0, False
    for ch in reversed(expanded):
        d = int(ch)
        if dbl:
            d = d * 2
            if d > 9:
                d -= 9
        total += d
        dbl = not dbl
    return total % 10 == 0


def isin_with_check_digit(body11: str) -> str:
    """Append the correct check digit to an 11-character ISIN body."""
    for d in range(10):
        candidate = f"{body11}{d}"
        if isin_is_valid(candidate):
            return candidate
    raise ValueError(f"No valid check digit for {body11}")
