-- =====================================================================
-- Security Master starter kit (PostgreSQL 14+)
-- Sections: 1) Reference tables  2) Instrument core + bitemporal history
--           3) Identifier cross-reference  4) Data quality rules
--           5) Vendor reconciliation + golden copy  6) Useful queries
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS btree_gist;   -- needed for exclusion constraints

-- ---------------------------------------------------------------------
-- 1) REFERENCE TABLES
-- ---------------------------------------------------------------------
CREATE TABLE ref_currency (
    currency_code CHAR(3) PRIMARY KEY,               -- ISO 4217
    currency_name TEXT NOT NULL
);

CREATE TABLE ref_country (
    country_code  CHAR(2) PRIMARY KEY,               -- ISO 3166-1 alpha-2
    country_name  TEXT NOT NULL
);

CREATE TABLE ref_exchange (
    mic           CHAR(4) PRIMARY KEY,               -- ISO 10383 MIC
    exchange_name TEXT NOT NULL,
    country_code  CHAR(2) REFERENCES ref_country
);

CREATE TABLE issuer (
    issuer_id        BIGSERIAL PRIMARY KEY,
    lei              CHAR(20) UNIQUE,                -- GLEIF LEI
    issuer_name      TEXT NOT NULL,
    country_code     CHAR(2) REFERENCES ref_country,
    parent_issuer_id BIGINT REFERENCES issuer        -- hierarchy (see recursive CTE below)
);

-- ---------------------------------------------------------------------
-- 2) INSTRUMENT CORE + BITEMPORAL HISTORY
--    Stable surrogate key lives in `instrument`; attributes that change
--    over time live in `instrument_version`.
--      valid_*    = when the fact was true in the real world
--      recorded_* = when our database knew about it
-- ---------------------------------------------------------------------
CREATE TABLE instrument (
    instrument_id BIGSERIAL PRIMARY KEY,
    asset_class   TEXT NOT NULL CHECK (asset_class IN ('EQUITY','BOND','ETF','FX')),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE instrument_version (
    version_id     BIGSERIAL PRIMARY KEY,
    instrument_id  BIGINT NOT NULL REFERENCES instrument,
    instrument_name TEXT NOT NULL,
    issuer_id      BIGINT REFERENCES issuer,
    currency_code  CHAR(3) REFERENCES ref_currency,
    primary_mic    CHAR(4) REFERENCES ref_exchange,
    status         TEXT NOT NULL CHECK (status IN ('ACTIVE','SUSPENDED','DELISTED','MATURED')),
    valid_from     DATE        NOT NULL,
    valid_to       DATE        NOT NULL DEFAULT '9999-12-31',
    recorded_from  TIMESTAMPTZ NOT NULL DEFAULT now(),
    recorded_to    TIMESTAMPTZ NOT NULL DEFAULT 'infinity',
    changed_by     TEXT NOT NULL DEFAULT current_user,
    CHECK (valid_from < valid_to),
    -- no two versions may overlap in BOTH valid time and system time
    EXCLUDE USING gist (
        instrument_id WITH =,
        daterange(valid_from, valid_to) WITH &&,
        tstzrange(recorded_from, recorded_to) WITH &&
    )
);

-- Asset-class extension tables
CREATE TABLE bond_terms (
    instrument_id  BIGINT PRIMARY KEY REFERENCES instrument,
    issue_date     DATE NOT NULL,
    maturity_date  DATE,
    coupon_rate    NUMERIC(9,6),
    coupon_freq    SMALLINT,
    day_count      TEXT,
    seniority      TEXT
);

CREATE TABLE equity_terms (
    instrument_id  BIGINT PRIMARY KEY REFERENCES instrument,
    share_class    TEXT,
    shares_outstanding BIGINT
);

-- ---------------------------------------------------------------------
-- 3) IDENTIFIER CROSS-REFERENCE (effective dated)
--    A given identifier maps to only one instrument at a time, but may
--    be reassigned later (ticker reuse, CUSIP change after a merger).
-- ---------------------------------------------------------------------
CREATE TABLE instrument_identifier (
    identifier_id BIGSERIAL PRIMARY KEY,
    instrument_id BIGINT NOT NULL REFERENCES instrument,
    id_type       TEXT NOT NULL CHECK (id_type IN ('ISIN','CUSIP','SEDOL','FIGI','TICKER','RIC','LEI')),
    id_value      TEXT NOT NULL,
    mic           CHAR(4),                          -- needed for TICKER/SEDOL/RIC uniqueness
    valid_from    DATE NOT NULL,
    valid_to      DATE NOT NULL DEFAULT '9999-12-31',
    CHECK (valid_from < valid_to),
    EXCLUDE USING gist (
        id_type WITH =,
        id_value WITH =,
        COALESCE(mic, '') WITH =,
        daterange(valid_from, valid_to) WITH &&
    )
);
CREATE INDEX idx_ident_lookup ON instrument_identifier (id_type, id_value);

