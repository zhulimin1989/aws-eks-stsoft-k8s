-- Enterprise v3: a voucher grant that expires must not debit cash.
--
-- Problem this fixes (incident §7.8).
-- expireDueBalanceGrantsForAccountInTransaction debits the grant's full
-- nominal amount from account_wallets.cash_usd unconditionally:
--
--   cashUsd: { decrement: nominalAmountUsd }
--
-- A VOUCHER grant is paid_amount = 0, bonus_amount = full face value. Its
-- bonus was never part of cash_usd (20261027002100_voucher_bonus_outside_cash
-- removed it and the canonical validators exclude it). Debiting the full
-- nominal therefore removes cash that the voucher never contributed.
--
-- Measured on the UAT database before it was restored: 7 voucher expiries,
-- face value 889.9221093 USD, cash debited 889.9221093 USD, every one of them
-- with nominal_paid_usd = 0. The cash was taken from paid-in balance.
--
-- balance_grant_expiries already models this correctly. Its CHECK requires
--   nominal_amount_usd = wallet_debit_usd + unbacked_amount_usd
--   wallet_balance_after = wallet_balance_before - wallet_debit_usd
--   wallet_debit_usd = 0  =>  balance_transaction_id IS NULL
-- The unbacked_* columns exist precisely for value that was never cash; the
-- writer simply never used them.
--
-- So this migration corrects the accounting split only:
--   voucher expiry : wallet_debit = 0,  unbacked = full,  no cash transaction
--   other expiry   : wallet_debit = full, unbacked = 0,   cash transaction
--
-- CAUTION: the plpgsql edits below mutate assert_balance_grant_expiry_aggregate
-- in place. Every anchor is occurrence-guarded so a mismatch aborts the
-- migration instead of silently changing the wrong branch. This migration has
-- NOT been executed against a database; it must be rehearsed on an isolated
-- instance and the 7 known voucher expiries replayed before deploy.

-- ---------------------------------------------------------------------------
-- 1. A voucher expiry legitimately has no cash transaction.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  definition TEXT;
  occurrences INT;
  anchor TEXT;
  replacement TEXT;
