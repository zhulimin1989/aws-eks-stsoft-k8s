-- Voucher expiry cash-leg restore (ADR-0023 leftover, 20261027002100 backfill gap).
--
-- WHAT WENT WRONG
--   Before v3 the wallet held cash + voucher bonus, so expiring a VOUCHER grant
--   correctly debited the whole nominal amount and wrote an ADJUST row with
--   "wallet_delta_usd" NULL (legacy "cash impact == amount" convention).
--   20261027002100 redefined account_wallets.cash_usd as pure cash and rebuilt
--   it from SUM(COALESCE(wallet_delta_usd, amount_usd)). Its backfill only
--   neutralised rows with description LIKE 'voucher:%', so the expiring row
--   'balance grant expired:%' stayed on the cash chain as a real cash debit.
--
--   Consequence: 0.999609 of paid-in cash silently vanished from grant
--   4569bddb (a RECHARGE grant). The wallet stayed self-consistent, so the
--   migration's own "wallet == chain" tail check passed, but the cross-check
--   paid = remaining + allocated + expired stopped holding. The first recharge
--   fulfilment afterwards took the normal write path, ran the full canonical
--   validator, and rolled back with a paid/bonus conservation violation.
--
-- WHY THIS FILE APPENDS INSTEAD OF EDITING
--   The offending row 4a53092d is permanently immutable: an
--   account-level balance_grant_expiries audit row references it, so
--   balance_transactions_expiry_audit_immutable and
--   balance_transactions_append_only both reject any UPDATE - unconditionally,
--   for every role. The audit row itself is append-only too. Rewriting history
--   would require DISABLE TRIGGER USER, which is exactly the blindness that let
--   this defect survive. So the correction is a *new* compensating ADJUST row,
--   and every guard stays armed and active during this migration.
--
-- INTENDED FINAL STATE (single account, single grant)
--   wallet.cash_usd / balance_usd          3.453081 -> 4.452690
--   cash chain SUM(...)                    3.453081 -> 4.452690
--   grant 4569bddb remaining_paid/amount   3.453081 -> 4.452690
--   paid = remaining + allocated + expired 5 = 4.452690 + 0.547310 + 0
--
-- SAFETY
--   * Idempotent: if the compensating row already exists the block returns.
--   * Every precondition is asserted; on any mismatch this RAISES and the
--     whole migration rolls back. It can never touch a different account.
--   * No trigger is disabled and no history row is rewritten.
--   * The tail is verified exactly as the online guard does it: all DEFERRABLE
--     constraint triggers are forced IMMEDIATE before commit, and the
--     paid/bonus conservation equation is re-evaluated for the target grant.
--
-- KNOWN REMAINING DEBT (deliberately not touched here)
--   balance_grant_expiries 5ac24c38 for grant 6cb6c5fd still records the v2
--   split (wallet_debit_usd = 0.999609, unbacked = 0). Under v3 semantics a
--   VOUCHER expiry should carry wallet_debit_usd = 0 and
--   unbacked = nominal. That row is append-only, and rewriting it would require
--   also relaxing assert_balance_grant_expiry_aggregate, so it is left as-is.
--   It is inert for online writes because the grant is already expired and is
--   never updated again; it only matters if that grant row is ever touched.

DO $voucher_expiry_restore$
DECLARE
  v_account      CONSTANT TEXT    := 'ba_personal_652a3519-1fa8-40ec-9a3c-0d6417f60b73';
  v_grant        CONSTANT TEXT    := '4569bddb-61cf-4dd5-bc5b-6fa46d3190ab';
  v_expiry_grant CONSTANT TEXT    := '6cb6c5fd-324d-4585-a118-b3009bd51c77';
  v_bad_txn      CONSTANT TEXT    := '4a53092d-5d98-46de-bf93-f6f5195c01a1';
  v_leak         CONSTANT NUMERIC := 0.999609;
  v_expected     CONSTANT NUMERIC := 4.452690;
  v_opkey        TEXT;
  v_financial_now TEXT;

  r_wallet    RECORD;
  r_bad_txn   RECORD;
  r_expiry    RECORD;
  r_grant     RECORD;
  w_updated   INTEGER;
  v_allocated NUMERIC;
  v_expired   NUMERIC;