-- ---------------------------------------------------------------------
-- Check-digit validation for ISIN (Luhn over letter-expanded digits)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION is_valid_isin(p TEXT) RETURNS BOOLEAN AS $$
DECLARE
    expanded TEXT := '';
    ch TEXT; i INT; d INT;
    total INT := 0;
    dbl BOOLEAN := FALSE;
BEGIN
    IF p IS NULL OR p !~ '^[A-Z]{2}[A-Z0-9]{9}[0-9]$' THEN RETURN FALSE; END IF;
    FOR i IN 1..length(p) LOOP
        ch := substr(p, i, 1);
        IF ch ~ '[A-Z]' THEN expanded := expanded || (ascii(ch) - 55)::TEXT;
        ELSE expanded := expanded || ch;
        END IF;
    END LOOP;
    FOR i IN REVERSE length(expanded)..1 LOOP      -- rightmost digit is not doubled
        d := substr(expanded, i, 1)::INT;
        IF dbl THEN d := d * 2; IF d > 9 THEN d := d - 9; END IF; END IF;
        total := total + d;
        dbl := NOT dbl;
    END LOOP;
    RETURN total % 10 = 0;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- sanity check: Apple Inc. ISIN should return TRUE
-- SELECT is_valid_isin('US0378331005');

-- ---------------------------------------------------------------------
-- Bitemporal update helper: "close" the current record and insert the
-- corrected/new one. Nothing is ever deleted (audit trail preserved).
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE change_instrument_name(
    p_instrument_id BIGINT, p_new_name TEXT, p_effective DATE)
LANGUAGE plpgsql AS $$
DECLARE cur instrument_version%ROWTYPE;
BEGIN
    SELECT * INTO cur FROM instrument_version
     WHERE instrument_id = p_instrument_id
       AND recorded_to = 'infinity'
       AND p_effective >= valid_from AND p_effective < valid_to;
    IF NOT FOUND THEN RAISE EXCEPTION 'No current version for instrument %', p_instrument_id; END IF;

    -- 1. supersede the old row in system time
    UPDATE instrument_version SET recorded_to = now() WHERE version_id = cur.version_id;

    -- 2. re-insert the part that stays true before the change
    IF cur.valid_from < p_effective THEN
        INSERT INTO instrument_version
            (instrument_id, instrument_name, issuer_id, currency_code, primary_mic, status, valid_from, valid_to)
        VALUES (cur.instrument_id, cur.instrument_name, cur.issuer_id, cur.currency_code,
                cur.primary_mic, cur.status, cur.valid_from, p_effective);
    END IF;

    -- 3. insert the new truth from the effective date onward
    INSERT INTO instrument_version
        (instrument_id, instrument_name, issuer_id, currency_code, primary_mic, status, valid_from, valid_to)
    VALUES (cur.instrument_id, p_new_name, cur.issuer_id, cur.currency_code,
            cur.primary_mic, cur.status, p_effective, cur.valid_to);
END;
$$;

