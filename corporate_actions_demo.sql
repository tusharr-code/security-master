-- =====================================================================
-- Corporate actions demo with self-checking assertions.
-- Run after security_master.sql and corporate_actions.sql:
--   psql -d security_master -f corporate_actions_demo.sql
-- Everything runs in one transaction that ROLLS BACK at the end, so it is re-runnable and leaves
-- no demo data behind. Change the final ROLLBACK to COMMIT to keep the results for inspection.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

-- Reference rows (no-ops if already loaded)
INSERT INTO ref_currency VALUES ('USD','US Dollar') ON CONFLICT DO NOTHING;
INSERT INTO ref_country  VALUES ('US','United States') ON CONFLICT DO NOTHING;
INSERT INTO ref_exchange VALUES ('XNYS','New York Stock Exchange','US') ON CONFLICT DO NOTHING;

-- Four demo equities: ACME (split/dividend/rename), BETA (acquired), GAMMA (acquirer + spin-off parent), SPIN (spun-off)
DO $$
DECLARE r RECORD; iid BIGINT; v_isin TEXT;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('ACME','Acme Corp',       'US999000001','ACMEX'),
      ('BETA','Beta Industries', 'US999000002','BETAX'),
      ('GAMMA','Gamma Group',    'US999000003','GAMMX'),
      ('SPIN','Spinco Inc',      'US999000004','SPINX')) v(k, nm, body, tkr)
  LOOP
    INSERT INTO instrument (asset_class) VALUES ('EQUITY') RETURNING instrument_id INTO iid;
    INSERT INTO instrument_version (instrument_id, instrument_name, currency_code, primary_mic, status, valid_from)
    VALUES (iid, r.nm, 'USD', 'XNYS', 'ACTIVE', '2015-01-01');
    SELECT r.body || d::text INTO v_isin FROM generate_series(0, 9) d WHERE is_valid_isin(r.body || d::text) LIMIT 1;
    INSERT INTO instrument_identifier (instrument_id, id_type, id_value, mic, valid_from) VALUES
        (iid, 'FIGI',   'DEMO_' || r.k, NULL,   '2015-01-01'),
        (iid, 'ISIN',   v_isin,         NULL,   '2015-01-01'),
        (iid, 'TICKER', r.tkr,          'XNYS', '2015-01-01');
  END LOOP;
END $$;

-- Positions
INSERT INTO position_holding (account_id, instrument_id, quantity) VALUES
  ('ACC1', instrument_id_by_identifier('FIGI','DEMO_ACME',  DATE '2024-01-01'), 100),
  ('ACC2', instrument_id_by_identifier('FIGI','DEMO_ACME',  DATE '2024-01-01'), 250),
  ('ACC1', instrument_id_by_identifier('FIGI','DEMO_BETA',  DATE '2024-01-01'), 40),
  ('ACC2', instrument_id_by_identifier('FIGI','DEMO_BETA',  DATE '2024-01-01'), 10),
  ('ACC1', instrument_id_by_identifier('FIGI','DEMO_GAMMA', DATE '2024-01-01'), 5);

-- Raw (unadjusted) prices around the split and the spin-off
INSERT INTO price_history (instrument_id, price_date, close_price) VALUES
  (instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), '2024-05-30', 200),
  (instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), '2024-05-31', 202),
  (instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), '2024-06-03', 101),
  (instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), '2024-06-04', 102),
  (instrument_id_by_identifier('FIGI','DEMO_GAMMA',DATE '2024-01-01'), '2024-08-30', 100),
  (instrument_id_by_identifier('FIGI','DEMO_GAMMA',DATE '2024-01-01'), '2024-09-03', 92);

-- Announce actions (deliberately inserted out of date order; processing sorts by ex_date)
INSERT INTO corporate_action
  (action_type, instrument_id, target_instrument_id, ex_date, ratio_num, ratio_den, cash_amount, price_factor, new_value)