BEGIN
  v_opkey := 'balance:voucher-expiry-cash-restore:' || v_expiry_grant;

  -- ---------------------------------------------------------------- idempotent
  IF EXISTS (
    SELECT 1 FROM "balance_transactions" WHERE "operation_key" = v_opkey
  ) THEN
    RAISE NOTICE 'voucher expiry cash restore already applied for %, skipping', v_account;
    RETURN;
  END IF;

  -- ------------------------------------------------------- account precondition
  SELECT account."balance_grant_ledger_status" AS ledger_status,
         account."balance_grant_ledger_version" AS ledger_version,
         account."balance_grant_ledger_hash"    AS ledger_hash,
         account."balance_grant_ledger_dirty_reason" AS dirty_reason,
         wallet."cash_usd"    AS cash_usd,
         wallet."balance_usd" AS balance_usd,
         wallet."arrears_usd" AS arrears_usd
    INTO r_wallet
  FROM "billing_accounts" account
  JOIN "account_wallets" wallet
    ON wallet."billing_account_id" = account."id"
  WHERE account."id" = v_account;

  IF NOT FOUND THEN
    -- This repair is scoped to one database-verified account. Environments that
    -- never carried the damage (uat, local, fresh installs) must not fail their
    -- deploy because the row is absent; they simply have nothing to fix.
    RAISE NOTICE 'voucher expiry restore: account % not present, nothing to repair', v_account;
    RETURN;
  END IF;
  IF r_wallet.ledger_status IS DISTINCT FROM 'RECONCILED_V2'
     OR r_wallet.ledger_version IS DISTINCT FROM 2
     OR r_wallet.ledger_hash IS NULL
     OR r_wallet.dirty_reason IS NOT NULL THEN
    RAISE EXCEPTION
      'voucher expiry restore: account % ledger is % v% (dirty=%) - refusing',
      v_account, COALESCE(r_wallet.ledger_status,'MISSING'),
      COALESCE(r_wallet.ledger_version::TEXT,'MISSING'),
      COALESCE(r_wallet.dirty_reason,'none')
      USING ERRCODE = '23514';
  END IF;

  -- The wallet must be exactly at the pre-repair value. Anything else means the
  -- account moved since triage and the evidence no longer applies.
  IF r_wallet.cash_usd IS DISTINCT FROM (v_expected - v_leak)
     OR r_wallet.balance_usd IS DISTINCT FROM (v_expected - v_leak)
     OR r_wallet.arrears_usd IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION
      'voucher expiry restore: unexpected wallet cash=% balance=% arrears=% (expected %/0)',
      r_wallet.cash_usd, r_wallet.balance_usd, r_wallet.arrears_usd,
      (v_expected - v_leak)
      USING ERRCODE = '23514';
  END IF;

  -- --------------------------------------------------------- broken row evidence
  SELECT transaction_row."type"::TEXT        AS txn_type,
         transaction_row."amount_usd"        AS amount_usd,
         transaction_row."wallet_delta_usd"  AS wallet_delta_usd,
         transaction_row."operation_key"     AS operation_key,
         transaction_row."billing_account_id" AS billing_account_id
    INTO r_bad_txn
  FROM "balance_transactions" transaction_row
  WHERE transaction_row."id" = v_bad_txn;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'voucher expiry restore: expired ADJUST % not found', v_bad_txn
      USING ERRCODE = '23514';
  END IF;
  IF r_bad_txn.billing_account_id IS DISTINCT FROM v_account
     OR r_bad_txn.txn_type IS DISTINCT FROM 'ADJUST'
     OR r_bad_txn.amount_usd IS DISTINCT FROM -v_leak
     OR r_bad_txn.wallet_delta_usd IS NOT NULL
     OR r_bad_txn.operation_key IS DISTINCT FROM ('balance:grant-expiry:' || v_expiry_grant) THEN
    RAISE EXCEPTION
      'voucher expiry restore: % is not the expected legacy voucher-expiry debit '
      '(account=% type=% amount=% wallet_delta=% opkey=%)',
      v_bad_txn, r_bad_txn.billing_account_id, r_bad_txn.txn_type,
      r_bad_txn.amount_usd, COALESCE(r_bad_txn.wallet_delta_usd::TEXT,'NULL'),
      COALESCE(r_bad_txn.operation_key,'NULL')
      USING ERRCODE = '23514';
  END IF;

  -- The expiry audit must prove the nominal was pure voucher bonus (paid = 0).
  SELECT expiry."wallet_debit_usd"   AS wallet_debit_usd,
         expiry."unbacked_amount_usd" AS unbacked_amount_usd,
         expiry."nominal_paid_usd"    AS nominal_paid_usd,
         expiry."nominal_bonus_usd"   AS nominal_bonus_usd
    INTO r_expiry
  FROM "balance_grant_expiries" expiry
  WHERE expiry."balance_grant_id" = v_expiry_grant
    AND expiry."balance_transaction_id" = v_bad_txn;

  IF NOT FOUND THEN
    RAISE EXCEPTION
      'voucher expiry restore: no expiry audit links grant % to transaction %',
      v_expiry_grant, v_bad_txn
      USING ERRCODE = '23514';
  END IF;
  IF r_expiry.nominal_paid_usd IS DISTINCT FROM 0
     OR r_expiry.nominal_bonus_usd IS DISTINCT FROM v_leak
     OR r_expiry.wallet_debit_usd IS DISTINCT FROM v_leak THEN
    RAISE EXCEPTION
      'voucher expiry restore: expiry audit does not describe a pure-bonus voucher '
      '(nominal_paid=% nominal_bonus=% wallet_debit=%)',
      r_expiry.nominal_paid_usd, r_expiry.nominal_bonus_usd, r_expiry.wallet_debit_usd
      USING ERRCODE = '23514';
  END IF;

  -- ------------------------------------------------ which grant absorbed the loss
  -- The lost cash landed on the account's live RECHARGE grant, shrinking its
  -- remaining paid component while its allocations never moved.
  SELECT grant_row."source"                   AS source,
         grant_row."paid_amount_usd"          AS paid_amount_usd,
         grant_row."bonus_amount_usd"         AS bonus_amount_usd,
         grant_row."granted_amount_usd"       AS granted_amount_usd,
         grant_row."remaining_amount_usd"     AS remaining_amount_usd,
         grant_row."remaining_paid_amount_usd" AS remaining_paid_amount_usd,
         grant_row."is_expired"               AS is_expired
    INTO r_grant
  FROM "balance_grants" grant_row
  WHERE grant_row."id" = v_grant
    AND grant_row."billing_account_id" = v_account;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'voucher expiry restore: grant % not found on %', v_grant, v_account
      USING ERRCODE = '23514';
  END IF;
  IF r_grant.source IS DISTINCT FROM 'RECHARGE'
     OR r_grant.is_expired
     OR r_grant.bonus_amount_usd IS DISTINCT FROM 0
     OR r_grant.paid_amount_usd IS DISTINCT FROM r_grant.granted_amount_usd
     OR r_grant.remaining_paid_amount_usd IS DISTINCT FROM (v_expected - v_leak)
     OR r_grant.remaining_amount_usd IS DISTINCT FROM (v_expected - v_leak) THEN
    RAISE EXCEPTION
      'voucher expiry restore: grant % is not the expected damaged RECHARGE grant '
      '(source=% expired=% paid=% granted=% bonus=% remaining_paid=% remaining=%)',
      v_grant, r_grant.source, r_grant.is_expired, r_grant.paid_amount_usd,
      r_grant.granted_amount_usd, r_grant.bonus_amount_usd,
      r_grant.remaining_paid_amount_usd, r_grant.remaining_amount_usd
      USING ERRCODE = '23514';
  END IF;

  -- Prove the hole is exactly v_leak and not something larger.
  SELECT COALESCE(SUM(allocation."recognized_revenue_usd"), 0),
         COALESCE((SELECT exp."nominal_paid_usd" FROM "balance_grant_expiries" exp
                    WHERE exp."balance_grant_id" = v_grant), 0)
    INTO v_allocated, v_expired
  FROM "balance_consumption_allocations" allocation
  WHERE allocation."balance_grant_id" = v_grant
    AND allocation."source" = 'BALANCE_GRANT';

  IF r_grant.paid_amount_usd
     IS DISTINCT FROM (r_grant.remaining_paid_amount_usd + v_allocated + v_expired + v_leak) THEN
    RAISE EXCEPTION
      'voucher expiry restore: grant % hole is % not % (paid=% remaining_paid=% allocated=% expired=%)',
      v_grant,
      (r_grant.paid_amount_usd - r_grant.remaining_paid_amount_usd - v_allocated - v_expired),
      v_leak, r_grant.paid_amount_usd, r_grant.remaining_paid_amount_usd,
      v_allocated, v_expired
      USING ERRCODE = '23514';
  END IF;

  -- ------------------------------------------------------- locked writer clock
  -- assert_clean_account_wallet_canonical_deferred refuses any wallet balance
  -- change that is not accompanied by one immutable writer instant. This is the
  -- same setting every online v2 writer publishes after taking its locks.
  v_financial_now := to_char((now() AT TIME ZONE 'UTC'), 'YYYY-MM-DD HH24:MI:SS.MS');
  PERFORM set_config('billing.balance_financial_now', v_financial_now, true);

  -- ------------------------------------------------------------------ 1) wallet
  -- The cash chain guard compares chain + delta against the locked wallet, so
  -- the wallet has to move before the new row is appended.
  UPDATE "account_wallets"
     SET "cash_usd"    = "cash_usd" + v_leak,
         "balance_usd" = "balance_usd" + v_leak
   WHERE "billing_account_id" = v_account
     AND "cash_usd" = (v_expected - v_leak);
  GET DIAGNOSTICS w_updated = ROW_COUNT;
  IF w_updated <> 1 THEN
    RAISE EXCEPTION 'voucher expiry restore: wallet update matched % rows', w_updated
      USING ERRCODE = '23514';
  END IF;

  -- ---------------------------------------------- 2) compensating ADJUST (append)
  -- wallet_delta_usd is set explicitly to the cash amount: this is a genuine
  -- cash movement, unlike the legacy expiry row it compensates.
  INSERT INTO "balance_transactions" (
    "id", "user_id", "tenant_id", "billing_account_id", "type",
    "amount_usd", "wallet_delta_usd", "balance_after_usd",
    "description", "operation_key", "created_at"
  )
  SELECT gen_random_uuid()::TEXT,
         grant_row."user_id",
         grant_row."tenant_id",
         grant_row."billing_account_id",
         'ADJUST'::"TransactionType",
         v_leak,
         v_leak,
         wallet."balance_usd",
         'voucher expiry cash restore:' || v_expiry_grant,
         v_opkey,
         now()
  FROM "balance_grants" grant_row
  JOIN "account_wallets" wallet
    ON wallet."billing_account_id" = grant_row."billing_account_id"
  WHERE grant_row."id" = v_grant;

  -- --------------------------------------------------------------- 3) grant cash leg
  -- Restore the paid component that was never spent. bonus stays 0, so the
  -- component identity remaining = remaining_paid + remaining_bonus still holds.
  UPDATE "balance_grants"
     SET "remaining_paid_amount_usd" = "remaining_paid_amount_usd" + v_leak,
         "remaining_amount_usd"      = "remaining_amount_usd" + v_leak
   WHERE "id" = v_grant
     AND "billing_account_id" = v_account
     AND "remaining_paid_amount_usd" = (v_expected - v_leak);
  GET DIAGNOSTICS w_updated = ROW_COUNT;
  IF w_updated <> 1 THEN
    RAISE EXCEPTION 'voucher expiry restore: grant update matched % rows', w_updated
      USING ERRCODE = '23514';
  END IF;

  RAISE NOTICE 'voucher expiry cash restore applied for account=% grant=% amount=% at %',
    v_account, v_grant, v_leak, v_financial_now;

  -- Marks this session as "the run that actually moved the money", so the
  -- verification block can apply absolute acceptance values. A later idempotent
  -- re-run leaves this unset and is verified structurally instead.
  PERFORM set_config('billing.voucher_restore_applied', '1', true);
