-- =====================================================================
-- Corporate actions module (PostgreSQL 14+)
-- Requires security_master.sql to have been run first.
--
-- Supported: SPLIT, CASH_DIVIDEND, TICKER_CHANGE, NAME_CHANGE, MERGER, SPIN_OFF
-- Design principles:
--   * Actions are announced as data (corporate_action) and processed by procedures.
--   * Processing is idempotent: only ANNOUNCED actions run; each action runs in its own
--     sub-transaction, so a failure rolls back that action only and is logged as FAILED.
--   * Raw prices are never overwritten. Splits/spin-offs write adjustment factors and a
--     view computes adjusted prices on demand.
--   * Every position or cash change is written to ca_audit_log.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------
CREATE TABLE corporate_action (
    action_id            BIGSERIAL PRIMARY KEY,
    action_type          TEXT NOT NULL CHECK (action_type IN
                           ('SPLIT','CASH_DIVIDEND','TICKER_CHANGE','NAME_CHANGE','MERGER','SPIN_OFF')),
    instrument_id        BIGINT NOT NULL REFERENCES instrument,   -- affected / acquired / parent
    target_instrument_id BIGINT REFERENCES instrument,            -- acquirer (MERGER) or spun-off entity
    ex_date              DATE NOT NULL,
    pay_date             DATE,
    ratio_num            NUMERIC CHECK (ratio_num > 0),           -- new shares ...
    ratio_den            NUMERIC CHECK (ratio_den > 0),           -- ... per this many old shares
    cash_amount          NUMERIC CHECK (cash_amount >= 0),        -- per share
    price_factor         NUMERIC CHECK (price_factor > 0),        -- SPIN_OFF: share of value kept by parent
    new_value            TEXT,                                    -- new ticker or new name
    status               TEXT NOT NULL DEFAULT 'ANNOUNCED' CHECK (status IN ('ANNOUNCED','PROCESSED','FAILED')),
    announced_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    processed_at         TIMESTAMPTZ,
    error_message        TEXT,
    CHECK ((ratio_num IS NULL) = (ratio_den IS NULL))
);
CREATE INDEX idx_ca_due ON corporate_action (status, ex_date);

CREATE TABLE price_history (
    instrument_id BIGINT NOT NULL REFERENCES instrument,
    price_date    DATE   NOT NULL,
    close_price   NUMERIC(18,6) NOT NULL,
    PRIMARY KEY (instrument_id, price_date)
);

CREATE TABLE price_adjustment_factor (
    action_id     BIGINT PRIMARY KEY REFERENCES corporate_action,
    instrument_id BIGINT NOT NULL REFERENCES instrument,
    ex_date       DATE   NOT NULL,
    factor        NUMERIC NOT NULL CHECK (factor > 0)       -- multiply prices BEFORE ex_date by this
);
CREATE INDEX idx_paf ON price_adjustment_factor (instrument_id, ex_date);

CREATE TABLE position_holding (
    account_id    TEXT   NOT NULL,
    instrument_id BIGINT NOT NULL REFERENCES instrument,
    quantity      NUMERIC(20,6) NOT NULL,
    PRIMARY KEY (account_id, instrument_id)
);

CREATE TABLE cash_ledger (
    entry_id      BIGSERIAL PRIMARY KEY,
    account_id    TEXT NOT NULL,
    currency_code CHAR(3) NOT NULL,
    amount        NUMERIC(20,4) NOT NULL,
    entry_date    DATE NOT NULL,
    action_id     BIGINT REFERENCES corporate_action,
    description   TEXT
);

