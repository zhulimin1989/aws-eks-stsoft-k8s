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