-- ---------------------------------------------------------------------
-- 4) DATA QUALITY RULES  -> exceptions table with severity
-- ---------------------------------------------------------------------
CREATE TABLE dq_rule (
    rule_id     TEXT PRIMARY KEY,
    dimension   TEXT NOT NULL CHECK (dimension IN ('COMPLETENESS','VALIDITY','UNIQUENESS','CONSISTENCY','TIMELINESS')),
    severity    SMALLINT NOT NULL CHECK (severity BETWEEN 1 AND 5),   -- 5 = critical
    description TEXT NOT NULL
);

CREATE TABLE dq_exception (
    exception_id BIGSERIAL PRIMARY KEY,
    run_ts       TIMESTAMPTZ NOT NULL DEFAULT now(),
    rule_id      TEXT NOT NULL REFERENCES dq_rule,
    instrument_id BIGINT,
    detail       TEXT,
    status       TEXT NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','IN_REVIEW','RESOLVED','WAIVED'))
);

INSERT INTO dq_rule VALUES
 ('DQ001','VALIDITY',    5,'ISIN fails format or check digit'),
 ('DQ002','COMPLETENESS',4,'Active instrument has no ISIN'),
 ('DQ003','UNIQUENESS',  5,'Same ISIN mapped to multiple instruments at the same time'),
 ('DQ004','CONSISTENCY', 4,'Bond maturity date is on or before issue date'),
 ('DQ005','COMPLETENESS',3,'Mandatory attribute missing (currency, exchange, or issuer)'),
 ('DQ006','CONSISTENCY', 3,'ISIN country prefix differs from issuer country (excluding XS/EU/US-CUSIP-style prefixes)'),
 ('DQ007','TIMELINESS',  2,'Instrument version not updated in over 365 days while ACTIVE');

-- One INSERT per rule, run as a batch job (wrap in a procedure or schedule via cron/Airflow)
-- DQ001: invalid ISIN
INSERT INTO dq_exception (rule_id, instrument_id, detail)
SELECT 'DQ001', ii.instrument_id, 'Bad ISIN: ' || ii.id_value
FROM instrument_identifier ii
WHERE ii.id_type = 'ISIN' AND ii.valid_to = '9999-12-31'
  AND NOT is_valid_isin(ii.id_value);

-- DQ002: active instrument missing ISIN
INSERT INTO dq_exception (rule_id, instrument_id, detail)
SELECT 'DQ002', v.instrument_id, 'No current ISIN'
FROM instrument_version v
WHERE v.recorded_to = 'infinity' AND v.status = 'ACTIVE'
  AND CURRENT_DATE >= v.valid_from AND CURRENT_DATE < v.valid_to
  AND NOT EXISTS (
      SELECT 1 FROM instrument_identifier i
      WHERE i.instrument_id = v.instrument_id AND i.id_type = 'ISIN'
        AND CURRENT_DATE >= i.valid_from AND CURRENT_DATE < i.valid_to);

-- DQ003: duplicate ISIN across instruments (belt-and-braces; the EXCLUDE constraint prevents most cases)
INSERT INTO dq_exception (rule_id, instrument_id, detail)
SELECT 'DQ003', i.instrument_id, 'ISIN shared: ' || i.id_value
FROM instrument_identifier i
JOIN (SELECT id_value FROM instrument_identifier
      WHERE id_type = 'ISIN' AND valid_to = '9999-12-31'
      GROUP BY id_value HAVING COUNT(DISTINCT instrument_id) > 1) d USING (id_value)
WHERE i.id_type = 'ISIN' AND i.valid_to = '9999-12-31';

-- DQ004: maturity before issue
INSERT INTO dq_exception (rule_id, instrument_id, detail)
SELECT 'DQ004', instrument_id,
       format('Issue %s, maturity %s', issue_date, maturity_date)
FROM bond_terms
WHERE maturity_date IS NOT NULL AND maturity_date <= issue_date;

-- DQ005: missing mandatory attributes
INSERT INTO dq_exception (rule_id, instrument_id, detail)
SELECT 'DQ005', instrument_id,
       concat_ws(', ',
           CASE WHEN currency_code IS NULL THEN 'currency' END,
           CASE WHEN primary_mic   IS NULL THEN 'exchange' END,
           CASE WHEN issuer_id     IS NULL THEN 'issuer'   END)
