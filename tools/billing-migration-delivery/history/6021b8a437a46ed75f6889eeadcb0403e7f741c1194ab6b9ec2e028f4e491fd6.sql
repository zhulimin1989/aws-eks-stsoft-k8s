-- Voucher bonus is not cash, and a write-off that already reduced arrears
-- must not be added back into open debt.
--
-- active_grant (the amount that has to equal cash_usd) excludes unspent
-- VOUCHER bonus. MANUAL / CREDIT_NOTE settlements are added back only when
-- they never moved the wallet (repayment_transaction_id IS NULL). A
-- DEBT_REPAYMENT write-off has already reduced arrears_usd.
--
-- Consume rows: the cash leg is the paid grant slice. Bonus consumed on a
-- BALANCE_GRANT allocation is not a cash delta, so debt = -amount + cash
-- delta - bonus.
--
-- Historical rows are rewritten only when the resulting cash stays
-- non-negative. Accounts whose cash chain is already broken (and would go
-- negative) are left untouched.
--
-- Voucher *expiry* carries a voucher leg as well. 'balance grant expired:%'
-- ADJUST rows used to be rewritten only for the 'voucher:%' issuance form, so
-- an expired pure-bonus voucher stayed on the cash chain as a phantom cash
-- debit. Those rows are now restated to their paid slice (-nominal_paid),
-- which is 0 for a pure-bonus VOUCHER grant. See the expiry branch of
-- voucher_cash_delta below.

-- Every ALTER TABLE below takes ACCESS EXCLUSIVE. Prisma does not wrap
-- migrations in a transaction, so declare one here and fail fast instead of
-- parking the lock at the head of the queue (2026-09-01 prod incident).
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
  definition TEXT;
  occurrences INT;
  anchor TEXT;
  replacement TEXT;
BEGIN
  -- deferred validator -------------------------------------------------
  SELECT replace(pg_get_functiondef(
    'assert_clean_account_wallet_canonical_deferred()'::regprocedure
  ), E'\r', '') INTO definition;

  anchor := 'COALESCE(SUM(grant_row."remaining_amount_usd") FILTER (';
  replacement := $r$COALESCE(SUM(
      grant_row."remaining_amount_usd"
      - CASE
          WHEN grant_row."source" = 'VOUCHER'
            THEN grant_row."remaining_bonus_amount_usd"
          ELSE 0
        END
    ) FILTER ($r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'deferred active-grant anchor count %', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  anchor := $r$COALESCE(SUM(allocation."amount_usd") FILTER (
        WHERE allocation."source" = 'BALANCE_GRANT'
      ), 0) <> -COALESCE(transaction_row."wallet_delta_usd", transaction_row."amount_usd")$r$;
  replacement := $r$COALESCE(SUM(allocation."amount_usd" - allocation."bonus_consumed_usd") FILTER (
        WHERE allocation."source" = 'BALANCE_GRANT'
      ), 0) <> -COALESCE(transaction_row."wallet_delta_usd", transaction_row."amount_usd")$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'deferred grant-consume anchor count %', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  anchor := '<> -transaction_row."amount_usd" + COALESCE(transaction_row."wallet_delta_usd", transaction_row."amount_usd")';
  replacement := $r$<> -transaction_row."amount_usd" + COALESCE(transaction_row."wallet_delta_usd", transaction_row."amount_usd") - COALESCE(SUM(allocation."bonus_consumed_usd") FILTER (
        WHERE allocation."source" = 'BALANCE_GRANT'
      ), 0)$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'deferred debt-consume anchor count %', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  anchor := $r$AND s."trigger" IN ('MANUAL', 'CREDIT_NOTE')
        AND s."debt_source" = 'ENTERPRISE_CREDIT'
    ), 0);$r$;
  replacement := $r$AND s."trigger" IN ('MANUAL', 'CREDIT_NOTE')
        AND s."debt_source" = 'ENTERPRISE_CREDIT'
        AND s."repayment_transaction_id" IS NULL
    ), 0);$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'deferred write-off add-back anchor count %', occurrences;
  END IF;
  EXECUTE replace(definition, anchor, replacement);

  -- promotion validator ------------------------------------------------
  SELECT replace(pg_get_functiondef(
    'assert_balance_ledger_canonical_promotion(text,text,boolean)'::regprocedure
  ), E'\r', '') INTO definition;

  anchor := 'COALESCE(SUM(bg."remaining_amount_usd") FILTER (';
  replacement := $r$COALESCE(SUM(
      bg."remaining_amount_usd"
      - CASE
          WHEN bg."source" = 'VOUCHER'
            THEN bg."remaining_bonus_amount_usd"
          ELSE 0
        END
    ) FILTER ($r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'promotion active-grant anchor count %', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  anchor := $r$COALESCE(SUM(bca."amount_usd") FILTER (
        WHERE bca."source" = 'BALANCE_GRANT'
      ), 0) <> -COALESCE(bt."wallet_delta_usd", bt."amount_usd")$r$;
  replacement := $r$COALESCE(SUM(bca."amount_usd" - bca."bonus_consumed_usd") FILTER (
        WHERE bca."source" = 'BALANCE_GRANT'
      ), 0) <> -COALESCE(bt."wallet_delta_usd", bt."amount_usd")$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'promotion grant-consume anchor count %', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  anchor := '-bt."amount_usd" - -COALESCE(bt."wallet_delta_usd", bt."amount_usd")';
  replacement := $r$-bt."amount_usd" - -COALESCE(bt."wallet_delta_usd", bt."amount_usd") - COALESCE(SUM(bca."bonus_consumed_usd") FILTER (
        WHERE bca."source" = 'BALANCE_GRANT'
      ), 0)$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, ''))) / length(anchor);
  IF occurrences <> 2 THEN
    RAISE EXCEPTION 'promotion debt-consume anchor count %', occurrences;
  END IF;
  EXECUTE replace(definition, anchor, replacement);