END
$voucher_expiry_restore$;

-- Force every DEFERRABLE constraint trigger (canonical validator, wallet tail,
-- grant funding aggregate) to evaluate here, inside the migration transaction,
-- instead of at COMMIT. A guard rejection must abort the migration loudly.
SET CONSTRAINTS ALL IMMEDIATE;

-- Cross-check ("他洽"), not just self-consistency: prove the paid/bonus
-- conservation equation the online validator uses, plus the wallet/chain/tail
-- agreement the original migration only half-checked.
DO $voucher_expiry_verify$
DECLARE
  v_account  CONSTANT TEXT    := 'ba_personal_652a3519-1fa8-40ec-9a3c-0d6417f60b73';
  v_grant    CONSTANT TEXT    := '4569bddb-61cf-4dd5-bc5b-6fa46d3190ab';
  v_expected CONSTANT NUMERIC := 4.452690;

  v_cash    NUMERIC;
  v_balance NUMERIC;
  v_arrears NUMERIC;
  v_chain   NUMERIC;
  v_tail    NUMERIC;
  v_paid    NUMERIC;
  v_rem     NUMERIC;
  v_rem_paid NUMERIC;
  v_alloc   NUMERIC;
  v_expired NUMERIC;
  v_rows    INTEGER;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM "account_wallets" WHERE "billing_account_id" = v_account
  ) THEN
    RAISE NOTICE 'voucher expiry restore verify: account % not present, skipped', v_account;
    RETURN;
  END IF;

  SELECT wallet."cash_usd" AS cash_usd,
         wallet."balance_usd" AS balance_usd,
         wallet."arrears_usd" AS arrears_usd
    INTO v_cash, v_balance, v_arrears
  FROM "account_wallets" wallet
  WHERE wallet."billing_account_id" = v_account;

  SELECT COALESCE(SUM(COALESCE(transaction_row."wallet_delta_usd",
                               transaction_row."amount_usd")), 0)
    INTO v_chain
  FROM "balance_transactions" transaction_row
  WHERE transaction_row."billing_account_id" = v_account
    AND transaction_row."ledger_sequence" IS NOT NULL;

  SELECT transaction_row."balance_after_usd" INTO v_tail
  FROM "balance_transactions" transaction_row
  WHERE transaction_row."billing_account_id" = v_account
  ORDER BY transaction_row."ledger_sequence" DESC
  LIMIT 1;
  v_tail := COALESCE(v_tail, 0);

  -- Structural invariants: true whenever the ledger is intact, regardless of
  -- how much spending happened after the repair.
  IF v_cash IS DISTINCT FROM v_chain
     OR v_balance IS DISTINCT FROM (v_cash - v_arrears)
     OR v_tail IS DISTINCT FROM v_balance THEN
    RAISE EXCEPTION
      'voucher expiry restore verify: ledger inconsistent cash=% balance=% arrears=% chain=% tail=%',
      v_cash, v_balance, v_arrears, v_chain, v_tail
      USING ERRCODE = '23514';
  END IF;

  -- Absolute acceptance values only apply to the run that actually moved the
  -- money. An idempotent re-run may legitimately sit behind later spending.
  IF current_setting('billing.voucher_restore_applied', true) = '1' THEN
    IF v_cash IS DISTINCT FROM v_expected
       OR v_balance IS DISTINCT FROM v_expected
       OR v_arrears IS DISTINCT FROM 0
       OR v_chain IS DISTINCT FROM v_expected
       OR v_tail IS DISTINCT FROM v_expected THEN
      RAISE EXCEPTION
        'voucher expiry restore verify: wallet cash=% balance=% arrears=% chain=% tail=% (expected %)',
        v_cash, v_balance, v_arrears, v_chain, v_tail, v_expected
        USING ERRCODE = '23514';
    END IF;
  END IF;

  SELECT grant_row."paid_amount_usd"            AS paid,
         grant_row."remaining_amount_usd"       AS remaining,
         grant_row."remaining_paid_amount_usd"  AS remaining_paid
    INTO v_paid, v_rem, v_rem_paid
  FROM "balance_grants" grant_row
  WHERE grant_row."id" = v_grant;

  SELECT COALESCE(SUM(allocation."recognized_revenue_usd"), 0)
    INTO v_alloc
  FROM "balance_consumption_allocations" allocation
  WHERE allocation."balance_grant_id" = v_grant
    AND allocation."source" = 'BALANCE_GRANT';

  SELECT COALESCE(exp."nominal_paid_usd", 0)
    INTO v_expired
  FROM (SELECT 1) dummy
  LEFT JOIN "balance_grant_expiries" exp
    ON exp."balance_grant_id" = v_grant;

  -- The equation the recharge fulfilment guard enforces.
  IF v_paid IS DISTINCT FROM (v_rem_paid + v_alloc + v_expired) THEN
    RAISE EXCEPTION
      'voucher expiry restore verify: grant % conservation broken '
      'paid=% remaining_paid=% allocated=% expired=% delta=%',
      v_grant, v_paid, v_rem_paid, v_alloc, v_expired,
      (v_paid - v_rem_paid - v_alloc - v_expired)
      USING ERRCODE = '23514';
  END IF;

  IF v_rem IS DISTINCT FROM v_rem_paid THEN
    RAISE EXCEPTION
      'voucher expiry restore verify: grant % component identity broken remaining=% remaining_paid=%',
      v_grant, v_rem, v_rem_paid
      USING ERRCODE = '23514';
  END IF;

  IF current_setting('billing.voucher_restore_applied', true) = '1'
     AND v_rem IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION
      'voucher expiry restore verify: grant % remaining=% remaining_paid=% (expected %)',
      v_grant, v_rem, v_rem_paid, v_expected
      USING ERRCODE = '23514';
  END IF;

  SELECT COUNT(*) INTO v_rows
  FROM "balance_transactions"
  WHERE "operation_key" = 'balance:voucher-expiry-cash-restore:6cb6c5fd-324d-4585-a118-b3009bd51c77';
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'voucher expiry restore verify: % compensating rows exist', v_rows
      USING ERRCODE = '23514';
  END IF;

  RAISE NOTICE 'voucher expiry cash restore verified: cash=chain=tail=% paid conserved', v_expected;
END
$voucher_expiry_verify$;