BEGIN
  SELECT replace(pg_get_functiondef(
    'assert_balance_grant_expiry_aggregate(text,text,numeric,numeric,numeric,timestamp without time zone)'::regprocedure
  ), E'\r', '') INTO definition;

  anchor := $r$  IF NOT FOUND THEN
    RAISE EXCEPTION
      'balance grant expiry references missing transaction grant=% transaction=%',$r$;
  replacement := $r$  IF NOT FOUND AND grant_row."source" <> 'VOUCHER' THEN
    RAISE EXCEPTION
      'balance grant expiry references missing transaction grant=% transaction=%',$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, '')))
    / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'expiry transaction-required anchor count % (want 1)', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  -- -------------------------------------------------------------------------
  -- 2. Split wallet_debit / unbacked by grant source.
  -- -------------------------------------------------------------------------
  anchor := $r$    OR expiry_row."wallet_debit_usd" IS DISTINCT FROM expected_nominal_amount
    OR expiry_row."wallet_debit_paid_usd" IS DISTINCT FROM expected_nominal_paid
    OR expiry_row."wallet_debit_bonus_usd" IS DISTINCT FROM expected_nominal_bonus
    OR expiry_row."unbacked_amount_usd" <> 0
    OR expiry_row."unbacked_paid_usd" <> 0
    OR expiry_row."unbacked_bonus_usd" <> 0
    OR expiry_row."wallet_balance_after_usd"
      IS DISTINCT FROM expiry_row."wallet_balance_before_usd" - expected_nominal_amount$r$;
  replacement := $r$    OR expiry_row."wallet_debit_usd" IS DISTINCT FROM (
      CASE WHEN grant_row."source" = 'VOUCHER' THEN 0 ELSE expected_nominal_amount END
    )
    OR expiry_row."wallet_debit_paid_usd" IS DISTINCT FROM (
      CASE WHEN grant_row."source" = 'VOUCHER' THEN 0 ELSE expected_nominal_paid END
    )
    OR expiry_row."wallet_debit_bonus_usd" IS DISTINCT FROM (
      CASE WHEN grant_row."source" = 'VOUCHER' THEN 0 ELSE expected_nominal_bonus END
    )
    OR expiry_row."unbacked_amount_usd" <> (
      CASE WHEN grant_row."source" = 'VOUCHER' THEN expected_nominal_amount ELSE 0 END
    )
    OR expiry_row."unbacked_paid_usd" <> (
      CASE WHEN grant_row."source" = 'VOUCHER' THEN expected_nominal_paid ELSE 0 END
    )
    OR expiry_row."unbacked_bonus_usd" <> (
      CASE WHEN grant_row."source" = 'VOUCHER' THEN expected_nominal_bonus ELSE 0 END
    )
    OR expiry_row."wallet_balance_after_usd"
      IS DISTINCT FROM expiry_row."wallet_balance_before_usd"
        - (CASE WHEN grant_row."source" = 'VOUCHER' THEN 0 ELSE expected_nominal_amount END)$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, '')))
    / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'expiry debit-shape anchor count % (want 1)', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  -- -------------------------------------------------------------------------
  -- 3. The cash transaction shape only applies to cash-backed grants.
  -- -------------------------------------------------------------------------
  anchor := $r$    OR transaction_row."billing_account_id" IS DISTINCT FROM expiry_row."billing_account_id"
    OR transaction_row."user_id" IS DISTINCT FROM grant_row."user_id"
    OR transaction_row."tenant_id" IS DISTINCT FROM grant_row."tenant_id"
    OR transaction_row."product_id" IS DISTINCT FROM grant_row."product_id"
    OR transaction_row."order_id" IS DISTINCT FROM grant_row."order_id"
    OR transaction_row."type"::TEXT IS DISTINCT FROM 'ADJUST'
    OR (
      transaction_row."operation_key"
        IS DISTINCT FROM ('balance:grant-expiry:' || target_grant_id)
      AND NOT legacy_expiry_valid
    )
    OR transaction_row."description"
      IS DISTINCT FROM ('balance grant expired:' || target_grant_id)
    OR transaction_row."amount_usd" IS DISTINCT FROM -expected_nominal_amount
    OR transaction_row."balance_after_usd"
      IS DISTINCT FROM expiry_row."wallet_balance_after_usd"
    OR transaction_row."ledger_sequence" IS NULL
    OR (
      transaction_row."ledger_sequence" <= 0
      AND NOT legacy_expiry_valid
    )
    OR transaction_row."created_at" IS DISTINCT FROM expiry_row."created_at"$r$;
  replacement := $r$    OR (grant_row."source" = 'VOUCHER' AND (
      expiry_row."balance_transaction_id" IS NOT NULL
    ))
    OR (grant_row."source" <> 'VOUCHER' AND (
      transaction_row."billing_account_id" IS DISTINCT FROM expiry_row."billing_account_id"
      OR transaction_row."user_id" IS DISTINCT FROM grant_row."user_id"
      OR transaction_row."tenant_id" IS DISTINCT FROM grant_row."tenant_id"
      OR transaction_row."product_id" IS DISTINCT FROM grant_row."product_id"
      OR transaction_row."order_id" IS DISTINCT FROM grant_row."order_id"
      OR transaction_row."type"::TEXT IS DISTINCT FROM 'ADJUST'
      OR (
        transaction_row."operation_key"
          IS DISTINCT FROM ('balance:grant-expiry:' || target_grant_id)
        AND NOT legacy_expiry_valid
      )
      OR transaction_row."description"
        IS DISTINCT FROM ('balance grant expired:' || target_grant_id)
      OR transaction_row."amount_usd" IS DISTINCT FROM -expected_nominal_amount
      OR transaction_row."balance_after_usd"
        IS DISTINCT FROM expiry_row."wallet_balance_after_usd"
      OR transaction_row."ledger_sequence" IS NULL
      OR (
        transaction_row."ledger_sequence" <= 0
        AND NOT legacy_expiry_valid
      )
      OR transaction_row."created_at" IS DISTINCT FROM expiry_row."created_at"
    ))$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, '')))
    / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'expiry transaction-shape anchor count % (want 1)', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  -- -------------------------------------------------------------------------
  -- 4. The cash-chain predecessor edge only exists for cash-backed grants.
  -- -------------------------------------------------------------------------
  anchor := $r$  IF (
    transaction_row."wallet_delta_usd" IS NULL
    OR transaction_row."wallet_delta_usd"
      IS NOT DISTINCT FROM transaction_row."amount_usd"
  )
    AND transaction_row."balance_after_usd" - transaction_row."amount_usd"
      IS DISTINCT FROM predecessor_balance$r$;
  replacement := $r$  IF grant_row."source" <> 'VOUCHER' AND (
    (
      transaction_row."wallet_delta_usd" IS NULL
      OR transaction_row."wallet_delta_usd"
        IS NOT DISTINCT FROM transaction_row."amount_usd"
    )
      AND transaction_row."balance_after_usd" - transaction_row."amount_usd"
        IS DISTINCT FROM predecessor_balance
  )$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');
  occurrences := (length(definition) - length(replace(definition, anchor, '')))
    / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'expiry predecessor-edge anchor count % (want 1)', occurrences;
  END IF;
  definition := replace(definition, anchor, replacement);

  EXECUTE definition;
END
$$;

-- ---------------------------------------------------------------------------
-- 5. A cashless expiry is a grant-only mutation: no cash transaction may
--    accompany a zero wallet debit, and the unbacked split must add up.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'balance_grant_expiries_cashless_has_no_transaction_check'
      AND conrelid = 'balance_grant_expiries'::regclass
  ) THEN
    ALTER TABLE "balance_grant_expiries"
      ADD CONSTRAINT "balance_grant_expiries_cashless_has_no_transaction_check" CHECK (
        "wallet_debit_usd" > 0 OR "balance_transaction_id" IS NULL
      ) NOT VALID;
  END IF;
END
$$;

ALTER TABLE "balance_grant_expiries"
  VALIDATE CONSTRAINT "balance_grant_expiries_cashless_has_no_transaction_check";