FROM instrument_version
WHERE recorded_to = 'infinity' AND valid_to = '9999-12-31'
  AND (currency_code IS NULL OR primary_mic IS NULL OR issuer_id IS NULL);

-- DQ dashboard: pass rate per rule dimension (swap the denominator per rule as needed)
SELECT r.dimension,
       r.rule_id,
       r.severity,
       COUNT(e.exception_id)                            AS open_exceptions,
       SUM(r.severity) FILTER (WHERE e.exception_id IS NOT NULL) AS severity_weighted_score
FROM dq_rule r
LEFT JOIN dq_exception e ON e.rule_id = r.rule_id AND e.status = 'OPEN'
GROUP BY r.dimension, r.rule_id, r.severity
ORDER BY severity_weighted_score DESC NULLS LAST;

-- ---------------------------------------------------------------------
-- 5) MULTI-VENDOR RECONCILIATION + GOLDEN COPY
-- ---------------------------------------------------------------------
CREATE TABLE stg_vendor_a (   -- e.g. Bloomberg-style extract
    isin TEXT, name TEXT, currency CHAR(3), mic CHAR(4), maturity_date DATE, coupon NUMERIC(9,6)
);
CREATE TABLE stg_vendor_b (   -- e.g. Refinitiv-style extract
    isin TEXT, name TEXT, currency CHAR(3), mic CHAR(4), maturity_date DATE, coupon NUMERIC(9,6)
);

-- Which vendor to trust, per field (1 = most trusted)
CREATE TABLE field_source_priority (
    field_name TEXT NOT NULL,
    vendor     TEXT NOT NULL,
    priority   SMALLINT NOT NULL,
    PRIMARY KEY (field_name, vendor)
);
INSERT INTO field_source_priority VALUES
 ('name','A',1),('name','B',2),
 ('currency','A',1),('currency','B',2),
 ('mic','B',1),('mic','A',2),
 ('maturity_date','B',1),('maturity_date','A',2),
 ('coupon','A',1),('coupon','B',2);

-- 5a) Long-format view: one row per vendor / ISIN / field
CREATE OR REPLACE VIEW v_vendor_long AS
SELECT 'A' AS vendor, isin, f.field_name, f.val
FROM stg_vendor_a a,
LATERAL (VALUES ('name', a.name), ('currency', a.currency::TEXT), ('mic', a.mic::TEXT),
                ('maturity_date', a.maturity_date::TEXT), ('coupon', a.coupon::TEXT)) AS f(field_name, val)
UNION ALL
SELECT 'B', isin, f.field_name, f.val
FROM stg_vendor_b b,
LATERAL (VALUES ('name', b.name), ('currency', b.currency::TEXT), ('mic', b.mic::TEXT),
                ('maturity_date', b.maturity_date::TEXT), ('coupon', b.coupon::TEXT)) AS f(field_name, val);

-- 5b) Breaks report: attribute mismatches and one-sided records
CREATE OR REPLACE VIEW v_recon_breaks AS
SELECT COALESCE(a.isin, b.isin) AS isin,
       COALESCE(a.field_name, b.field_name) AS field_name,
       a.val AS vendor_a_value,
       b.val AS vendor_b_value,
       CASE WHEN a.isin IS NULL THEN 'MISSING_IN_A'
            WHEN b.isin IS NULL THEN 'MISSING_IN_B'
            ELSE 'VALUE_MISMATCH' END AS break_type
FROM (SELECT * FROM v_vendor_long WHERE vendor = 'A') a
FULL JOIN (SELECT * FROM v_vendor_long WHERE vendor = 'B') b
       ON a.isin = b.isin AND a.field_name = b.field_name
WHERE a.isin IS NULL OR b.isin IS NULL
   OR a.val IS DISTINCT FROM b.val;

-- 5c) Golden copy with lineage: highest-priority non-null value per field
CREATE TABLE golden_copy (
    isin        TEXT NOT NULL,
    field_name  TEXT NOT NULL,
    golden_value TEXT,
    source_vendor TEXT,                 -- lineage: who won
    had_conflict  BOOLEAN,              -- did vendors disagree?
    built_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (isin, field_name)
);