CREATE TABLE ca_audit_log (
    log_id        BIGSERIAL PRIMARY KEY,
    action_id     BIGINT NOT NULL REFERENCES corporate_action,
    account_id    TEXT,
    instrument_id BIGINT,
    change_type   TEXT NOT NULL,
    old_quantity  NUMERIC(20,6),
    new_quantity  NUMERIC(20,6),
    amount        NUMERIC(20,4),
    detail        TEXT,
    logged_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Adjusted prices: raw close * product of factors for actions with ex_date AFTER the price date
CREATE OR REPLACE VIEW v_price_adjusted AS
SELECT p.instrument_id, p.price_date, p.close_price,
       ROUND(p.close_price * COALESCE(f.cum_factor, 1), 4) AS adj_close_price
FROM price_history p
LEFT JOIN LATERAL (
    SELECT exp(sum(ln(a.factor))) AS cum_factor
    FROM price_adjustment_factor a
    WHERE a.instrument_id = p.instrument_id AND a.ex_date > p.price_date
) f ON TRUE;

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION instrument_id_by_identifier(
    p_type TEXT, p_value TEXT, p_asof DATE DEFAULT CURRENT_DATE, p_mic CHAR(4) DEFAULT NULL)
RETURNS BIGINT AS $$
    SELECT instrument_id FROM instrument_identifier
    WHERE id_type = p_type AND id_value = p_value
      AND p_asof >= valid_from AND p_asof < valid_to
      AND (p_mic IS NULL OR mic = p_mic)
    LIMIT 1
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION ca_currency(p_instrument_id BIGINT, p_asof DATE) RETURNS CHAR(3) AS $$
    SELECT currency_code FROM instrument_version
    WHERE instrument_id = p_instrument_id AND recorded_to = 'infinity'
      AND p_asof >= valid_from AND p_asof < valid_to
$$ LANGUAGE sql STABLE;

-- Bitemporal status change (same pattern as change_instrument_name in security_master.sql)
CREATE OR REPLACE PROCEDURE change_instrument_status(
    p_instrument_id BIGINT, p_status TEXT, p_effective DATE)
LANGUAGE plpgsql AS $$
DECLARE cur instrument_version%ROWTYPE;
BEGIN
    SELECT * INTO cur FROM instrument_version
     WHERE instrument_id = p_instrument_id AND recorded_to = 'infinity'
       AND p_effective >= valid_from AND p_effective < valid_to;
    IF NOT FOUND THEN RAISE EXCEPTION 'No current version for instrument %', p_instrument_id; END IF;

    UPDATE instrument_version SET recorded_to = now() WHERE version_id = cur.version_id;
    IF cur.valid_from < p_effective THEN
        INSERT INTO instrument_version
            (instrument_id, instrument_name, issuer_id, currency_code, primary_mic, status, valid_from, valid_to)
        VALUES (cur.instrument_id, cur.instrument_name, cur.issuer_id, cur.currency_code,
                cur.primary_mic, cur.status, cur.valid_from, p_effective);
    END IF;
    INSERT INTO instrument_version
        (instrument_id, instrument_name, issuer_id, currency_code, primary_mic, status, valid_from, valid_to)
    VALUES (cur.instrument_id, cur.instrument_name, cur.issuer_id, cur.currency_code,
            cur.primary_mic, p_status, p_effective, cur.valid_to);
END;
$$;

CREATE OR REPLACE PROCEDURE ca_credit_position(
    p_action_id BIGINT, p_account TEXT, p_instrument BIGINT, p_qty NUMERIC, p_type TEXT, p_detail TEXT)
LANGUAGE plpgsql AS $$
DECLARE after_qty NUMERIC;
BEGIN
    INSERT INTO position_holding AS ph (account_id, instrument_id, quantity)
    VALUES (p_account, p_instrument, p_qty)
    ON CONFLICT (account_id, instrument_id) DO UPDATE SET quantity = ph.quantity + EXCLUDED.quantity
    RETURNING ph.quantity INTO after_qty;

    INSERT INTO ca_audit_log (action_id, account_id, instrument_id, change_type, old_quantity, new_quantity, detail)
    VALUES (p_action_id, p_account, p_instrument, p_type, after_qty - p_qty, after_qty, p_detail);
END;
$$;

CREATE OR REPLACE PROCEDURE ca_credit_cash(
    p_action_id BIGINT, p_account TEXT, p_ccy CHAR(3), p_amount NUMERIC, p_date DATE, p_desc TEXT)
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO cash_ledger (account_id, currency_code, amount, entry_date, action_id, description)
    VALUES (p_account, p_ccy, p_amount, p_date, p_action_id, p_desc);
    INSERT INTO ca_audit_log (action_id, account_id, change_type, amount, detail)
    VALUES (p_action_id, p_account, 'CASH_CREDIT', p_amount, p_desc);
END;
$$;

-- ---------------------------------------------------------------------
-- Process ONE action
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE process_corporate_action(p_action_id BIGINT)
LANGUAGE plpgsql AS $$
DECLARE
    a     corporate_action%ROWTYPE;
    r     RECORD;
    ratio NUMERIC;
    ccy   CHAR(3);
    tkr   instrument_identifier%ROWTYPE;
BEGIN
    SELECT * INTO a FROM corporate_action WHERE action_id = p_action_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Corporate action % not found', p_action_id; END IF;
    IF a.status <> 'ANNOUNCED' THEN
        RAISE NOTICE 'Action % is already %, skipping', p_action_id, a.status;
        RETURN;
    END IF;

    CASE a.action_type

    WHEN 'SPLIT' THEN
        IF a.ratio_num IS NULL THEN RAISE EXCEPTION 'SPLIT requires ratio_num and ratio_den'; END IF;
        ratio := a.ratio_num / a.ratio_den;                     -- e.g. 2:1 -> 2
        INSERT INTO ca_audit_log (action_id, account_id, instrument_id, change_type, old_quantity, new_quantity, detail)
        SELECT a.action_id, account_id, instrument_id, 'QTY_ADJUST', quantity, quantity * ratio,
               format('Split %s:%s', a.ratio_num, a.ratio_den)
        FROM position_holding WHERE instrument_id = a.instrument_id;
        UPDATE position_holding SET quantity = quantity * ratio WHERE instrument_id = a.instrument_id;
        INSERT INTO price_adjustment_factor (action_id, instrument_id, ex_date, factor)
        VALUES (a.action_id, a.instrument_id, a.ex_date, 1 / ratio);

    WHEN 'CASH_DIVIDEND' THEN
        IF a.cash_amount IS NULL THEN RAISE EXCEPTION 'CASH_DIVIDEND requires cash_amount'; END IF;
        ccy := ca_currency(a.instrument_id, a.ex_date);
        IF ccy IS NULL THEN RAISE EXCEPTION 'No currency for instrument % on %', a.instrument_id, a.ex_date; END IF;
        FOR r IN SELECT account_id, quantity FROM position_holding
                 WHERE instrument_id = a.instrument_id AND quantity > 0 LOOP
            CALL ca_credit_cash(a.action_id, r.account_id, ccy, r.quantity * a.cash_amount,
                                COALESCE(a.pay_date, a.ex_date),
                                format('Dividend %s/share on %s shares', a.cash_amount, r.quantity));
        END LOOP;

    WHEN 'TICKER_CHANGE' THEN
        IF a.new_value IS NULL THEN RAISE EXCEPTION 'TICKER_CHANGE requires new_value'; END IF;
        SELECT * INTO tkr FROM instrument_identifier
         WHERE instrument_id = a.instrument_id AND id_type = 'TICKER'
           AND a.ex_date >= valid_from AND a.ex_date < valid_to;
        IF NOT FOUND THEN RAISE EXCEPTION 'No current ticker for instrument % on %', a.instrument_id, a.ex_date; END IF;
        UPDATE instrument_identifier SET valid_to = a.ex_date WHERE identifier_id = tkr.identifier_id;
        INSERT INTO instrument_identifier (instrument_id, id_type, id_value, mic, valid_from, valid_to)
        VALUES (a.instrument_id, 'TICKER', a.new_value, tkr.mic, a.ex_date, tkr.valid_to);
        INSERT INTO ca_audit_log (action_id, instrument_id, change_type, detail)
        VALUES (a.action_id, a.instrument_id, 'TICKER_CHANGE', format('%s -> %s', tkr.id_value, a.new_value));

    WHEN 'NAME_CHANGE' THEN
        IF a.new_value IS NULL THEN RAISE EXCEPTION 'NAME_CHANGE requires new_value'; END IF;
        CALL change_instrument_name(a.instrument_id, a.new_value, a.ex_date);
        INSERT INTO ca_audit_log (action_id, instrument_id, change_type, detail)
        VALUES (a.action_id, a.instrument_id, 'NAME_CHANGE', a.new_value);

    WHEN 'MERGER' THEN
        -- a.instrument_id = company being acquired; a.target_instrument_id = acquirer.
        -- Holders receive ratio_num/ratio_den acquirer shares and/or cash_amount per acquired share.
        IF a.target_instrument_id IS NULL THEN RAISE EXCEPTION 'MERGER requires target_instrument_id'; END IF;
        IF a.ratio_num IS NULL AND a.cash_amount IS NULL THEN
            RAISE EXCEPTION 'MERGER requires a share ratio and/or cash_amount';
        END IF;
        ccy := ca_currency(a.instrument_id, a.ex_date);
        FOR r IN SELECT account_id, quantity FROM position_holding
                 WHERE instrument_id = a.instrument_id AND quantity <> 0 LOOP
            IF a.ratio_num IS NOT NULL THEN
                CALL ca_credit_position(a.action_id, r.account_id, a.target_instrument_id,
                        r.quantity * a.ratio_num / a.ratio_den, 'MERGER_SHARES_RECEIVED',
                        format('Exchange %s:%s on %s shares', a.ratio_num, a.ratio_den, r.quantity));
            END IF;
            IF a.cash_amount IS NOT NULL AND a.cash_amount > 0 THEN
                CALL ca_credit_cash(a.action_id, r.account_id, ccy, r.quantity * a.cash_amount, a.ex_date,
                        format('Merger cash %s/share on %s shares', a.cash_amount, r.quantity));
            END IF;
            INSERT INTO ca_audit_log (action_id, account_id, instrument_id, change_type, old_quantity, new_quantity, detail)
            VALUES (a.action_id, r.account_id, a.instrument_id, 'MERGER_SHARES_CANCELLED', r.quantity, 0, 'Acquired shares cancelled');
            UPDATE position_holding SET quantity = 0
             WHERE account_id = r.account_id AND instrument_id = a.instrument_id;
        END LOOP;
        CALL change_instrument_status(a.instrument_id, 'DELISTED', a.ex_date);
        -- free the ticker for reuse; ISIN/CUSIP/FIGI stay as history
        UPDATE instrument_identifier SET valid_to = a.ex_date
         WHERE instrument_id = a.instrument_id AND id_type = 'TICKER'
           AND valid_from < a.ex_date AND valid_to > a.ex_date;

    WHEN 'SPIN_OFF' THEN
        -- a.instrument_id = parent; a.target_instrument_id = spun-off entity (must already exist).
        IF a.target_instrument_id IS NULL OR a.ratio_num IS NULL THEN
            RAISE EXCEPTION 'SPIN_OFF requires target_instrument_id and a ratio';
        END IF;
        FOR r IN SELECT account_id, quantity FROM position_holding
                 WHERE instrument_id = a.instrument_id AND quantity > 0 LOOP
            CALL ca_credit_position(a.action_id, r.account_id, a.target_instrument_id,
                    r.quantity * a.ratio_num / a.ratio_den, 'SPINOFF_SHARES_RECEIVED',
                    format('Spin-off %s:%s on %s parent shares', a.ratio_num, a.ratio_den, r.quantity));
        END LOOP;
        IF a.price_factor IS NOT NULL THEN
            INSERT INTO price_adjustment_factor (action_id, instrument_id, ex_date, factor)
            VALUES (a.action_id, a.instrument_id, a.ex_date, a.price_factor);
        END IF;

    ELSE
        RAISE EXCEPTION 'Unsupported action type %', a.action_type;
    END CASE;

    UPDATE corporate_action SET status = 'PROCESSED', processed_at = now() WHERE action_id = a.action_id;
END;
$$;

-- ---------------------------------------------------------------------
-- Process everything due, in ex-date order. A failing action is rolled back on its own,
-- marked FAILED with the error text, and does not stop the batch.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE process_due_corporate_actions(p_as_of DATE DEFAULT CURRENT_DATE)
LANGUAGE plpgsql AS $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT action_id FROM corporate_action
             WHERE status = 'ANNOUNCED' AND ex_date <= p_as_of
             ORDER BY ex_date, action_id LOOP
        BEGIN
            CALL process_corporate_action(r.action_id);
        EXCEPTION WHEN OTHERS THEN
            UPDATE corporate_action
               SET status = 'FAILED', error_message = SQLERRM, processed_at = now()
             WHERE action_id = r.action_id;
        END;
    END LOOP;
END;
$$;
