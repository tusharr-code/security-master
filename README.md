# Security Master: Bitemporal Reference Data Platform

A PostgreSQL security master modelled on how investment bank reference data teams work: multi-asset instrument storage, effective-dated identifier cross-referencing, bitemporal audit history, automated data quality controls, and multi-vendor reconciliation that produces a golden copy with field-level lineage.

> **Status:** portfolio project built on public data (OpenFIGI, SEC EDGAR, GLEIF, ISO 10383 MIC list). Vendor feeds are simulated from public data with deliberately injected differences.

## Why this project

Reference data underpins trading, risk, settlement and regulatory reporting. A wrong identifier or stale attribute causes failed trades, mispriced positions and reporting breaks. This project demonstrates the core controls a reference data team owns:

| Capability | What it shows |
|---|---|
| Golden source | Source-priority rules per field, with lineage of which vendor won |
| Identifier cross-reference | ISIN / CUSIP / SEDOL / FIGI / ticker mapped to one internal ID, with history |
| Bitemporal history | "What did we know, and when?" for audit and regulatory reporting |
| Data quality framework | Rules, severity scoring, exception management, DQ dimensions |
| Vendor reconciliation | Break detection across feeds and resolution logic |

## Headline results

Measured on a clean end-to-end run with synthetic data (2,000 instruments, fixed random seed, so results are reproducible).

- **Instruments loaded:** 2,000 (1,178 equities, 822 bonds) across 500 issuers. The schema also supports ETF and FX; the sample generator populates equities and bonds.
- **Identifiers cross-referenced:** 4 types loaded (ISIN, CUSIP for US instruments, FIGI, ticker); the schema also supports SEDOL, RIC and LEI.
- **Data quality:** 145 errors seeded across four rules (bad ISIN check digit, missing ISIN, maturity before issue, missing mandatory attribute); all 145 were detected with no false flags. The seeded errors are designed to match the rules, so this verifies the rules work as intended rather than estimating real-world detection.
- **Vendor reconciliation:** 2 simulated feeds produced 707 breaks (292 value mismatches, 190 records missing from vendor A, 225 missing from vendor B).
- **Vendor agreement:** 96.0% across 7,313 field comparisons where both vendors supplied a value (92.8% for name up to 97.8% for currency).
- **Golden copy:** 7,638 resolved field values across 1,998 ISINs, each with winning vendor and conflict flag.
- **Corporate actions demo:** 6 action types processed plus 1 deliberately bad record isolated as `FAILED`; about 30 assertions pass.

## Architecture

```mermaid
flowchart LR
    A[Vendor A feed] --> S[(Staging tables)]
    B[Vendor B feed] --> S
    S --> R[Reconciliation and breaks report]
    R --> G[Golden copy with lineage]
    G --> M[(Security master)]
    M --> Q[DQ rules engine]
    Q --> E[Exception report and DQ dashboard]
```

## Data model

```mermaid
erDiagram
    ISSUER ||--o{ INSTRUMENT_VERSION : issues
    ISSUER ||--o{ ISSUER : "parent of"
    INSTRUMENT ||--o{ INSTRUMENT_VERSION : "has history"
    INSTRUMENT ||--o{ INSTRUMENT_IDENTIFIER : "known as"
    INSTRUMENT ||--o| BOND_TERMS : extends
    INSTRUMENT ||--o| EQUITY_TERMS : extends
    REF_CURRENCY ||--o{ INSTRUMENT_VERSION : denominates
    REF_EXCHANGE ||--o{ INSTRUMENT_VERSION : lists
    REF_COUNTRY ||--o{ ISSUER : domiciles
    DQ_RULE ||--o{ DQ_EXCEPTION : raises
```

### Key design decisions

- **Stable internal ID.** `instrument` holds only a surrogate key and asset class. Everything that can change lives in `instrument_version`, so external identifiers never act as primary keys.
- **Bitemporal versioning.** Each version carries `valid_from/valid_to` (when it was true in the real world) and `recorded_from/recorded_to` (when the database knew it). Corrections close the old row and insert a new one, so nothing is deleted and any past view can be reproduced.
- **Overlap prevention in the database.** `EXCLUDE USING gist` constraints stop two versions of an instrument, or two mappings of the same identifier, from overlapping in time.
- **Effective-dated identifiers.** Tickers get reused and CUSIPs change after corporate actions, so each identifier mapping has its own validity window.
- **Class-table inheritance.** Asset-class specifics (bond terms, equity terms) sit in extension tables rather than one sparse wide table.

## Data quality framework

Rules are stored in `dq_rule` with a dimension and severity (1 to 5). Violations land in `dq_exception` with a lifecycle status (`OPEN`, `IN_REVIEW`, `RESOLVED`, `WAIVED`).

| Rule | Dimension | Severity | Check |
|---|---|---|---|
| DQ001 | Validity | 5 | ISIN format and check digit |
| DQ002 | Completeness | 4 | Active instrument has an ISIN |
| DQ003 | Uniqueness | 5 | ISIN not shared across instruments |
| DQ004 | Consistency | 4 | Maturity date after issue date |
| DQ005 | Completeness | 3 | Currency, exchange, issuer populated |
| DQ006 | Consistency | 3 | ISIN country prefix vs issuer country |
| DQ007 | Timeliness | 2 | Active record refreshed within 365 days |

## Vendor reconciliation and golden copy

1. Both vendor files load into staging tables keyed on ISIN.
2. `v_recon_breaks` flags value mismatches and records missing from either side.
3. `field_source_priority` defines which vendor is trusted for each field (for example, Vendor B for exchange and maturity date, Vendor A for coupon).
4. `golden_copy` stores the winning value per field, the winning vendor, and whether the vendors conflicted.