VALUES
  ('SPIN_OFF',      instrument_id_by_identifier('FIGI','DEMO_GAMMA',DATE '2024-01-01'), instrument_id_by_identifier('FIGI','DEMO_SPIN',DATE '2024-01-01'), '2024-09-02', 1, 5, NULL, 0.95, NULL),
  ('MERGER',        instrument_id_by_identifier('FIGI','DEMO_BETA', DATE '2024-01-01'), instrument_id_by_identifier('FIGI','DEMO_GAMMA',DATE '2024-01-01'), '2024-08-15', 3, 2, 2.00, NULL, NULL),
  ('TICKER_CHANGE', instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), NULL, '2024-07-01', NULL, NULL, NULL, NULL, 'ACMEY'),
  ('NAME_CHANGE',   instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), NULL, '2024-07-01', NULL, NULL, NULL, NULL, 'Acme Holdings Inc'),
  ('CASH_DIVIDEND', instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), NULL, '2024-06-20', NULL, NULL, NULL, NULL, NULL),  -- bad data: no amount -> must FAIL
  ('CASH_DIVIDEND', instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), NULL, '2024-06-10', NULL, NULL, 0.25, NULL, NULL),
  ('SPLIT',         instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'), NULL, '2024-06-03', 2, 1, NULL, NULL, NULL);

CALL process_due_corporate_actions(DATE '2024-12-31');

-- ---------- Results ----------
\echo '--- Action status'
SELECT action_id, action_type, ex_date, status, left(error_message, 45) AS error FROM corporate_action ORDER BY ex_date, action_id;

\echo '--- Positions'
SELECT ph.account_id, i.id_value AS demo_instrument, ph.quantity
FROM position_holding ph JOIN instrument_identifier i
  ON i.instrument_id = ph.instrument_id AND i.id_type = 'FIGI'
ORDER BY 1, 2;

\echo '--- Cash ledger'
SELECT account_id, amount, entry_date, description FROM cash_ledger ORDER BY account_id, entry_date;

\echo '--- Raw vs adjusted prices'
SELECT price_date, close_price, adj_close_price FROM v_price_adjusted
WHERE instrument_id IN (instrument_id_by_identifier('FIGI','DEMO_ACME', DATE '2024-01-01'),
                        instrument_id_by_identifier('FIGI','DEMO_GAMMA',DATE '2024-01-01'))
ORDER BY instrument_id, price_date;

-- ---------- Assertions ----------
DO $$
DECLARE
  acme  BIGINT := instrument_id_by_identifier('FIGI','DEMO_ACME',  DATE '2024-01-01');
  beta  BIGINT := instrument_id_by_identifier('FIGI','DEMO_BETA',  DATE '2024-01-01');
  gamma BIGINT := instrument_id_by_identifier('FIGI','DEMO_GAMMA', DATE '2024-01-01');
  spin  BIGINT := instrument_id_by_identifier('FIGI','DEMO_SPIN',  DATE '2024-01-01');
  q NUMERIC;
BEGIN
  -- statuses
  ASSERT (SELECT count(*) FROM corporate_action WHERE status = 'PROCESSED') = 6, 'six actions should be processed';
  ASSERT (SELECT count(*) FROM corporate_action WHERE status = 'FAILED') = 1, 'one action should fail';
  ASSERT (SELECT error_message FROM corporate_action WHERE status = 'FAILED') LIKE '%cash_amount%', 'failure reason recorded';
  ASSERT (SELECT count(*) FROM cash_ledger c JOIN corporate_action a USING (action_id) WHERE a.status = 'FAILED') = 0,
         'failed action left no partial cash entries';

  -- split 2:1 runs before the dividend (ex-date ordering): 100->200, 250->500
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC1' AND instrument_id=acme) = 200, 'ACC1 ACME after split';
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC2' AND instrument_id=acme) = 500, 'ACC2 ACME after split';

  -- dividend 0.25 on post-split quantities
  ASSERT (SELECT sum(amount) FROM cash_ledger WHERE account_id='ACC1' AND description LIKE 'Dividend%') = 50, 'ACC1 dividend';
  ASSERT (SELECT sum(amount) FROM cash_ledger WHERE account_id='ACC2' AND description LIKE 'Dividend%') = 125, 'ACC2 dividend';

  -- merger: 1.5 GAMMA per BETA + 2.00 cash per BETA
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC1' AND instrument_id=beta) = 0, 'BETA cancelled ACC1';
  ASSERT (SELECT sum(amount) FROM cash_ledger WHERE account_id='ACC1' AND description LIKE 'Merger%') = 80, 'ACC1 merger cash';
  ASSERT (SELECT sum(amount) FROM cash_ledger WHERE account_id='ACC2' AND description LIKE 'Merger%') = 20, 'ACC2 merger cash';
  ASSERT (SELECT status FROM instrument_version WHERE instrument_id=beta AND recorded_to='infinity'
            AND DATE '2024-08-15' >= valid_from AND DATE '2024-08-15' < valid_to) = 'DELISTED', 'BETA delisted from ex-date';
  ASSERT (SELECT status FROM instrument_version WHERE instrument_id=beta AND recorded_to='infinity'
            AND DATE '2024-08-14' >= valid_from AND DATE '2024-08-14' < valid_to) = 'ACTIVE', 'BETA active the day before';
  ASSERT instrument_id_by_identifier('TICKER','BETAX', DATE '2024-08-14') = beta, 'old ticker resolves before merger';
  ASSERT instrument_id_by_identifier('TICKER','BETAX', DATE '2024-08-15') IS NULL, 'ticker freed after merger';

  -- spin-off 1:5 runs after the merger, so it sees merged GAMMA shares: ACC1 65 -> 13, ACC2 15 -> 3
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC1' AND instrument_id=gamma) = 65, 'ACC1 GAMMA after merger';
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC1' AND instrument_id=spin) = 13, 'ACC1 SPIN';
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC2' AND instrument_id=spin) = 3, 'ACC2 SPIN';

  -- ticker change, point in time
  ASSERT instrument_id_by_identifier('TICKER','ACMEX', DATE '2024-06-30') = acme, 'old ticker valid before change';
  ASSERT instrument_id_by_identifier('TICKER','ACMEX', DATE '2024-07-01') IS NULL, 'old ticker ended';
  ASSERT instrument_id_by_identifier('TICKER','ACMEY', DATE '2024-07-01') = acme, 'new ticker from ex-date';

  -- name change, point in time (bitemporal)
  ASSERT (SELECT instrument_name FROM instrument_version WHERE instrument_id=acme AND DATE '2024-06-30' >= valid_from
            AND DATE '2024-06-30' < valid_to AND now() >= recorded_from AND now() < recorded_to) = 'Acme Corp', 'name before change';
  ASSERT (SELECT instrument_name FROM instrument_version WHERE instrument_id=acme AND DATE '2024-07-01' >= valid_from
            AND DATE '2024-07-01' < valid_to AND now() >= recorded_from AND now() < recorded_to) = 'Acme Holdings Inc', 'name after change';

  -- adjusted prices: split halves history; spin-off factor 0.95 on GAMMA history; post-event prices untouched
  ASSERT (SELECT adj_close_price FROM v_price_adjusted WHERE instrument_id=acme AND price_date='2024-05-30') = 100, 'adj 05-30';
  ASSERT (SELECT adj_close_price FROM v_price_adjusted WHERE instrument_id=acme AND price_date='2024-05-31') = 101, 'adj 05-31';
  ASSERT (SELECT adj_close_price FROM v_price_adjusted WHERE instrument_id=acme AND price_date='2024-06-03') = 101, 'ex-date price unadjusted';
  ASSERT (SELECT adj_close_price FROM v_price_adjusted WHERE instrument_id=gamma AND price_date='2024-08-30') = 95, 'spin-off adj';
  ASSERT (SELECT close_price FROM price_history WHERE instrument_id=acme AND price_date='2024-05-30') = 200, 'raw price never overwritten';

  -- idempotency: re-running processes nothing and changes nothing
  SELECT count(*) INTO q FROM ca_audit_log;
  CALL process_due_corporate_actions(DATE '2024-12-31');
  ASSERT (SELECT count(*) FROM ca_audit_log) = q, 'second run must not add audit rows';
  ASSERT (SELECT quantity FROM position_holding WHERE account_id='ACC1' AND instrument_id=acme) = 200, 'quantity unchanged on re-run';

  RAISE NOTICE 'ALL ASSERTIONS PASSED';
END $$;

ROLLBACK;   -- change to COMMIT to keep the demo data