INSERT INTO golden_copy (isin, field_name, golden_value, source_vendor, had_conflict)
SELECT DISTINCT ON (l.isin, l.field_name)
       l.isin, l.field_name, l.val, l.vendor, c.had_conflict
FROM v_vendor_long l
JOIN field_source_priority p ON p.field_name = l.field_name AND p.vendor = l.vendor
JOIN (SELECT isin, field_name, COUNT(DISTINCT val) > 1 AS had_conflict
      FROM v_vendor_long
      WHERE val IS NOT NULL
      GROUP BY isin, field_name) c
  ON c.isin = l.isin AND c.field_name = l.field_name
WHERE l.val IS NOT NULL
ORDER BY l.isin, l.field_name, p.priority
ON CONFLICT (isin, field_name) DO UPDATE
   SET golden_value = EXCLUDED.golden_value,
       source_vendor = EXCLUDED.source_vendor,
       had_conflict = EXCLUDED.had_conflict,
       built_at = now();

-- ---------------------------------------------------------------------
-- 6) USEFUL QUERIES TO SHOWCASE
-- ---------------------------------------------------------------------

-- 6a) Point-in-time: what did we believe on 2025-03-31 about the world on 2025-01-15?
--     (replace the literals with parameters in a real script)
SELECT v.instrument_id, v.instrument_name, v.status
FROM instrument_version v
WHERE DATE '2025-01-15' >= v.valid_from AND DATE '2025-01-15' < v.valid_to
  AND TIMESTAMPTZ '2025-03-31 23:59:59+00' >= v.recorded_from
  AND TIMESTAMPTZ '2025-03-31 23:59:59+00' <  v.recorded_to;

-- 6b) Identifier lookup as of a date (handles reassigned tickers)
SELECT instrument_id
FROM instrument_identifier
WHERE id_type = 'TICKER' AND id_value = 'META' AND mic = 'XNAS'
  AND DATE '2022-06-01' >= valid_from AND DATE '2022-06-01' < valid_to;

-- 6c) Full identifier cross-reference for one instrument (pivoted)
SELECT instrument_id,
       MAX(id_value) FILTER (WHERE id_type = 'ISIN')   AS isin,
       MAX(id_value) FILTER (WHERE id_type = 'CUSIP')  AS cusip,
       MAX(id_value) FILTER (WHERE id_type = 'SEDOL')  AS sedol,
       MAX(id_value) FILTER (WHERE id_type = 'FIGI')   AS figi,
       MAX(id_value) FILTER (WHERE id_type = 'TICKER') AS ticker
FROM instrument_identifier
WHERE CURRENT_DATE >= valid_from AND CURRENT_DATE < valid_to
GROUP BY instrument_id;

-- 6d) Issuer hierarchy: roll every issuer up to its ultimate parent (recursive CTE)
WITH RECURSIVE tree AS (
    SELECT issuer_id, issuer_name, parent_issuer_id,
           issuer_id AS ultimate_parent_id, 0 AS depth
    FROM issuer WHERE parent_issuer_id IS NULL
    UNION ALL
    SELECT c.issuer_id, c.issuer_name, c.parent_issuer_id,
           t.ultimate_parent_id, t.depth + 1
    FROM issuer c JOIN tree t ON c.parent_issuer_id = t.issuer_id
)
SELECT t.issuer_id, t.issuer_name, p.issuer_name AS ultimate_parent, t.depth
FROM tree t JOIN issuer p ON p.issuer_id = t.ultimate_parent_id
ORDER BY ultimate_parent, depth;

-- 6e) Golden-copy match rate and vendor win share (great metrics for a README/resume)
SELECT field_name,
       COUNT(*)                                          AS records,
       ROUND(100.0 * AVG((NOT had_conflict)::INT), 1)    AS pct_vendors_agree,
       COUNT(*) FILTER (WHERE source_vendor = 'A')       AS won_by_a,
       COUNT(*) FILTER (WHERE source_vendor = 'B')       AS won_by_b
FROM golden_copy
GROUP BY field_name;