## Example queries

**Point-in-time view** (what we believed on 31 March about the world on 15 January):

```sql
SELECT instrument_id, instrument_name, status
FROM instrument_version
WHERE DATE '2025-01-15' >= valid_from AND DATE '2025-01-15' < valid_to
  AND TIMESTAMPTZ '2025-03-31 23:59:59+00' >= recorded_from
  AND TIMESTAMPTZ '2025-03-31 23:59:59+00' <  recorded_to;
```

**Identifier cross-reference** (one row per instrument):

```sql
SELECT instrument_id,
       MAX(id_value) FILTER (WHERE id_type = 'ISIN')  AS isin,
       MAX(id_value) FILTER (WHERE id_type = 'CUSIP') AS cusip,
       MAX(id_value) FILTER (WHERE id_type = 'FIGI')  AS figi
FROM instrument_identifier
WHERE CURRENT_DATE >= valid_from AND CURRENT_DATE < valid_to
GROUP BY instrument_id;
```

**Ultimate parent roll-up** uses a recursive CTE over `issuer.parent_issuer_id`; see section 6d of `security_master.sql`.

## Corporate actions

`corporate_actions.sql` adds an event-driven layer on top of the security master. Actions are announced as data and applied by stored procedures, in ex-date order.

| Action | What processing does |
|---|---|
| Split | Scales positions by the ratio and writes a price adjustment factor |
| Cash dividend | Credits the cash ledger per share held, in the instrument's currency |
| Ticker change | Ends the old ticker and starts the new one, effective-dated |
| Name change | Creates a new bitemporal version of the instrument |
| Merger | Converts acquired shares into acquirer shares and/or cash, delists the acquired instrument, frees its ticker |
| Spin-off | Credits spun-off shares to parent holders and writes a parent price factor |

Design points:

- **Idempotent.** Only `ANNOUNCED` actions run, so re-running a batch changes nothing.
- **Failure isolation.** Each action runs in its own sub-transaction. A bad action is rolled back, marked `FAILED` with the error text, and the rest of the batch continues.
- **Raw prices are never overwritten.** `v_price_adjusted` computes adjusted prices from factors on demand.
- **Full audit trail.** Every position and cash change is written to `ca_audit_log`.

`corporate_actions_demo.sql` runs six actions plus one deliberately bad record against four demo instruments, then verifies quantities, cash, point-in-time lookups, adjusted prices and idempotency with `ASSERT` checks. It rolls back at the end, so it can be re-run.

```bash
psql -d security_master -f corporate_actions.sql
psql -d security_master -f corporate_actions_demo.sql
```

Known simplifications: dividends and merger consideration use positions at processing time rather than record-date positions; cost basis is not tracked through spin-offs; fractional shares are not rounded or cashed out; only splits and spin-offs adjust historical prices (dividends do not).

## Getting started

```bash
# 1. Create a database
createdb security_master

# 2. Build the schema, rules and views
psql -d security_master -f security_master.sql

# 3. Install the Python dependency and point the scripts at your database
pip install -r requirements.txt
export DATABASE_URL="dbname=security_master user=postgres host=localhost"

# 4. Generate synthetic data (instruments, two vendor feeds, seeded-error manifest)
python scripts/generate_sample_data.py 2000

# 5. Load reference data and vendor feeds (also builds the golden copy)
python scripts/load_reference_data.py
python scripts/load_vendor_feeds.py

# 6. Run the DQ rules and print detection rate vs the seeded errors
python scripts/run_dq_and_report.py

# 7. Inspect reconciliation breaks
psql -d security_master -c "SELECT * FROM v_recon_breaks LIMIT 20;"
```

Requires PostgreSQL 14+ and the `btree_gist` extension.

## Repository layout

```
security_master.sql     schema, DQ rules, reconciliation, sample queries
corporate_actions.sql   corporate action tables, procedures and adjusted-price view
corporate_actions_demo.sql  self-checking demo (rolls back)
scripts/                data generator, loaders, DQ runner and detection report
data/                   generated at runtime (gitignored)
requirements.txt        Python dependencies
```

## Data dictionary (excerpt)

| Table | Purpose |
|---|---|
| `instrument` | Stable internal ID and asset class |
| `instrument_version` | Bitemporal attributes (name, issuer, currency, exchange, status) |
| `instrument_identifier` | Effective-dated external identifiers |
| `bond_terms` / `equity_terms` | Asset-class-specific attributes |
| `issuer` | Legal entity with LEI and parent hierarchy |
| `dq_rule` / `dq_exception` | Rule catalogue and exception queue |
| `stg_vendor_a` / `stg_vendor_b` | Raw vendor staging |
| `field_source_priority` | Per-field vendor trust ranking |
| `golden_copy` | Resolved values with lineage |
| `corporate_action` | Announced events and processing status |
| `position_holding` / `cash_ledger` | Positions and cash affected by actions |
| `price_history` / `price_adjustment_factor` | Raw prices and adjustment factors |
| `ca_audit_log` | Audit trail of every change an action makes |

## Roadmap

- Record-date position snapshots and cash-in-lieu for fractional shares
- Python ETL with scheduling (Airflow or cron) and audit logging
- dbt tests mirroring the DQ rules
- GLEIF LEI hierarchy load for exposure roll-up

## Skills demonstrated

PostgreSQL, bitemporal modelling, corporate actions processing, stored procedures with failure isolation, SCD Type 2 concepts, window functions, recursive CTEs, stored procedures, exclusion constraints, data quality management, vendor reconciliation, golden source design, data lineage.