END
$$;

DO $$
BEGIN
  CREATE TEMP TABLE voucher_cash_delta ON COMMIT DROP AS
  SELECT s."billing_account_id", SUM(s.new_contrib - s.old_contrib) AS delta
  FROM (
    SELECT t."billing_account_id",
           COALESCE(t."wallet_delta_usd", t."amount_usd") AS old_contrib,
           0::numeric AS new_contrib
    FROM "balance_transactions" t
    WHERE t."type"::text = 'ADJUST'
      AND t."description" LIKE 'voucher:%'
      AND t."ledger_sequence" IS NOT NULL
    UNION ALL
    SELECT bt."billing_account_id",
           COALESCE(bt."wallet_delta_usd", bt."amount_usd") AS old_contrib,
           -COALESCE((
             SELECT SUM(a."amount_usd" - a."bonus_consumed_usd")
             FROM "balance_consumption_allocations" a
             WHERE a."balance_transaction_id" = bt."id"
               AND a."source" = 'BALANCE_GRANT'
           ), 0) AS new_contrib
    FROM "balance_transactions" bt
    WHERE bt."type"::text = 'CONSUME'
      AND bt."ledger_sequence" IS NOT NULL
      AND (
        EXISTS (
          SELECT 1 FROM "balance_consumption_allocations" a
          WHERE a."balance_transaction_id" = bt."id"
            AND a."source" = 'BALANCE_GRANT'
            AND a."bonus_consumed_usd" > 0
        )
        OR EXISTS (
          SELECT 1 FROM "balance_consumption_allocations" a
          WHERE a."balance_transaction_id" = bt."id"
            AND a."source" = 'UNRECONCILED_GRANT'
        )
      )
    UNION ALL
    -- Voucher expiry is a voucher leg too, not only voucher issuance.
    -- A VOUCHER grant's bonus never lives in cash_usd (that is this
    -- migration's whole point), so expiring it may only take the *paid* slice
    -- out of cash. Before v3 the expiry debited the entire nominal and left
    -- wallet_delta_usd NULL -- the legacy "cash impact == amount" convention --
    -- which after the split reads as a cash debit of voucher bonus that was
    -- never cash. The backfill used to fix only 'voucher:%' rows, so every
    -- account that had ever expired a voucher kept that phantom debit on the
    -- cash chain: its cash came out too low, and the first later write that
    -- synced a grant to cash left a paid-conservation hole that failed recharge
    -- fulfilment (2026-11-02 incident).
    -- Restating the cash leg as -nominal_paid makes it 0 for a pure-bonus
    -- voucher, and never more than what the customer actually paid for.
    SELECT t."billing_account_id",
           COALESCE(t."wallet_delta_usd", t."amount_usd") AS old_contrib,
           -e."nominal_paid_usd" AS new_contrib
    FROM "balance_transactions" t
    JOIN "balance_grant_expiries" e
      ON e."balance_transaction_id" = t."id"
    JOIN "balance_grants" g
      ON g."id" = e."balance_grant_id"
    WHERE t."type"::text = 'ADJUST'
      AND t."description" LIKE 'balance grant expired:%'
      AND t."wallet_delta_usd" IS NULL
      AND t."ledger_sequence" IS NOT NULL
      AND g."source" = 'VOUCHER'
      -- Unknown component split: leave the row alone rather than guess, so a
      -- missing audit split can never silently delete real cash.
      AND e."nominal_paid_usd" IS NOT NULL
      AND t."amount_usd" IS DISTINCT FROM -e."nominal_paid_usd"
  ) s
  GROUP BY s."billing_account_id";

  CREATE TEMP TABLE voucher_repair_ok ON COMMIT DROP AS
  SELECT d."billing_account_id", d.delta
  FROM voucher_cash_delta d
  JOIN "account_wallets" w ON w."billing_account_id" = d."billing_account_id"
  WHERE w."cash_usd" + d.delta >= 0;

  ALTER TABLE "balance_transactions" DISABLE TRIGGER USER;
  ALTER TABLE "account_wallets" DISABLE TRIGGER USER;

  UPDATE "balance_transactions" t
  SET "wallet_delta_usd" = 0
  FROM voucher_repair_ok ok
  WHERE t."billing_account_id" = ok."billing_account_id"
    AND t."type"::text = 'ADJUST'
    AND t."description" LIKE 'voucher:%'
    AND t."wallet_delta_usd" IS DISTINCT FROM 0;

  -- Same split, applied to the voucher-expiry leg. 'balance grant expired:%'
  -- rows are ADJUST rows as well, but the backfill above only knew the
  -- 'voucher:%' issuance form, so these kept the legacy whole-nominal cash leg.
  UPDATE "balance_transactions" t
  SET "wallet_delta_usd" = -e."nominal_paid_usd"
  FROM "balance_grant_expiries" e
  JOIN "balance_grants" g
    ON g."id" = e."balance_grant_id"
  JOIN voucher_repair_ok ok
    ON ok."billing_account_id" = e."billing_account_id"
  WHERE e."balance_transaction_id" = t."id"
    AND t."type"::text = 'ADJUST'
    AND t."description" LIKE 'balance grant expired:%'
    AND t."wallet_delta_usd" IS NULL
    AND g."source" = 'VOUCHER'
    AND e."nominal_paid_usd" IS NOT NULL
    AND t."amount_usd" IS DISTINCT FROM -e."nominal_paid_usd";

  UPDATE "balance_transactions" bt
  SET "wallet_delta_usd" = -COALESCE((
    SELECT SUM(a."amount_usd" - a."bonus_consumed_usd")
    FROM "balance_consumption_allocations" a
    WHERE a."balance_transaction_id" = bt."id"
      AND a."source" = 'BALANCE_GRANT'
  ), 0)
  FROM voucher_repair_ok ok
  WHERE bt."billing_account_id" = ok."billing_account_id"
    AND bt."type"::text = 'CONSUME'
    AND (
      EXISTS (
        SELECT 1 FROM "balance_consumption_allocations" a
        WHERE a."balance_transaction_id" = bt."id"
          AND a."source" = 'BALANCE_GRANT'
          AND a."bonus_consumed_usd" > 0
      )
      OR EXISTS (
        SELECT 1 FROM "balance_consumption_allocations" a
        WHERE a."balance_transaction_id" = bt."id"
          AND a."source" = 'UNRECONCILED_GRANT'
      )
    );

  UPDATE "account_wallets" w
  SET "cash_usd" = w."cash_usd" + ok.delta,
      "balance_usd" = w."balance_usd" + ok.delta
  FROM voucher_repair_ok ok
  WHERE w."billing_account_id" = ok."billing_account_id";

  UPDATE "balance_transactions" t
  SET "balance_after_usd" = w."balance_usd"
  FROM "account_wallets" w
  JOIN voucher_repair_ok ok ON ok."billing_account_id" = w."billing_account_id"
  WHERE t."billing_account_id" = w."billing_account_id"
    AND t."ledger_sequence" IS NOT NULL
    AND t."ledger_sequence" = (
      SELECT MAX(t2."ledger_sequence")
      FROM "balance_transactions" t2
      WHERE t2."billing_account_id" = t."billing_account_id"
        AND t2."ledger_sequence" IS NOT NULL
    );

  IF EXISTS (
    SELECT 1
    FROM voucher_repair_ok ok
    JOIN "account_wallets" w ON w."billing_account_id" = ok."billing_account_id"
    JOIN (
      SELECT t."billing_account_id",
             COALESCE(SUM(COALESCE(t."wallet_delta_usd", t."amount_usd")), 0) AS chain
      FROM "balance_transactions" t
      WHERE t."ledger_sequence" IS NOT NULL
      GROUP BY t."billing_account_id"
    ) c ON c."billing_account_id" = ok."billing_account_id"
    WHERE w."cash_usd" IS DISTINCT FROM c.chain
       OR w."balance_usd" IS DISTINCT FROM w."cash_usd" - w."arrears_usd"
       OR w."cash_usd" < 0
  ) THEN
    RAISE EXCEPTION 'voucher cash repair broke the cash chain';
  END IF;

  ALTER TABLE "balance_transactions" ENABLE TRIGGER USER;
  ALTER TABLE "account_wallets" ENABLE TRIGGER USER;
END
$$;

COMMIT;
