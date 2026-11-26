-- ADR-0023: teach CLEAN promotion's remaining net-ledger proofs the gross cash chain.
--
-- 00300/02100 updated deferred + promotion cash/arrears asserts. CLEAN
-- promotion still died on four leftovers:
--   1. unique_wallet_path net after-amount chain
--   2. replay GREATEST(-before,0) hole-fill
--   3. promotion consume "exactly one debt allocation" + allocation-required
--      settlement rows (v3 splits credit FIFO; BILL_DEBIT residuals have
--      no allocation)
--   4. promotion active-grant window used reconciled_at instead of
--      billing.balance_financial_now (post-reconcile grants look absent)
-- Those still reject v3 rows where economic amount <> cash delta.
--
-- All three functions are replaced wholesale with $function$ (same as
-- 00400). Verify is a DO $$ fingerprint check (same as 01300/02100).
-- Do not pg_get_functiondef-patch them.

CREATE OR REPLACE FUNCTION public.assert_balance_transaction_unique_wallet_path(target_account_id text, expected_wallet numeric)
 RETURNS text[]
 LANGUAGE plpgsql
AS $function$
DECLARE
  invalid_sequence_count BIGINT;
  legacy_count BIGINT;
  running_net NUMERIC := 0;
  running_cash NUMERIC := 0;
  cash_delta NUMERIC;
  wallet_cash NUMERIC;
  wallet_arrears NUMERIC;
  path_ids TEXT[] := ARRAY[]::TEXT[];
  transaction_row RECORD;
BEGIN
  SELECT wallet."cash_usd", wallet."arrears_usd"
    INTO wallet_cash, wallet_arrears
  FROM "account_wallets" wallet
  WHERE wallet."billing_account_id" = target_account_id;

  IF NOT EXISTS (
    SELECT 1
    FROM "balance_transactions"
    WHERE "billing_account_id" = target_account_id
  ) THEN
    IF expected_wallet <> 0 THEN
      RAISE EXCEPTION 'empty balance transaction path does not reach wallet account=% wallet=%',
        target_account_id, expected_wallet USING ERRCODE = '23514';
    END IF;
    IF COALESCE(wallet_cash, 0) <> 0 THEN
      RAISE EXCEPTION 'empty balance transaction path does not reach cash account=% cash=%',
        target_account_id, wallet_cash USING ERRCODE = '23514';
    END IF;
    RETURN ARRAY[]::TEXT[];
  END IF;

  SELECT COUNT(*) FILTER (WHERE "ledger_sequence" < 0)
    INTO legacy_count
  FROM "balance_transactions"
  WHERE "billing_account_id" = target_account_id;

  WITH sequenced AS (
    SELECT sequenced_transaction."id",
      sequenced_transaction."ledger_sequence",
      ROW_NUMBER() OVER (ORDER BY sequenced_transaction."ledger_sequence") AS sequence_position
    FROM "balance_transactions" sequenced_transaction
    WHERE sequenced_transaction."billing_account_id" = target_account_id
  )
  SELECT COUNT(*) INTO invalid_sequence_count
  FROM sequenced
  WHERE "ledger_sequence" IS NULL
    OR "ledger_sequence" = 0
    OR (
      "ledger_sequence" < 0
      AND "ledger_sequence" <> sequence_position - legacy_count - 1
    );
  IF invalid_sequence_count <> 0 THEN
    RAISE EXCEPTION
      'balance transaction ledger sequence invalid account=% invalid=% legacy=%',
      target_account_id,
      invalid_sequence_count,
      legacy_count
      USING ERRCODE = '23514';
  END IF;

  FOR transaction_row IN
    SELECT *
    FROM "balance_transactions"
    WHERE "billing_account_id" = target_account_id
    ORDER BY "ledger_sequence"
  LOOP
    cash_delta := COALESCE(
      transaction_row."wallet_delta_usd",
      transaction_row."amount_usd"
    );
    -- Legacy net rows keep after-amount connectivity. Gross rows (cash impact
    -- differs from the economic amount) cannot: credit consume and voucher
    -- issuance leave net after disconnected from amount_usd.
    IF transaction_row."wallet_delta_usd" IS NULL
      OR transaction_row."wallet_delta_usd"
        IS NOT DISTINCT FROM transaction_row."amount_usd"
    THEN
      IF transaction_row."balance_after_usd" - transaction_row."amount_usd"
        IS DISTINCT FROM running_net
      THEN
        RAISE EXCEPTION
          'balance transaction sequenced wallet path is disconnected account=% transaction=% expected_before=% actual_before=% sequence=%',
          target_account_id,
          transaction_row."id",
          running_net,
          transaction_row."balance_after_usd" - transaction_row."amount_usd",
          transaction_row."ledger_sequence"
          USING ERRCODE = '23514';
      END IF;
    END IF;
    running_net := transaction_row."balance_after_usd";
    running_cash := running_cash + cash_delta;
    path_ids := array_append(path_ids, transaction_row."id");
  END LOOP;

  IF running_net IS DISTINCT FROM expected_wallet THEN
    RAISE EXCEPTION
      'balance transaction sequenced wallet path does not reach wallet account=% replay=% wallet=%',
      target_account_id,
      running_net,
      expected_wallet
      USING ERRCODE = '23514';
  END IF;
  IF wallet_cash IS NOT NULL
    AND running_cash IS DISTINCT FROM wallet_cash
  THEN
    RAISE EXCEPTION
      'balance transaction sequenced cash path does not reach wallet account=% replay_cash=% wallet_cash=%',
      target_account_id,
      running_cash,
      wallet_cash
      USING ERRCODE = '23514';
  END IF;
  IF wallet_cash IS NOT NULL
    AND wallet_arrears IS NOT NULL
    AND running_net IS DISTINCT FROM wallet_cash - wallet_arrears
  THEN
    RAISE EXCEPTION
      'balance transaction sequenced net mirror mismatch account=% net=% cash=% arrears=%',
      target_account_id,
      running_net,
      wallet_cash,
      wallet_arrears
      USING ERRCODE = '23514';
  END IF;
  RETURN path_ids;
END
$function$;

CREATE OR REPLACE FUNCTION public.assert_balance_ledger_canonical_replay(target_account_id text, target_account_type text, expected_debt_source text, expected_settlement_mode text, target_run_id text, wallet_path_ids text[])
 RETURNS void
 LANGUAGE plpgsql
AS $function$
DECLARE
  path_entry RECORD;
  transaction_row RECORD;
  allocation_row RECORD;
  grant_state RECORD;
  debt_state RECORD;
  candidate_count BIGINT;
  candidate_grant_id TEXT;
  candidate_nature TEXT;
  before_usd NUMERIC;
  hole_fill_usd NUMERIC;
  consumable_usd NUMERIC;
  remaining_hole_usd NUMERIC;
  applied_usd NUMERIC;
  available_usd NUMERIC;
  expected_paid_usd NUMERIC;
  expected_bonus_usd NUMERIC;
  expected_discount_rate NUMERIC;
  current_discount_rate NUMERIC;
  minimum_paid_usd NUMERIC;
  maximum_paid_usd NUMERIC;
  expected_repayment_id TEXT;
  bundled_repayment_count BIGINT;
  bundled_repayment_id TEXT;
  debt_position BIGINT := 0;
  settlement_position BIGINT := 0;
  invalid_grant_state_count BIGINT;
  invalid_debt_state_count BIGINT;
  settlement_difference_count BIGINT;
  invalid_settlement_link_count BIGINT := 0;
  expiry_row RECORD;
  settlement_row RECORD;
BEGIN
  CREATE TEMP TABLE IF NOT EXISTS "balance_ledger_replay_grant_state" (
    grant_id TEXT PRIMARY KEY,
    paid_remaining_usd NUMERIC NOT NULL,
    bonus_remaining_usd NUMERIC NOT NULL
  ) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS "balance_ledger_replay_debt_state" (
    allocation_id TEXT PRIMARY KEY,
    debt_position BIGINT NOT NULL,
    remaining_usd NUMERIC NOT NULL,
    paid_usd NUMERIC NOT NULL,
    bonus_usd NUMERIC NOT NULL,
    write_down_usd NUMERIC NOT NULL DEFAULT 0
  ) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS "balance_ledger_replay_funding_candidates" (
    funding_id TEXT NOT NULL,
    grant_id TEXT,
    nature TEXT NOT NULL
  ) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS "balance_ledger_replay_expected_settlements" (
    settlement_position BIGINT NOT NULL,
    allocation_id TEXT NOT NULL,
    repayment_transaction_id TEXT NOT NULL,
    balance_grant_id TEXT,
    amount_usd NUMERIC NOT NULL,
    paid_usd NUMERIC NOT NULL,
    bonus_usd NUMERIC NOT NULL
  ) ON COMMIT DROP;
  TRUNCATE TABLE
    pg_temp."balance_ledger_replay_grant_state",
    pg_temp."balance_ledger_replay_debt_state",
    pg_temp."balance_ledger_replay_funding_candidates",
    pg_temp."balance_ledger_replay_expected_settlements";
  INSERT INTO pg_temp."balance_ledger_replay_grant_state"(
    grant_id, paid_remaining_usd, bonus_remaining_usd
  )
  SELECT "id", 0, 0
  FROM "balance_grants"
  WHERE "billing_account_id" = target_account_id;
  INSERT INTO pg_temp."balance_ledger_replay_funding_candidates"(
    funding_id, grant_id, nature
  )
  SELECT funding_id, grant_id, nature
  FROM "balance_funding_candidates"(target_account_id, target_account_type);
  FOR path_entry IN
    SELECT entry.transaction_id, entry.path_position
    FROM unnest(wallet_path_ids) WITH ORDINALITY
      AS entry(transaction_id, path_position)
    ORDER BY entry.path_position
  LOOP
    SELECT * INTO STRICT transaction_row
    FROM "balance_transactions"
    WHERE "id" = path_entry.transaction_id
      AND "billing_account_id" = target_account_id;
    before_usd := transaction_row."balance_after_usd" - transaction_row."amount_usd";
    IF transaction_row."amount_usd" > 0
      AND transaction_row."type"::TEXT <> 'DEBT_REPAYMENT'
    THEN
      SELECT COUNT(*), MIN(candidate.grant_id), MIN(candidate.nature)
      INTO candidate_count, candidate_grant_id, candidate_nature
      FROM pg_temp."balance_ledger_replay_funding_candidates" candidate
      WHERE candidate.funding_id = transaction_row."id";
      IF candidate_count <> 1 THEN
        RAISE EXCEPTION
          'balance canonical replay funding classifier invalid account=% transaction=% candidates=%',
          target_account_id, transaction_row."id", candidate_count
          USING ERRCODE = '23514';
      END IF;
      -- ADR-0023: voucher/bonus never fills debt. Gross rows fill debt by
      -- the cash that did not arrive (amount - wallet_delta). Legacy NULL
      -- wallet_delta keeps the net hole-fill.
      IF candidate_nature = 'BONUS' THEN
        hole_fill_usd := 0;
      ELSIF transaction_row."wallet_delta_usd" IS NULL THEN
        hole_fill_usd := LEAST(
          transaction_row."amount_usd",
          GREATEST(-before_usd, 0)
        );
      ELSE
        hole_fill_usd := GREATEST(
          transaction_row."amount_usd" - transaction_row."wallet_delta_usd",
          0
        );
      END IF;
      consumable_usd := transaction_row."amount_usd" - hole_fill_usd;
      IF candidate_grant_id IS NOT NULL THEN
        IF candidate_nature = 'PAID' THEN
          UPDATE pg_temp."balance_ledger_replay_grant_state"
          SET paid_remaining_usd = paid_remaining_usd + consumable_usd
          WHERE grant_id = candidate_grant_id;
        ELSIF candidate_nature = 'BONUS' THEN
          UPDATE pg_temp."balance_ledger_replay_grant_state"
          SET bonus_remaining_usd = bonus_remaining_usd + consumable_usd
          WHERE grant_id = candidate_grant_id;
        ELSE
          RAISE EXCEPTION
            'balance canonical replay funding nature invalid transaction=% nature=%',
            transaction_row."id", candidate_nature
            USING ERRCODE = '23514';
        END IF;
        IF NOT FOUND THEN
          RAISE EXCEPTION
            'balance canonical replay funding grant missing transaction=% grant=%',
            transaction_row."id", candidate_grant_id
            USING ERRCODE = '23514';
        END IF;
      END IF;
      remaining_hole_usd := hole_fill_usd;
      IF expected_settlement_mode = 'VERIFY_EXISTING' THEN
        SELECT COALESCE(SUM(settlement."amount_usd"), 0)
          INTO applied_usd
        FROM "enterprise_credit_settlements" settlement
        WHERE settlement."billing_account_id" = target_account_id
          AND settlement."repayment_transaction_id" = transaction_row."id"
          AND settlement."trigger" = 'FUNDING';
        IF candidate_nature IS DISTINCT FROM 'BONUS'
          AND applied_usd IS DISTINCT FROM hole_fill_usd THEN
          RAISE EXCEPTION
            'balance canonical replay funding hole-fill mismatch transaction=% hole=% funding=%',
            transaction_row."id", hole_fill_usd, applied_usd
            USING ERRCODE = '23514';
        END IF;
        FOR settlement_row IN
          SELECT settlement."allocation_id",
                 settlement."balance_grant_id",
                 settlement."paid_usd",
                 settlement."bonus_usd",
                 settlement."write_down_usd"
          FROM "enterprise_credit_settlements" settlement
          WHERE settlement."billing_account_id" = target_account_id
            AND settlement."repayment_transaction_id" = transaction_row."id"
            AND settlement."trigger" = 'FUNDING'
          ORDER BY settlement."allocation_id", settlement."id"
        LOOP
          IF settlement_row."allocation_id" IS NULL THEN
            RAISE EXCEPTION
              'balance canonical replay funding settlement lacks allocation transaction=%',
              transaction_row."id"
              USING ERRCODE = '23514';
          END IF;
          UPDATE pg_temp."balance_ledger_replay_debt_state"
          SET remaining_usd = remaining_usd
                - (settlement_row."paid_usd" + settlement_row."bonus_usd"
                   + settlement_row."write_down_usd"),
              paid_usd = paid_usd + settlement_row."paid_usd",
              bonus_usd = bonus_usd + settlement_row."bonus_usd",
              write_down_usd = write_down_usd + settlement_row."write_down_usd"
          WHERE allocation_id = settlement_row."allocation_id";
          IF NOT FOUND THEN
            RAISE EXCEPTION
              'balance canonical replay funding targets unknown allocation transaction=% allocation=%',
              transaction_row."id", settlement_row."allocation_id"
              USING ERRCODE = '23514';
          END IF;
          IF candidate_nature = 'BONUS'
            AND settlement_row."balance_grant_id" IS NOT NULL THEN
            UPDATE pg_temp."balance_ledger_replay_grant_state"
            SET paid_remaining_usd = paid_remaining_usd - settlement_row."paid_usd",
                bonus_remaining_usd = bonus_remaining_usd - settlement_row."bonus_usd"
            WHERE grant_id = settlement_row."balance_grant_id"
              AND paid_remaining_usd >= settlement_row."paid_usd"
              AND bonus_remaining_usd >= settlement_row."bonus_usd";
            IF NOT FOUND THEN
              RAISE EXCEPTION
                'balance canonical replay bonus funding exceeds grant remaining transaction=% grant=%',
                transaction_row."id", settlement_row."balance_grant_id"
                USING ERRCODE = '23514';
            END IF;
          END IF;
          settlement_position := settlement_position + 1;
          INSERT INTO pg_temp."balance_ledger_replay_expected_settlements"(
            settlement_position, allocation_id, repayment_transaction_id,
            balance_grant_id, amount_usd, paid_usd, bonus_usd
          ) VALUES (
            settlement_position,
            settlement_row."allocation_id",
            transaction_row."id",
            settlement_row."balance_grant_id",
            settlement_row."paid_usd" + settlement_row."bonus_usd"
              + settlement_row."write_down_usd",
            settlement_row."paid_usd",
            settlement_row."bonus_usd"
          );
        END LOOP;
      ELSE
      WHILE remaining_hole_usd > 0 LOOP
        SELECT * INTO debt_state
        FROM pg_temp."balance_ledger_replay_debt_state"
        WHERE remaining_usd > 0
        ORDER BY debt_position
        LIMIT 1;
        IF NOT FOUND THEN
          RAISE EXCEPTION
            'balance canonical replay funding exceeds FIFO debt transaction=% residual=%',
            transaction_row."id", remaining_hole_usd
            USING ERRCODE = '23514';
        END IF;
        applied_usd := LEAST(remaining_hole_usd, debt_state.remaining_usd);
        expected_repayment_id := transaction_row."id";
        -- rechargeWithBonus historically attached a same-time bonus leg to
        -- the paid RECHARGE row.  Preserve that one proven enterprise shape;
        -- personal repair rows and V2 direct rows always use their own funding
        -- transaction id.
        IF expected_settlement_mode = 'VERIFY_EXISTING'
          AND candidate_nature = 'BONUS'
          AND transaction_row."type"::TEXT = 'ADJUST'
          AND transaction_row."order_id" IS NOT NULL
          AND NOT EXISTS (
            SELECT 1
            FROM "enterprise_credit_settlements" settlement
            WHERE settlement."billing_account_id" = target_account_id
              AND settlement."allocation_id" = debt_state.allocation_id
              AND settlement."repayment_transaction_id" = transaction_row."id"
          )
        THEN
          SELECT COUNT(*), MIN(paid."id")
          INTO bundled_repayment_count, bundled_repayment_id
          FROM "balance_transactions" paid
          WHERE paid."billing_account_id" = target_account_id
            AND paid."type"::TEXT = 'RECHARGE'
            AND paid."order_id" = transaction_row."order_id"
            AND paid."created_at" = transaction_row."created_at";
          IF bundled_repayment_count > 1 THEN
            RAISE EXCEPTION
              'balance canonical replay bundled repayment ambiguous transaction=% count=%',
              transaction_row."id", bundled_repayment_count
              USING ERRCODE = '23514';
          END IF;
          IF bundled_repayment_count = 1 THEN
            expected_repayment_id := bundled_repayment_id;
          END IF;
        END IF;
        settlement_position := settlement_position + 1;
        INSERT INTO pg_temp."balance_ledger_replay_expected_settlements"(
          settlement_position,
          allocation_id,
          repayment_transaction_id,
          balance_grant_id,
          amount_usd,
          paid_usd,
          bonus_usd
        ) VALUES (
          settlement_position,
          debt_state.allocation_id,
          expected_repayment_id,
          candidate_grant_id,
          applied_usd,
          CASE WHEN candidate_nature = 'PAID' THEN applied_usd ELSE 0 END,
          CASE WHEN candidate_nature = 'BONUS' THEN applied_usd ELSE 0 END
        );
        UPDATE pg_temp."balance_ledger_replay_debt_state"
        SET remaining_usd = remaining_usd - applied_usd,
          paid_usd = paid_usd
            + CASE WHEN candidate_nature = 'PAID' THEN applied_usd ELSE 0 END,
          bonus_usd = bonus_usd
            + CASE WHEN candidate_nature = 'BONUS' THEN applied_usd ELSE 0 END
        WHERE allocation_id = debt_state.allocation_id;
        remaining_hole_usd := remaining_hole_usd - applied_usd;
      END LOOP;
      END IF;
      CONTINUE;
    END IF;
    IF transaction_row."type"::TEXT = 'ADJUST'
      AND transaction_row."amount_usd" < 0
    THEN
      SELECT expiry.* INTO expiry_row
      FROM "balance_grant_expiries" expiry
      WHERE expiry."billing_account_id" = target_account_id
        AND expiry."balance_transaction_id" = transaction_row."id"
        AND "balance_ledger_legacy_expiry_proof_is_valid"(
          expiry."balance_grant_id",
          transaction_row."id",
          target_account_id,
          target_run_id
        );
      IF FOUND THEN
        SELECT * INTO grant_state
        FROM pg_temp."balance_ledger_replay_grant_state" state
        WHERE state.grant_id = expiry_row."balance_grant_id";
        IF NOT FOUND
          OR grant_state.paid_remaining_usd
            IS DISTINCT FROM expiry_row."nominal_paid_usd"
          OR grant_state.bonus_remaining_usd
            IS DISTINCT FROM expiry_row."nominal_bonus_usd"
        THEN
          RAISE EXCEPTION
            'balance canonical replay legacy expiry state invalid transaction=% grant=% paid=%/% bonus=%/%',
            transaction_row."id", expiry_row."balance_grant_id",
            CASE WHEN grant_state IS NULL THEN NULL
              ELSE grant_state.paid_remaining_usd END,
            expiry_row."nominal_paid_usd",
            CASE WHEN grant_state IS NULL THEN NULL
              ELSE grant_state.bonus_remaining_usd END,
            expiry_row."nominal_bonus_usd"
            USING ERRCODE = '23514';
        END IF;
        UPDATE pg_temp."balance_ledger_replay_grant_state"
        SET paid_remaining_usd = paid_remaining_usd
              - expiry_row."nominal_paid_usd",
          bonus_remaining_usd = bonus_remaining_usd
              - expiry_row."nominal_bonus_usd"
        WHERE grant_id = expiry_row."balance_grant_id";
        CONTINUE;
      END IF;
    END IF;
    -- ADR-0023 A4: a write-off settles debt with no cash movement.
    IF transaction_row."type"::TEXT = 'DEBT_REPAYMENT' THEN
      FOR settlement_row IN
        SELECT settlement."allocation_id",
               settlement."balance_grant_id",
               settlement."paid_usd",
               settlement."bonus_usd",
               settlement."write_down_usd"
        FROM "enterprise_credit_settlements" settlement
        WHERE settlement."billing_account_id" = target_account_id
          AND settlement."repayment_transaction_id" = transaction_row."id"
        ORDER BY settlement."allocation_id", settlement."id"
      LOOP
        IF settlement_row."allocation_id" IS NULL THEN
          RAISE EXCEPTION
            'balance canonical replay debt repayment lacks allocation transaction=%',
            transaction_row."id"
            USING ERRCODE = '23514';
        END IF;
        UPDATE pg_temp."balance_ledger_replay_debt_state"
        SET remaining_usd = remaining_usd
              - (settlement_row."paid_usd" + settlement_row."bonus_usd"
                 + settlement_row."write_down_usd"),
            paid_usd = paid_usd + settlement_row."paid_usd",
            bonus_usd = bonus_usd + settlement_row."bonus_usd",
            write_down_usd = write_down_usd + settlement_row."write_down_usd"
        WHERE allocation_id = settlement_row."allocation_id";
        IF NOT FOUND THEN
          RAISE EXCEPTION
            'balance canonical replay debt repayment targets unknown allocation transaction=% allocation=%',
            transaction_row."id", settlement_row."allocation_id"
            USING ERRCODE = '23514';
        END IF;
        -- Record the expected settlement so the VERIFY_EXISTING link
        -- check recognises this repayment as a legitimate fact rather
        -- than an unexplained extra row.
        settlement_position := settlement_position + 1;
        INSERT INTO pg_temp."balance_ledger_replay_expected_settlements"(
          settlement_position, allocation_id, repayment_transaction_id,
          balance_grant_id, amount_usd, paid_usd, bonus_usd
        ) VALUES (
          settlement_position,
          settlement_row."allocation_id",
          transaction_row."id",
          settlement_row."balance_grant_id",
          settlement_row."paid_usd" + settlement_row."bonus_usd"
            + settlement_row."write_down_usd",
          settlement_row."paid_usd",
          settlement_row."bonus_usd"
        );
      END LOOP;
      CONTINUE;
    END IF;

    IF transaction_row."type"::TEXT <> 'CONSUME' THEN
      CONTINUE;
    END IF;
    -- Consume each immutable allocation row in its final ledger order.
    -- VERIFY_EXISTING trusts the stored grant: v3 may consume non-expiring
    -- vouchers (gateway/admission) while dated vouchers still remain, so
    -- re-deriving FIFO would reject a legal CLEAN ledger. CREATE/repair
    -- still requires the expiry-first FIFO pick to match.
    FOR allocation_row IN
      SELECT allocation.*
      FROM "balance_consumption_allocations" allocation
      WHERE allocation."billing_account_id" = target_account_id
        AND allocation."balance_transaction_id" = transaction_row."id"
        AND allocation."source" = 'BALANCE_GRANT'
      ORDER BY allocation."ledger_sequence" ASC NULLS FIRST, allocation."id"
    LOOP
      SELECT state.grant_id,
        state.paid_remaining_usd,
        state.bonus_remaining_usd
      INTO grant_state
      FROM pg_temp."balance_ledger_replay_grant_state" state
      JOIN "balance_grants" grant_row ON grant_row."id" = state.grant_id
      WHERE state.grant_id = allocation_row."balance_grant_id"
        AND state.paid_remaining_usd + state.bonus_remaining_usd > 0
        AND (
          NOT grant_row."is_expired"
          OR EXISTS (
            SELECT 1
            FROM "balance_grant_expiries" replay_expiry
            WHERE replay_expiry."billing_account_id" = target_account_id
              AND replay_expiry."balance_grant_id" = grant_row."id"
              AND "balance_ledger_legacy_expiry_proof_is_valid"(
                grant_row."id",
                replay_expiry."balance_transaction_id",
                target_account_id,
                target_run_id
              )
          )
        )
        AND grant_row."created_at" <= transaction_row."created_at"
        AND grant_row."valid_from" <= transaction_row."created_at"
        AND (
          grant_row."expires_at" IS NULL
          OR grant_row."expires_at" > transaction_row."created_at"
        );
      IF NOT FOUND THEN
        RAISE EXCEPTION
          'balance canonical replay grant allocation is unbacked transaction=% allocation=%',
          transaction_row."id", allocation_row."id"
          USING ERRCODE = '23514';
      END IF;
      available_usd := grant_state.paid_remaining_usd + grant_state.bonus_remaining_usd;
      IF allocation_row."amount_usd" <= 0
        OR allocation_row."amount_usd" > available_usd
      THEN
        RAISE EXCEPTION
          'balance canonical replay grant remaining mismatch transaction=% allocation=% grant=% amount=% available=%',
          transaction_row."id", allocation_row."id",
          allocation_row."balance_grant_id",
          allocation_row."amount_usd", available_usd
          USING ERRCODE = '23514';
      END IF;
      IF expected_settlement_mode IS DISTINCT FROM 'VERIFY_EXISTING' THEN
        SELECT fifo.grant_id INTO candidate_grant_id
        FROM pg_temp."balance_ledger_replay_grant_state" fifo
        JOIN "balance_grants" grant_row ON grant_row."id" = fifo.grant_id
        WHERE fifo.paid_remaining_usd + fifo.bonus_remaining_usd > 0
          AND (
            NOT grant_row."is_expired"
            OR EXISTS (
              SELECT 1
              FROM "balance_grant_expiries" replay_expiry
              WHERE replay_expiry."billing_account_id" = target_account_id
                AND replay_expiry."balance_grant_id" = grant_row."id"
                AND "balance_ledger_legacy_expiry_proof_is_valid"(
                  grant_row."id",
                  replay_expiry."balance_transaction_id",
                  target_account_id,
                  target_run_id
                )
            )
          )
          AND grant_row."created_at" <= transaction_row."created_at"
          AND grant_row."valid_from" <= transaction_row."created_at"
          AND (
            grant_row."expires_at" IS NULL
            OR grant_row."expires_at" > transaction_row."created_at"
          )
        ORDER BY grant_row."expires_at" ASC NULLS LAST,
          grant_row."created_at",
          grant_row."id"
        LIMIT 1;
        IF candidate_grant_id IS DISTINCT FROM allocation_row."balance_grant_id" THEN
          RAISE EXCEPTION
            'balance canonical replay grant FIFO mismatch transaction=% allocation=% actual=% expected=% amount=% available=%',
            transaction_row."id", allocation_row."id",
            allocation_row."balance_grant_id", candidate_grant_id,
            allocation_row."amount_usd", available_usd
            USING ERRCODE = '23514';
        END IF;
      END IF;
      IF allocation_row."amount_usd" = available_usd THEN
        expected_paid_usd := grant_state.paid_remaining_usd;
        expected_bonus_usd := grant_state.bonus_remaining_usd;
      ELSE
        expected_discount_rate := ROUND(
          grant_state.paid_remaining_usd / available_usd,
          12
        );
        expected_paid_usd := ROUND(
          allocation_row."amount_usd" * expected_discount_rate,
          12
        );
        minimum_paid_usd := GREATEST(
          0,
          allocation_row."amount_usd" - grant_state.bonus_remaining_usd
        );
        maximum_paid_usd := LEAST(
          allocation_row."amount_usd",
          grant_state.paid_remaining_usd
        );
        expected_paid_usd := ROUND(
          LEAST(maximum_paid_usd, GREATEST(minimum_paid_usd, expected_paid_usd)),
          12
        );
        expected_bonus_usd := ROUND(
          allocation_row."amount_usd" - expected_paid_usd,
          12
        );
      END IF;
      expected_discount_rate := ROUND(
        expected_paid_usd / allocation_row."amount_usd",
        12
      );
      current_discount_rate := ROUND(
        allocation_row."recognized_revenue_usd" / allocation_row."amount_usd",
        12
      );
      IF allocation_row."recognized_revenue_usd" IS DISTINCT FROM expected_paid_usd
        OR allocation_row."bonus_consumed_usd" IS DISTINCT FROM expected_bonus_usd
        OR allocation_row."discount_rate" IS DISTINCT FROM expected_discount_rate
        OR current_discount_rate IS DISTINCT FROM expected_discount_rate
      THEN
        RAISE EXCEPTION
          'balance canonical replay grant component split mismatch allocation=% paid=%/% bonus=%/% rate=%/%',
          allocation_row."id",
          allocation_row."recognized_revenue_usd", expected_paid_usd,
          allocation_row."bonus_consumed_usd", expected_bonus_usd,
          allocation_row."discount_rate", expected_discount_rate
          USING ERRCODE = '23514';
      END IF;
      UPDATE pg_temp."balance_ledger_replay_grant_state"
      SET paid_remaining_usd = paid_remaining_usd - expected_paid_usd,
        bonus_remaining_usd = bonus_remaining_usd - expected_bonus_usd
      WHERE grant_id = grant_state.grant_id;
    END LOOP;
    FOR allocation_row IN
      SELECT allocation.*
      FROM "balance_consumption_allocations" allocation
      WHERE allocation."billing_account_id" = target_account_id
        AND allocation."balance_transaction_id" = transaction_row."id"
        AND allocation."source" = expected_debt_source
      ORDER BY allocation."id"
    LOOP
      debt_position := debt_position + 1;
      INSERT INTO pg_temp."balance_ledger_replay_debt_state"(
        allocation_id, debt_position, remaining_usd, paid_usd, bonus_usd, write_down_usd
      ) VALUES (
        allocation_row."id", debt_position, allocation_row."amount_usd", 0, 0, 0
      );
    END LOOP;
  END LOOP;

  -- Historical write-off/bill rows with no repayment transaction are not on
  -- the wallet path. Apply those that target an allocation so remaining debt
  -- matches settled_usd; VERIFY_EXISTING pairing ignores them.
  FOR settlement_row IN
    SELECT settlement."allocation_id",
           settlement."paid_usd",
           settlement."bonus_usd",
           settlement."write_down_usd"
    FROM "enterprise_credit_settlements" settlement
    WHERE settlement."billing_account_id" = target_account_id
      AND settlement."repayment_transaction_id" IS NULL
      AND settlement."allocation_id" IS NOT NULL
    ORDER BY settlement."allocation_id", settlement."id"
  LOOP
    UPDATE pg_temp."balance_ledger_replay_debt_state"
    SET remaining_usd = remaining_usd
          - (settlement_row."paid_usd" + settlement_row."bonus_usd"
             + settlement_row."write_down_usd"),
        paid_usd = paid_usd + settlement_row."paid_usd",
        bonus_usd = bonus_usd + settlement_row."bonus_usd",
        write_down_usd = write_down_usd + settlement_row."write_down_usd"
    WHERE allocation_id = settlement_row."allocation_id";
    IF NOT FOUND THEN
      RAISE EXCEPTION
        'balance canonical replay unlinked settlement targets unknown allocation allocation=%',
        settlement_row."allocation_id"
        USING ERRCODE = '23514';
    END IF;
  END LOOP;

  SELECT COUNT(*) INTO invalid_grant_state_count
  FROM pg_temp."balance_ledger_replay_grant_state" state
  JOIN "balance_grants" grant_row ON grant_row."id" = state.grant_id
  WHERE state.paid_remaining_usd IS DISTINCT FROM grant_row."remaining_paid_amount_usd"
    OR state.bonus_remaining_usd IS DISTINCT FROM grant_row."remaining_bonus_amount_usd";
  SELECT COUNT(*) INTO invalid_debt_state_count
  FROM pg_temp."balance_ledger_replay_debt_state" state
  JOIN "balance_consumption_allocations" allocation
    ON allocation."id" = state.allocation_id
  WHERE allocation."settled_usd" IS DISTINCT FROM
      allocation."amount_usd" - state.remaining_usd
    OR allocation."recognized_revenue_usd" IS DISTINCT FROM state.paid_usd
    OR allocation."bonus_consumed_usd" IS DISTINCT FROM state.bonus_usd
    OR allocation."write_down_usd" IS DISTINCT FROM state.write_down_usd;
  IF expected_settlement_mode = 'CREATE' THEN
    WITH expected_rows AS (
      SELECT allocation_id,
        repayment_transaction_id,
        balance_grant_id,
        SUM(amount_usd) AS amount_usd,
        SUM(paid_usd) AS paid_usd,
        SUM(bonus_usd) AS bonus_usd
      FROM pg_temp."balance_ledger_replay_expected_settlements"
      GROUP BY allocation_id, repayment_transaction_id, balance_grant_id
    ), actual_rows AS (
      SELECT settlement."allocation_id" AS allocation_id,
        settlement."repayment_transaction_id" AS repayment_transaction_id,
        settlement."balance_grant_id" AS balance_grant_id,
        SUM(settlement."amount_usd") AS amount_usd,
        SUM(settlement."paid_usd") AS paid_usd,
        SUM(settlement."bonus_usd") AS bonus_usd
      FROM "enterprise_credit_settlements" settlement
      WHERE settlement."billing_account_id" = target_account_id
      GROUP BY settlement."allocation_id",
        settlement."repayment_transaction_id",
        settlement."balance_grant_id"
    ), differences AS (
      (SELECT * FROM expected_rows EXCEPT SELECT * FROM actual_rows)
      UNION ALL
      (SELECT * FROM actual_rows EXCEPT SELECT * FROM expected_rows)
    )
    SELECT COUNT(*) INTO settlement_difference_count FROM differences;
  ELSE
    WITH expected_rows AS (
      SELECT allocation_id,
        repayment_transaction_id,
        SUM(amount_usd) AS amount_usd,
        SUM(paid_usd) AS paid_usd,
        SUM(bonus_usd) AS bonus_usd
      FROM pg_temp."balance_ledger_replay_expected_settlements"
      GROUP BY allocation_id, repayment_transaction_id
    ), actual_rows AS (
      SELECT settlement."allocation_id" AS allocation_id,
        settlement."repayment_transaction_id" AS repayment_transaction_id,
        SUM(settlement."amount_usd") AS amount_usd,
        SUM(settlement."paid_usd") AS paid_usd,
        SUM(settlement."bonus_usd") AS bonus_usd
      FROM "enterprise_credit_settlements" settlement
      WHERE settlement."billing_account_id" = target_account_id
        AND settlement."repayment_transaction_id" IS NOT NULL
      GROUP BY settlement."allocation_id", settlement."repayment_transaction_id"
    ), differences AS (
      (SELECT * FROM expected_rows EXCEPT SELECT * FROM actual_rows)
      UNION ALL
      (SELECT * FROM actual_rows EXCEPT SELECT * FROM expected_rows)
    )
    SELECT COUNT(*) INTO settlement_difference_count FROM differences;
    -- Enterprise history may contain the one legacy NULL-link shape that
    -- predates balance_grant_id, identified only by the immutable
    -- `legacy:<settlement-id>` key.  Every V2/non-legacy row must point to the
    -- exact grant proven for that funding leg; merely pointing somewhere in
    -- the same account would permit paid/bonus grant links to be crossed.
    SELECT COUNT(*) INTO invalid_settlement_link_count
    FROM "enterprise_credit_settlements" settlement
    WHERE settlement."billing_account_id" = target_account_id
      AND settlement."repayment_transaction_id" IS NOT NULL
      AND (
        (
          settlement."balance_grant_id" IS NOT NULL
          AND NOT EXISTS (
            SELECT 1
            FROM pg_temp."balance_ledger_replay_expected_settlements" expected
            WHERE expected.allocation_id = settlement."allocation_id"
              AND expected.repayment_transaction_id
                = settlement."repayment_transaction_id"
              AND expected.balance_grant_id = settlement."balance_grant_id"
          )
        )
        OR (
          settlement."balance_grant_id" IS NULL
          AND NOT EXISTS (
            SELECT 1
            FROM pg_temp."balance_ledger_replay_expected_settlements" expected
            WHERE expected.allocation_id = settlement."allocation_id"
              AND expected.repayment_transaction_id
                = settlement."repayment_transaction_id"
              AND expected.balance_grant_id IS NULL
          )
          AND (
            settlement."operation_key" IS DISTINCT FROM ('legacy:' || settlement."id")
            OR NOT EXISTS (
              SELECT 1
              FROM pg_temp."balance_ledger_replay_expected_settlements" expected
              WHERE expected.allocation_id = settlement."allocation_id"
                AND expected.repayment_transaction_id = settlement."repayment_transaction_id"
            )
          )
        )
      );
  END IF;
  IF invalid_grant_state_count <> 0
    OR invalid_debt_state_count <> 0
    OR settlement_difference_count <> 0
    OR invalid_settlement_link_count <> 0
  THEN
    RAISE EXCEPTION
      'balance canonical replay final state invalid account=% grant=% debt=% settlement=% link=%',
      target_account_id,
      invalid_grant_state_count,
      invalid_debt_state_count,
      settlement_difference_count,
      invalid_settlement_link_count
      USING ERRCODE = '23514';
  END IF;
END
$function$;

CREATE OR REPLACE FUNCTION public.assert_balance_ledger_canonical_promotion(target_account_id text, target_run_id text, require_empty boolean)
 RETURNS void
 LANGUAGE plpgsql
AS $function$
DECLARE
  account_row RECORD;
  repair_row RECORD;
  wallet_balance NUMERIC;
  "cash_amount" NUMERIC;
  "arrears_amount" NUMERIC;
  transaction_count BIGINT;
  transaction_total NUMERIC;
  invalid_transaction_count BIGINT;
  active_grant_amount NUMERIC;
  invalid_grant_count BIGINT;
  open_debt_amount NUMERIC;
  invalid_allocation_count BIGINT;
  invalid_consume_count BIGINT;
  settlement_count BIGINT;
  invalid_settlement_count BIGINT;
  invalid_grant_conservation_count BIGINT;
  transaction_repair_count BIGINT;
  invalid_transaction_repair_count BIGINT;
  allocation_repair_count BIGINT;
  invalid_allocation_repair_count BIGINT;
  expiry_count BIGINT;
  refund_count BIGINT;
  invoice_item_count BIGINT;
  unsafe_invoice_item_count BIGINT;
  fact_count BIGINT;
  expected_debt_source TEXT;
  expected_settlement_mode TEXT;
  through_count BIGINT;
  invalid_grant_mutation_count BIGINT;
  grant_retirement_count BIGINT;
  invalid_grant_retirement_count BIGINT;
  invalid_funding_count BIGINT;
  wallet_path_ids TEXT[];
  financial_now_text TEXT;
  parsed_financial_now TIMESTAMP(3);
  grant_as_of TIMESTAMP(3);
BEGIN
  SELECT * INTO account_row
  FROM "billing_accounts"
  WHERE "id" = target_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'balance ledger promotion account missing: %', target_account_id
      USING ERRCODE = '23514';
  END IF;
  financial_now_text := current_setting('billing.balance_financial_now', TRUE);
  IF financial_now_text IS NOT NULL AND btrim(financial_now_text) <> '' THEN
    BEGIN
      parsed_financial_now := financial_now_text::TIMESTAMP(3);
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION
        'balance ledger promotion has invalid locked financial now: %',
        target_account_id
        USING ERRCODE = '23514';
    END;
  END IF;
  grant_as_of := COALESCE(
    parsed_financial_now,
    account_row."balance_grant_ledger_reconciled_at"
  );
  -- A clean INSERT may be deliberately dirtied by a later writer in the same
  -- transaction.  There is then no clean authority to protect at commit.
  IF account_row."balance_grant_ledger_status" <> 'RECONCILED_V2' THEN
    RETURN;
  END IF;
  SELECT "balance_usd", "cash_usd", "arrears_usd"
    INTO wallet_balance, "cash_amount", "arrears_amount"
  FROM "account_wallets"
  WHERE "billing_account_id" = target_account_id;
  IF require_empty THEN
    SELECT
      (SELECT COUNT(*) FROM "balance_transactions" WHERE "billing_account_id" = target_account_id)
      + (SELECT COUNT(*) FROM "balance_grants" WHERE "billing_account_id" = target_account_id)
      + (SELECT COUNT(*) FROM "balance_consumption_allocations" WHERE "billing_account_id" = target_account_id)
      + (SELECT COUNT(*) FROM "enterprise_credit_settlements" WHERE "billing_account_id" = target_account_id)
      + (SELECT COUNT(*) FROM "balance_grant_expiries" WHERE "billing_account_id" = target_account_id)
      + (SELECT COUNT(*) FROM "balance_grant_refunds" WHERE "billing_account_id" = target_account_id)
    INTO fact_count;
    IF account_row."balance_grant_ledger_version" IS DISTINCT FROM 2
      OR account_row."balance_grant_ledger_hash" IS DISTINCT FROM 'EMPTY_V2'
      OR account_row."balance_grant_ledger_through_transaction_id" IS NOT NULL
    THEN
      RAISE EXCEPTION
        'new CLEAN balance ledger marker is not EMPTY_V2 account=% wallet=% facts=%',
        target_account_id, COALESCE(wallet_balance, 0), fact_count
        USING ERRCODE = '23514';
    END IF;
    IF fact_count = 0 THEN
      IF COALESCE(wallet_balance, 0) <> 0 THEN
        RAISE EXCEPTION 'new EMPTY_V2 ledger has non-zero wallet: %', target_account_id
          USING ERRCODE = '23514';
      END IF;
      RETURN;
    END IF;
  END IF;
  IF wallet_balance IS NULL THEN
    RAISE EXCEPTION 'balance ledger promotion wallet missing: %', target_account_id
      USING ERRCODE = '23514';
  END IF;
  IF account_row."type" = 'personal' THEN
    expected_debt_source := 'NEGATIVE_BALANCE';
    expected_settlement_mode := 'CREATE';
  ELSIF account_row."type" = 'enterprise' THEN
    expected_debt_source := 'ENTERPRISE_CREDIT';
    expected_settlement_mode := 'VERIFY_EXISTING';
  ELSE
    RAISE EXCEPTION 'balance ledger promotion account type unsupported: %', account_row."type"
      USING ERRCODE = '23514';
  END IF;
  IF NOT require_empty THEN
    SELECT ra.*, r."status" AS run_status INTO repair_row
    FROM "balance_ledger_repair_accounts" ra
    JOIN "balance_ledger_repair_runs" r ON r."id" = ra."run_id"
    WHERE ra."run_id" = target_run_id
      AND ra."billing_account_id" = target_account_id;
    IF target_run_id IS NULL
      OR repair_row."id" IS NULL
      OR repair_row."status" IS DISTINCT FROM 'APPLIED'
      OR repair_row.run_status IS DISTINCT FROM 'RUNNING'
      OR repair_row."replay_hash" IS DISTINCT FROM account_row."balance_grant_ledger_hash"
      OR repair_row."after_snapshot" IS NULL
    THEN
      RAISE EXCEPTION 'balance ledger CLEAN promotion final proof missing: %', target_account_id
        USING ERRCODE = '23514';
    END IF;
  END IF;
  SELECT COUNT(*), COALESCE(SUM(COALESCE(bt."wallet_delta_usd", bt."amount_usd")), 0), COUNT(*) FILTER (
    WHERE (bt."type"::TEXT = 'CONSUME' AND bt."amount_usd" >= 0)
      OR (bt."type"::TEXT = 'RECHARGE' AND bt."amount_usd" <= 0)
      OR (bt."type"::TEXT = 'ADJUST' AND bt."amount_usd" = 0)
    OR (bt."type"::TEXT = 'DEBT_REPAYMENT' AND bt."amount_usd" <= 0)
      OR (
        bt."type"::TEXT = 'ADJUST'
        AND bt."amount_usd" < 0
        AND NOT EXISTS (
          SELECT 1
          FROM "balance_grant_expiries" expiry
          WHERE expiry."billing_account_id" = target_account_id
            AND expiry."balance_transaction_id" = bt."id"
            AND "balance_ledger_legacy_expiry_proof_is_valid"(
              expiry."balance_grant_id",
              bt."id",
              target_account_id,
              target_run_id
            )
        )
      )
      OR bt."type"::TEXT NOT IN ('CONSUME', 'RECHARGE', 'ADJUST', 'REFUND', 'DEBT_REPAYMENT')
  )
  INTO transaction_count, transaction_total, invalid_transaction_count
  FROM "balance_transactions" bt
  WHERE bt."billing_account_id" = target_account_id;
  SELECT COUNT(*) INTO through_count
  FROM "balance_transactions" bt
  WHERE bt."id" = account_row."balance_grant_ledger_through_transaction_id"
    AND bt."billing_account_id" = target_account_id
    AND bt."balance_after_usd" = wallet_balance
    AND bt."ledger_sequence" = (
      SELECT MAX(tail."ledger_sequence")
      FROM "balance_transactions" tail
      WHERE tail."billing_account_id" = target_account_id
    );
  wallet_path_ids := "assert_balance_transaction_unique_wallet_path"(
    target_account_id,
    wallet_balance
  );
  PERFORM "assert_balance_allocation_sequence_order"(
    target_account_id,
    wallet_path_ids
  );
  -- Build an explicit positive-funding -> grant/nature relation.  A valid
  -- ledger has exactly one classifier for every positive transaction, and
  -- every grant's immutable gross paid/bonus components are covered exactly
  -- once by those classified transactions.  This closes both duplicate
  -- funding reuse and orphan-grant constructions that aggregate-only checks
  -- cannot detect.
  WITH positive_funding AS (
    SELECT funding.*
    FROM "balance_transactions" funding
    WHERE funding."billing_account_id" = target_account_id
      AND funding."amount_usd" > 0
      AND funding."type"::TEXT <> 'DEBT_REPAYMENT'
  ), funding_candidates AS (
    SELECT candidate.funding_id, candidate.grant_id, candidate.nature
    FROM "balance_funding_candidates"(
      target_account_id,
      account_row."type"
    ) candidate
  ), funding_cardinality AS (
    SELECT funding."id" AS funding_id, COUNT(candidate.funding_id) AS candidate_count
    FROM positive_funding funding
    LEFT JOIN funding_candidates candidate ON candidate.funding_id = funding."id"
    GROUP BY funding."id"
  ), grant_funding AS (
    SELECT candidate.grant_id,
      COALESCE(SUM(funding."amount_usd") FILTER (WHERE candidate.nature = 'PAID'), 0)
        AS paid_usd,
      COALESCE(SUM(funding."amount_usd") FILTER (WHERE candidate.nature = 'BONUS'), 0)
        AS bonus_usd
    FROM funding_candidates candidate
    JOIN positive_funding funding ON funding."id" = candidate.funding_id
    WHERE candidate.grant_id IS NOT NULL
    GROUP BY candidate.grant_id
  )
  SELECT
    (SELECT COUNT(*) FROM funding_cardinality WHERE candidate_count <> 1)
    + (SELECT COUNT(*)
      FROM "balance_grants" grant_row
      LEFT JOIN grant_funding aggregate ON aggregate.grant_id = grant_row."id"
      WHERE grant_row."billing_account_id" = target_account_id
        AND (
          grant_row."paid_amount_usd" IS DISTINCT FROM COALESCE(aggregate.paid_usd, 0)
          OR grant_row."bonus_amount_usd" IS DISTINCT FROM COALESCE(aggregate.bonus_usd, 0)
        ))
  INTO invalid_funding_count;
  SELECT
    COALESCE(SUM(
      bg."remaining_amount_usd"
      - CASE
          WHEN bg."source" = 'VOUCHER'
            THEN bg."remaining_bonus_amount_usd"
          ELSE 0
        END
    ) FILTER (
      WHERE NOT bg."is_expired"
        AND bg."valid_from"
          <= grant_as_of
        AND (
          bg."expires_at" IS NULL
          OR bg."expires_at"
            > grant_as_of
        )
    ), 0),
    COUNT(*) FILTER (
      WHERE bg."paid_amount_usd" < 0
        OR bg."bonus_amount_usd" < 0
        OR bg."granted_amount_usd" <= 0
        OR bg."paid_amount_usd" + bg."bonus_amount_usd" <> bg."granted_amount_usd"
        OR bg."discount_rate" IS DISTINCT FROM CASE
          WHEN bg."granted_amount_usd" > 0
            THEN ROUND(bg."paid_amount_usd" / bg."granted_amount_usd", 12)
          ELSE 0
        END
        OR bg."remaining_amount_usd" < 0
        OR bg."remaining_paid_amount_usd" IS NULL
        OR bg."remaining_bonus_amount_usd" IS NULL
        OR bg."remaining_paid_amount_usd" < 0
        OR bg."remaining_bonus_amount_usd" < 0
        OR bg."remaining_amount_usd"
          <> bg."remaining_paid_amount_usd" + bg."remaining_bonus_amount_usd"
        OR bg."remaining_paid_amount_usd" > bg."paid_amount_usd"
        OR bg."remaining_bonus_amount_usd" > bg."bonus_amount_usd"
        OR (
          bg."valid_from" > bg."created_at"
          AND NOT EXISTS (
            SELECT 1
            FROM "balance_funding_candidates"(
              target_account_id,
              account_row."type"
            ) proven_funding
            WHERE proven_funding.grant_id = bg."id"
          )
        )
        OR (
          bg."expires_at" IS NOT NULL
          AND bg."expires_at" <= bg."valid_from"
        )
        OR (
          NOT bg."is_expired"
          AND bg."remaining_amount_usd" > 0
          AND bg."expires_at" IS NOT NULL
          AND bg."expires_at"
            <= grant_as_of
        )
        OR (
          bg."is_expired"
          AND (
            require_empty
            OR target_run_id IS NULL
            OR NOT EXISTS (
              SELECT 1
              FROM "balance_grant_expiries" expiry
              WHERE expiry."billing_account_id" = target_account_id
                AND expiry."balance_grant_id" = bg."id"
                AND "balance_ledger_legacy_expiry_proof_is_valid"(
                  bg."id",
                  expiry."balance_transaction_id",
                  target_account_id,
                  target_run_id
                )
            )
          )
        )
    )
  INTO active_grant_amount, invalid_grant_count
  FROM "balance_grants" bg
  WHERE bg."billing_account_id" = target_account_id;
  SELECT
    COALESCE(SUM(bca."amount_usd" - bca."settled_usd") FILTER (
      WHERE bca."source" = expected_debt_source
    ), 0),
    COUNT(*) FILTER (
      WHERE bca."ledger_sequence" IS NULL
        OR bca."ledger_sequence" = 0
        OR bca."amount_usd" <= 0
        OR bt."id" IS NULL
        OR bt."billing_account_id" IS DISTINCT FROM target_account_id
        OR bt."type"::TEXT <> 'CONSUME'
        OR bca."user_id" IS DISTINCT FROM bt."user_id"
        OR bca."tenant_id" IS DISTINCT FROM bt."tenant_id"
        OR bca."product_id" IS DISTINCT FROM bt."product_id"
        OR bca."token_usage_id" IS DISTINCT FROM bt."token_usage_id"
        OR (
          bca."source" = 'BALANCE_GRANT'
          AND (
            bg."id" IS NULL
            OR bg."billing_account_id" IS DISTINCT FROM target_account_id
            OR bca."recognized_revenue_usd" < 0
            OR bca."bonus_consumed_usd" < 0
            OR bca."recognized_revenue_usd" + bca."bonus_consumed_usd" <> bca."amount_usd"
            OR bca."discount_rate" IS DISTINCT FROM CASE
              WHEN bca."amount_usd" > 0 THEN ROUND(
                bca."recognized_revenue_usd" / bca."amount_usd",
                12
              )
              ELSE 0
            END
            OR bca."settled_usd" <> 0
            OR bca."settled_at" IS NOT NULL
          )
        )
        OR (
          bca."source" = expected_debt_source
          AND (
            bca."balance_grant_id" IS NOT NULL
            OR bca."discount_rate" <> 0
            OR bca."settled_usd" < 0
            OR bca."settled_usd" > bca."amount_usd"
            OR bca."recognized_revenue_usd" < 0
            OR bca."bonus_consumed_usd" < 0
            OR bca."write_down_usd" < 0
            OR bca."recognized_revenue_usd" + bca."bonus_consumed_usd" + bca."write_down_usd" <> bca."settled_usd"
            OR (bca."settled_usd" = bca."amount_usd")
              IS DISTINCT FROM (bca."settled_at" IS NOT NULL)
            OR bca."settled_usd" IS DISTINCT FROM COALESCE((
              SELECT SUM(s."amount_usd") FROM "enterprise_credit_settlements" s
              WHERE s."allocation_id" = bca."id"
            ), 0)
            OR bca."recognized_revenue_usd" IS DISTINCT FROM COALESCE((
              SELECT SUM(s."paid_usd") FROM "enterprise_credit_settlements" s
              WHERE s."allocation_id" = bca."id"
            ), 0)
            OR bca."bonus_consumed_usd" IS DISTINCT FROM COALESCE((
              SELECT SUM(s."bonus_usd") FROM "enterprise_credit_settlements" s
              WHERE s."allocation_id" = bca."id"
            ), 0)
          )
        )
        OR bca."source" NOT IN ('BALANCE_GRANT', expected_debt_source)
    )
  INTO open_debt_amount, invalid_allocation_count
  FROM "balance_consumption_allocations" bca
  LEFT JOIN "balance_transactions" bt ON bt."id" = bca."balance_transaction_id"
  LEFT JOIN "balance_grants" bg ON bg."id" = bca."balance_grant_id"
  WHERE bca."billing_account_id" = target_account_id;
  invalid_allocation_count := invalid_allocation_count + (
    SELECT COUNT(*)
    FROM "balance_consumption_allocations" foreign_allocation
    JOIN "balance_transactions" target_transaction
      ON target_transaction."id" = foreign_allocation."balance_transaction_id"
    WHERE target_transaction."billing_account_id" = target_account_id
      AND foreign_allocation."billing_account_id" IS DISTINCT FROM target_account_id
  ) + (
    SELECT COUNT(*)
    FROM "balance_consumption_allocations" foreign_allocation
    JOIN "balance_grants" target_grant
      ON target_grant."id" = foreign_allocation."balance_grant_id"
    WHERE target_grant."billing_account_id" = target_account_id
      AND foreign_allocation."billing_account_id" IS DISTINCT FROM target_account_id
  ) + (
    SELECT COUNT(*)
    FROM "enterprise_credit_settlements" foreign_settlement
    JOIN "balance_grants" target_grant
      ON target_grant."id" = foreign_settlement."balance_grant_id"
    WHERE target_grant."billing_account_id" = target_account_id
      AND foreign_settlement."billing_account_id" IS DISTINCT FROM target_account_id
  ) + (
    SELECT COUNT(*)
    FROM "enterprise_credit_settlements" foreign_settlement
    JOIN "balance_consumption_allocations" target_allocation
      ON target_allocation."id" = foreign_settlement."allocation_id"
    WHERE target_allocation."billing_account_id" = target_account_id
      AND foreign_settlement."billing_account_id" IS DISTINCT FROM target_account_id
  ) + (
    SELECT COUNT(*)
    FROM "enterprise_credit_settlements" foreign_settlement
    JOIN "balance_transactions" target_repayment
      ON target_repayment."id" = foreign_settlement."repayment_transaction_id"
    WHERE target_repayment."billing_account_id" = target_account_id
      AND foreign_settlement."billing_account_id" IS DISTINCT FROM target_account_id
  );
  SELECT COUNT(*) INTO invalid_consume_count
  FROM (
    SELECT bt."id"
    FROM "balance_transactions" bt
    LEFT JOIN "balance_consumption_allocations" bca
      ON bca."balance_transaction_id" = bt."id"
      AND bca."billing_account_id" = target_account_id
    WHERE bt."billing_account_id" = target_account_id
      AND bt."type"::TEXT = 'CONSUME'
    GROUP BY bt."id", bt."amount_usd", bt."balance_after_usd"
    HAVING COALESCE(SUM(bca."amount_usd"), 0) <> -bt."amount_usd"
      OR COALESCE(SUM(bca."amount_usd" - bca."bonus_consumed_usd") FILTER (
        WHERE bca."source" = 'BALANCE_GRANT'
      ), 0) <> -COALESCE(bt."wallet_delta_usd", bt."amount_usd")
      OR COALESCE(SUM(bca."amount_usd") FILTER (
        WHERE bca."source" = expected_debt_source
      ), 0) <> -bt."amount_usd" - -COALESCE(bt."wallet_delta_usd", bt."amount_usd") - COALESCE(SUM(bca."bonus_consumed_usd") FILTER (
        WHERE bca."source" = 'BALANCE_GRANT'
      ), 0)
      OR (
        COUNT(*) FILTER (
          WHERE bca."source" = expected_debt_source
        ) = 0
      ) IS DISTINCT FROM (
        -bt."amount_usd" - -COALESCE(bt."wallet_delta_usd", bt."amount_usd") - COALESCE(SUM(bca."bonus_consumed_usd") FILTER (
          WHERE bca."source" = 'BALANCE_GRANT'
        ), 0) <= 0
      )
  ) invalid_consume;
  SELECT COUNT(*), COUNT(*) FILTER (
    WHERE s."debt_source" <> expected_debt_source
      OR s."operation_key" IS NULL
      OR (
        s."operation_key" LIKE 'legacy:%'
        AND s."operation_key" <> 'legacy:' || s."id"
      )
      OR s."amount_usd" <= 0
      OR s."paid_usd" < 0
      OR s."bonus_usd" < 0
      OR s."write_down_usd" < 0
      OR s."amount_usd" <> s."paid_usd" + s."bonus_usd" + s."write_down_usd"
      OR (
        s."allocation_id" IS NULL
        AND NOT (
          s."trigger" = 'MANUAL'
          AND s."debt_source" = 'BILL_DEBIT'
        )
      )
      OR (
        s."allocation_id" IS NOT NULL
        AND (
          bca."id" IS NULL
          OR bca."billing_account_id" IS DISTINCT FROM target_account_id
          OR bca."source" <> expected_debt_source
          OR bt."id" IS NULL
          OR bt."billing_account_id" IS DISTINCT FROM target_account_id
          OR bt."type"::TEXT NOT IN ('RECHARGE', 'ADJUST', 'DEBT_REPAYMENT', 'REFUND')
          OR bt."amount_usd" <= 0
          OR (
            s."occurred_at" <> bt."created_at"
            AND bt."type"::TEXT NOT IN ('DEBT_REPAYMENT')
            AND NOT "balance_legacy_enterprise_settlement_timing_is_proven"(s."id")
          )
        )
      )
      OR (s."balance_grant_id" IS NOT NULL AND (
        bg."id" IS NULL OR bg."billing_account_id" IS DISTINCT FROM target_account_id
      ))
      OR (expected_settlement_mode = 'CREATE' AND (
        s."repair_run_id" IS DISTINCT FROM target_run_id
        OR s."trigger" <> 'REPAIR'
        OR s."balance_grant_id" IS NULL
        OR NOT EXISTS (
          SELECT 1
          FROM "balance_ledger_allocation_repairs" ar
          WHERE ar."run_id" = target_run_id
            AND ar."billing_account_id" = target_account_id
            AND ar."allocation_id" = s."allocation_id"
            AND ar."after_snapshot" = to_jsonb(bca)
        )
      ))
      OR (expected_settlement_mode = 'VERIFY_EXISTING' AND (
        s."repair_run_id" IS NOT NULL
        OR s."trigger" NOT IN ('FUNDING', 'MANUAL', 'CREDIT_NOTE')
      ))
  )
  INTO settlement_count, invalid_settlement_count
  FROM "enterprise_credit_settlements" s
  LEFT JOIN "balance_consumption_allocations" bca ON bca."id" = s."allocation_id"
  LEFT JOIN "balance_transactions" bt ON bt."id" = s."repayment_transaction_id"
  LEFT JOIN "balance_grants" bg ON bg."id" = s."balance_grant_id"
  WHERE s."billing_account_id" = target_account_id
    AND NOT (
      s."trigger" = 'MANUAL'
      AND s."debt_source" = 'BILL_DEBIT'
      AND s."allocation_id" IS NULL
    );
  SELECT COUNT(*) INTO invalid_grant_conservation_count
  FROM "balance_grants" bg
  WHERE bg."billing_account_id" = target_account_id
    AND (
      bg."paid_amount_usd" IS DISTINCT FROM (
        bg."remaining_paid_amount_usd"
        + COALESCE((SELECT SUM(bca."recognized_revenue_usd")
          FROM "balance_consumption_allocations" bca
          WHERE bca."balance_grant_id" = bg."id"
            AND bca."billing_account_id" = target_account_id
            AND bca."source" = 'BALANCE_GRANT'), 0)
        + COALESCE((SELECT SUM(s."paid_usd")
          FROM "enterprise_credit_settlements" s
          WHERE s."billing_account_id" = target_account_id
            AND COALESCE(
              s."balance_grant_id",
              "balance_legacy_settlement_effective_grant_id"(s."id")
            ) = bg."id"), 0)
        + COALESCE((SELECT SUM(expiry."nominal_paid_usd")
          FROM "balance_grant_expiries" expiry
          WHERE expiry."billing_account_id" = target_account_id
            AND expiry."balance_grant_id" = bg."id"), 0)
      )
      OR bg."bonus_amount_usd" IS DISTINCT FROM (
        bg."remaining_bonus_amount_usd"
        + COALESCE((SELECT SUM(bca."bonus_consumed_usd")
          FROM "balance_consumption_allocations" bca
          WHERE bca."balance_grant_id" = bg."id"
            AND bca."billing_account_id" = target_account_id
            AND bca."source" = 'BALANCE_GRANT'), 0)
        + COALESCE((SELECT SUM(s."bonus_usd")
          FROM "enterprise_credit_settlements" s
          WHERE s."billing_account_id" = target_account_id
            AND COALESCE(
              s."balance_grant_id",
              "balance_legacy_settlement_effective_grant_id"(s."id")
            ) = bg."id"), 0)
        + COALESCE((SELECT SUM(expiry."nominal_bonus_usd")
          FROM "balance_grant_expiries" expiry
          WHERE expiry."billing_account_id" = target_account_id
            AND expiry."balance_grant_id" = bg."id"), 0)
      )
    );
  PERFORM "assert_balance_ledger_canonical_replay"(
    target_account_id,
    account_row."type",
    expected_debt_source,
    expected_settlement_mode,
    target_run_id,
    wallet_path_ids
  );
  IF require_empty THEN
    transaction_repair_count := 0;
    invalid_transaction_repair_count := 0;
    allocation_repair_count := 0;
    invalid_allocation_repair_count := 0;
    invalid_grant_mutation_count := 0;
    grant_retirement_count := 0;
    invalid_grant_retirement_count := 0;
  ELSE
    SELECT COUNT(*), COUNT(*) FILTER (
      WHERE tr."operation_key" IS DISTINCT FROM (
        'repair:transaction-sequence:' || target_run_id || ':' || tr."transaction_id"
      )
        OR tr."repair_account_id" IS DISTINCT FROM repair_row."id"
        OR tr."billing_account_id" IS DISTINCT FROM target_account_id
        OR tr."before_snapshot"->'ledger_sequence' <> 'null'::JSONB
        OR (tr."after_snapshot"->>'ledger_sequence')::BIGINT >= 0
        OR (tr."before_snapshot" - 'ledger_sequence')
          IS DISTINCT FROM (tr."after_snapshot" - 'ledger_sequence')
        OR bt."id" IS NULL
        OR tr."after_snapshot" IS DISTINCT FROM to_jsonb(bt)
    )
    INTO transaction_repair_count, invalid_transaction_repair_count
    FROM "balance_ledger_transaction_repairs" tr
    LEFT JOIN "balance_transactions" bt ON bt."id" = tr."transaction_id"
    WHERE tr."run_id" = target_run_id
      AND tr."billing_account_id" = target_account_id;
    SELECT COUNT(*), COUNT(*) FILTER (
      WHERE ar."operation_key" IS DISTINCT FROM (
        'repair:allocation:' || target_run_id || ':' || ar."allocation_id"
      )
        OR ar."repair_account_id" IS DISTINCT FROM repair_row."id"
        OR ar."billing_account_id" IS DISTINCT FROM target_account_id
        OR ar."before_snapshot" IS NOT DISTINCT FROM ar."after_snapshot"
        OR bca."id" IS NULL
        OR ar."after_snapshot" IS DISTINCT FROM to_jsonb(bca)
    )
    INTO allocation_repair_count, invalid_allocation_repair_count
    FROM "balance_ledger_allocation_repairs" ar
    LEFT JOIN "balance_consumption_allocations" bca ON bca."id" = ar."allocation_id"
    WHERE ar."run_id" = target_run_id
      AND ar."billing_account_id" = target_account_id;
    WITH before_grants AS (
      SELECT value AS snapshot, value->>'id' AS grant_id
      FROM jsonb_array_elements(COALESCE(
        repair_row."before_snapshot"->'grants',
        '[]'::JSONB
      ))
    ), mutations AS (
      SELECT value AS mutation, value->>'grantId' AS grant_id
      FROM jsonb_array_elements(COALESCE(
        repair_row."after_snapshot"->'grantMutations',
        '[]'::JSONB
      ))
    ), retirement_mutations AS (
      SELECT value AS mutation, value->>'grantId' AS grant_id
      FROM jsonb_array_elements(COALESCE(
        repair_row."after_snapshot"->'migrationOpeningDebtMutations',
        '[]'::JSONB
      ))
    ), current_grants AS (
      SELECT bg.*
      FROM "balance_grants" bg
      WHERE bg."billing_account_id" = target_account_id
    )
    SELECT
      (SELECT COUNT(*) FROM current_grants current
        LEFT JOIN before_grants before ON before.grant_id = current."id"
        WHERE before.grant_id IS NULL
          AND NOT EXISTS (
            SELECT 1
            FROM "balance_ledger_admin_funding_repairs" funding_proof
            WHERE funding_proof."run_id" = target_run_id
              AND funding_proof."repair_account_id" = repair_row."id"
              AND funding_proof."billing_account_id" = target_account_id
              AND funding_proof."action" = 'CREATE_GRANT'
              AND funding_proof."balance_grant_id" = current."id"
              AND "balance_admin_funding_terminal_grant_id"(
                target_account_id,
                funding_proof."balance_transaction_id"
              ) = current."id"
          ))
      + (SELECT COUNT(*) FROM before_grants before
        LEFT JOIN current_grants current ON current."id" = before.grant_id
        WHERE current."id" IS NULL
          AND NOT EXISTS (
            SELECT 1
            FROM "balance_ledger_grant_retirement_repairs" retirement
            JOIN retirement_mutations retirement_mutation
              ON retirement_mutation.grant_id = retirement."grant_id"
            WHERE retirement."run_id" = target_run_id
              AND retirement."repair_account_id" = repair_row."id"
              AND retirement."billing_account_id" = target_account_id
              AND retirement."grant_id" = before.grant_id
              AND "balance_migration_opening_retirement_proof_is_valid"(
                retirement."id",
                target_account_id,
                target_run_id,
                repair_row."id",
                before.snapshot,
                retirement_mutation.mutation
              )
          ))
      + (SELECT COUNT(*) FROM (
          SELECT grant_id FROM before_grants GROUP BY grant_id HAVING COUNT(*) <> 1
        ) duplicate_before)
      + (SELECT COUNT(*) FROM (
          SELECT grant_id FROM mutations GROUP BY grant_id HAVING COUNT(*) <> 1
        ) duplicate_mutation)
      + (SELECT COUNT(*)
        FROM current_grants current
        JOIN before_grants before ON before.grant_id = current."id"
        LEFT JOIN mutations mutation ON mutation.grant_id = current."id"
        WHERE (
          current."remaining_amount_usd"
            IS DISTINCT FROM (before.snapshot->>'remainingAmountUsd')::NUMERIC
          OR current."remaining_paid_amount_usd"
            IS DISTINCT FROM (before.snapshot->>'remainingPaidAmountUsd')::NUMERIC
          OR current."remaining_bonus_amount_usd"
            IS DISTINCT FROM (before.snapshot->>'remainingBonusAmountUsd')::NUMERIC
        ) IS DISTINCT FROM (mutation.grant_id IS NOT NULL)
          OR (
            mutation.grant_id IS NOT NULL
            AND (
              (mutation.mutation->>'expectedRemainingAmountUsd')::NUMERIC
                IS DISTINCT FROM (before.snapshot->>'remainingAmountUsd')::NUMERIC
              OR (mutation.mutation->>'expectedRemainingPaidAmountUsd')::NUMERIC
                IS DISTINCT FROM (before.snapshot->>'remainingPaidAmountUsd')::NUMERIC
              OR (mutation.mutation->>'expectedRemainingBonusAmountUsd')::NUMERIC
                IS DISTINCT FROM (before.snapshot->>'remainingBonusAmountUsd')::NUMERIC
              OR (mutation.mutation->>'remainingAmountUsd')::NUMERIC
                IS DISTINCT FROM current."remaining_amount_usd"
              OR (mutation.mutation->>'remainingPaidAmountUsd')::NUMERIC
                IS DISTINCT FROM current."remaining_paid_amount_usd"
              OR (mutation.mutation->>'remainingBonusAmountUsd')::NUMERIC
                IS DISTINCT FROM current."remaining_bonus_amount_usd"
            )
          )
      )
      + (SELECT COUNT(*) FROM mutations mutation
        LEFT JOIN current_grants current ON current."id" = mutation.grant_id
        WHERE current."id" IS NULL)
    INTO invalid_grant_mutation_count;
    WITH before_grants AS (
      SELECT value AS snapshot, value->>'id' AS grant_id
      FROM jsonb_array_elements(COALESCE(
        repair_row."before_snapshot"->'grants',
        '[]'::JSONB
      ))
    ), retirement_mutations AS (
      SELECT value AS mutation, value->>'grantId' AS grant_id,
        value->>'allocationId' AS allocation_id
      FROM jsonb_array_elements(COALESCE(
        repair_row."after_snapshot"->'migrationOpeningDebtMutations',
        '[]'::JSONB
      ))
    ), retirement_proofs AS (
      SELECT retirement.*, before.snapshot AS plan_before_grant,
        retirement_mutation.mutation AS plan_mutation
      FROM "balance_ledger_grant_retirement_repairs" retirement
      LEFT JOIN before_grants before
        ON before.grant_id = retirement."grant_id"
      LEFT JOIN retirement_mutations retirement_mutation
        ON retirement_mutation.grant_id = retirement."grant_id"
        AND retirement_mutation.allocation_id = retirement."allocation_id"
      WHERE retirement."run_id" = target_run_id
        AND retirement."billing_account_id" = target_account_id
    )
    SELECT
      (SELECT COUNT(*) FROM retirement_proofs),
      (SELECT COUNT(*)
        FROM retirement_proofs proof
        WHERE proof.plan_before_grant IS NULL
          OR proof.plan_mutation IS NULL
          OR NOT "balance_migration_opening_retirement_proof_is_valid"(
            proof."id",
            target_account_id,
            target_run_id,
            repair_row."id",
            proof.plan_before_grant,
            proof.plan_mutation
          ))
      + (SELECT COUNT(*) FROM (
          SELECT grant_id
          FROM retirement_mutations
          GROUP BY grant_id
          HAVING grant_id IS NULL OR COUNT(*) <> 1
        ) duplicate_retirement_grant)
      + (SELECT COUNT(*) FROM (
          SELECT allocation_id
          FROM retirement_mutations
          GROUP BY allocation_id
          HAVING allocation_id IS NULL OR COUNT(*) <> 1
        ) duplicate_retirement_allocation)
      + (SELECT COUNT(*)
        FROM retirement_mutations mutation
        LEFT JOIN "balance_ledger_grant_retirement_repairs" retirement
          ON retirement."run_id" = target_run_id
          AND retirement."repair_account_id" = repair_row."id"
          AND retirement."billing_account_id" = target_account_id
          AND retirement."grant_id" = mutation.grant_id
          AND retirement."allocation_id" = mutation.allocation_id
        WHERE retirement."id" IS NULL)
    INTO grant_retirement_count, invalid_grant_retirement_count;
  END IF;
  SELECT COUNT(*) INTO expiry_count
  FROM "balance_grant_expiries" WHERE "billing_account_id" = target_account_id;
  SELECT COUNT(*) INTO refund_count
  FROM "balance_grant_refunds" WHERE "billing_account_id" = target_account_id;
  -- Count each invoice item once even if corrupt legacy data has more than one
  -- grant linked to the same order. FAILED applications without any issued-
  -- document identity or historical issuance/void/red-offset event are inert
  -- failed attempts; every other linked invoice remains a hard blocker.
  SELECT
    COUNT(*),
    COUNT(*) FILTER (WHERE
      application."status"::TEXT IS DISTINCT FROM 'FAILED'
      OR application."invoice_number" IS NOT NULL
      OR application."issue_date" IS NOT NULL
      OR application."due_date" IS NOT NULL
      OR application."issued_at" IS NOT NULL
      OR application."pdf_url" IS NOT NULL
      OR application."ofd_url" IS NOT NULL
      OR EXISTS (
        SELECT 1
        FROM "invoice_event_log" invoice_event
        WHERE invoice_event."application_id" = application."id"
          AND invoice_event."to_status"::TEXT IN (
            'ISSUED',
            'VOIDED',
            'RED_OFFSET'
          )
      )
    )
  INTO invoice_item_count, unsafe_invoice_item_count
  FROM "invoice_application_items" item
  JOIN "invoice_applications" application
    ON application."id" = item."application_id"
  WHERE item."order_id" IN (
    SELECT bg."order_id"
    FROM "balance_grants" bg
    WHERE bg."billing_account_id" = target_account_id
      AND bg."order_id" IS NOT NULL
    UNION
    SELECT transaction_row."order_id"
    FROM "balance_transactions" transaction_row
    WHERE transaction_row."billing_account_id" = target_account_id
      AND transaction_row."order_id" IS NOT NULL
  );
  IF transaction_total IS DISTINCT FROM "cash_amount"
    OR invalid_transaction_count <> 0
    OR invalid_funding_count <> 0
    OR (NOT require_empty AND transaction_count = 0
      AND account_row."balance_grant_ledger_through_transaction_id" IS NOT NULL)
    OR (NOT require_empty AND transaction_count > 0 AND through_count <> 1)
    OR active_grant_amount IS DISTINCT FROM "cash_amount"
    OR open_debt_amount IS DISTINCT FROM "arrears_amount"
    OR invalid_grant_count <> 0
    OR invalid_allocation_count <> 0
    OR invalid_consume_count <> 0
    OR invalid_settlement_count <> 0
    OR invalid_grant_conservation_count <> 0
    OR invalid_transaction_repair_count <> 0
    OR invalid_allocation_repair_count <> 0
    OR invalid_grant_mutation_count <> 0
    OR invalid_grant_retirement_count <> 0
    OR (
      expiry_count <> 0
      AND (
        require_empty
        OR target_run_id IS NULL
        OR NOT "balance_ledger_legacy_expiry_account_is_valid"(
          target_account_id, target_run_id
        )
      )
    )
    OR refund_count <> 0
    OR (
      unsafe_invoice_item_count <> 0
      AND (
        require_empty
        OR target_run_id IS NULL
        OR NOT "balance_ledger_invoice_stability_proof_is_valid"(
          target_account_id, target_run_id
        )
      )
    )
  THEN
    RAISE EXCEPTION
      'balance ledger canonical promotion invalid account=% wallet=% tx=%/% grant=% debt=% invalid(tx/funding/grant/allocation/consume/settlement/conservation/txAudit/allocationAudit/grantMutation/grantRetirement)=%/%/%/%/%/%/%/%/%/%/% facts(expiry/refund/invoice/unsafeInvoice)=%/%/%/%',
      target_account_id, wallet_balance, transaction_total, transaction_count,
      active_grant_amount, open_debt_amount,
      invalid_transaction_count, invalid_funding_count, invalid_grant_count, invalid_allocation_count,
      invalid_consume_count, invalid_settlement_count,
      invalid_grant_conservation_count, invalid_transaction_repair_count,
      invalid_allocation_repair_count,
      invalid_grant_mutation_count, invalid_grant_retirement_count,
      expiry_count, refund_count,
      invoice_item_count, unsafe_invoice_item_count
      USING ERRCODE = '23514';
  END IF;
  -- Keep the unassigned RECORD wholly outside the EMPTY_V2 branch. PostgreSQL
  -- is free to evaluate boolean operands in any order, so `NOT require_empty
  -- AND repair_row.field ...` is not a safe short-circuit for a RECORD that was
  -- never populated.
  IF NOT require_empty THEN
    IF repair_row."after_snapshot"->>'accountType' IS DISTINCT FROM account_row."type"
      OR repair_row."after_snapshot"->>'debtSource' IS DISTINCT FROM expected_debt_source
      OR repair_row."after_snapshot"->>'settlementWriteMode' IS DISTINCT FROM expected_settlement_mode
      OR repair_row."after_snapshot"->>'preconditionHash' IS DISTINCT FROM repair_row."precondition_hash"
      OR repair_row."after_snapshot"->>'replayHash' IS DISTINCT FROM repair_row."replay_hash"
      OR (repair_row."after_snapshot"->>'walletBalanceUsd')::NUMERIC IS DISTINCT FROM wallet_balance
      OR (repair_row."after_snapshot"->>'activeGrantUsd')::NUMERIC IS DISTINCT FROM active_grant_amount
      OR (repair_row."after_snapshot"->>'openDebtUsd')::NUMERIC IS DISTINCT FROM open_debt_amount
      OR repair_row."after_snapshot"->>'transactionTailId'
        IS DISTINCT FROM account_row."balance_grant_ledger_through_transaction_id"
      OR (repair_row."after_snapshot"->>'transactionTailUsd')::NUMERIC
        IS DISTINCT FROM wallet_balance
      OR (repair_row."after_snapshot"->>'settlementCount')::BIGINT IS DISTINCT FROM settlement_count
      OR (repair_row."after_snapshot"->>'transactionRepairCount')::BIGINT
        IS DISTINCT FROM transaction_repair_count
      OR jsonb_array_length(COALESCE(
        repair_row."after_snapshot"->'transactionSequenceMutations',
        '[]'::JSONB
      )) IS DISTINCT FROM transaction_repair_count
      OR jsonb_array_length(COALESCE(
        repair_row."after_snapshot"->'migrationOpeningDebtMutations',
        '[]'::JSONB
      )) IS DISTINCT FROM grant_retirement_count
      OR EXISTS (
        SELECT 1
        FROM "balance_ledger_transaction_repairs" tr
        WHERE tr."run_id" = target_run_id
          AND tr."billing_account_id" = target_account_id
          AND NOT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(COALESCE(
              repair_row."after_snapshot"->'transactionSequenceMutations',
              '[]'::JSONB
            )) mutation
            WHERE mutation->>'transactionId' = tr."transaction_id"
              AND mutation->>'expectedLedgerSequence' IS NULL
              AND (mutation->>'ledgerSequence')::BIGINT
                = (tr."after_snapshot"->>'ledger_sequence')::BIGINT
          )
      )
      OR (repair_row."after_snapshot"->>'allocationRepairCount')::BIGINT
        IS DISTINCT FROM allocation_repair_count
      OR EXISTS (
        SELECT mutation->>'allocationId'
        FROM jsonb_array_elements(COALESCE(
          repair_row."after_snapshot"->'allocationMutations',
          '[]'::JSONB
        )) mutation
        GROUP BY mutation->>'allocationId'
        HAVING mutation->>'allocationId' IS NULL OR COUNT(*) <> 1
      )
      OR EXISTS (
        SELECT 1
        FROM jsonb_array_elements(COALESCE(
          repair_row."after_snapshot"->'allocationMutations',
          '[]'::JSONB
        )) mutation
        LEFT JOIN "balance_ledger_allocation_repairs" allocation_repair
          ON allocation_repair."run_id" = target_run_id
          AND allocation_repair."billing_account_id" = target_account_id
          AND allocation_repair."allocation_id" = mutation->>'allocationId'
        WHERE allocation_repair."id" IS NULL
          OR (mutation->>'expectedSettledUsd')::NUMERIC
            IS DISTINCT FROM
              (allocation_repair."before_snapshot"->>'settled_usd')::NUMERIC
          OR (mutation->>'expectedRecognizedRevenueUsd')::NUMERIC
            IS DISTINCT FROM
              (allocation_repair."before_snapshot"->>'recognized_revenue_usd')::NUMERIC
          OR (mutation->>'expectedBonusConsumedUsd')::NUMERIC
            IS DISTINCT FROM
              (allocation_repair."before_snapshot"->>'bonus_consumed_usd')::NUMERIC
          OR ((mutation->>'expectedSettledAt')::TIMESTAMPTZ AT TIME ZONE 'UTC')
            IS DISTINCT FROM
              (allocation_repair."before_snapshot"->>'settled_at')::TIMESTAMP
          OR (mutation->>'settledUsd')::NUMERIC
            IS DISTINCT FROM
              (allocation_repair."after_snapshot"->>'settled_usd')::NUMERIC
          OR (mutation->>'recognizedRevenueUsd')::NUMERIC
            IS DISTINCT FROM
              (allocation_repair."after_snapshot"->>'recognized_revenue_usd')::NUMERIC
          OR (mutation->>'bonusConsumedUsd')::NUMERIC
            IS DISTINCT FROM
              (allocation_repair."after_snapshot"->>'bonus_consumed_usd')::NUMERIC
          OR ((mutation->>'settledAt')::TIMESTAMPTZ AT TIME ZONE 'UTC')
            IS DISTINCT FROM
              (allocation_repair."after_snapshot"->>'settled_at')::TIMESTAMP
          OR NOT (
            (mutation->>'expectedSettledUsd')::NUMERIC
              IS DISTINCT FROM (mutation->>'settledUsd')::NUMERIC
            OR (mutation->>'expectedRecognizedRevenueUsd')::NUMERIC
              IS DISTINCT FROM (mutation->>'recognizedRevenueUsd')::NUMERIC
            OR (mutation->>'expectedBonusConsumedUsd')::NUMERIC
              IS DISTINCT FROM (mutation->>'bonusConsumedUsd')::NUMERIC
            OR (mutation->>'expectedSettledAt')::TIMESTAMPTZ
              IS DISTINCT FROM (mutation->>'settledAt')::TIMESTAMPTZ
          )
          OR (
            account_row."type" = 'enterprise'
            AND (
              (mutation->>'expectedSettledUsd')::NUMERIC
                IS DISTINCT FROM (mutation->>'settledUsd')::NUMERIC
              OR (
                (mutation->>'expectedSettledAt')::TIMESTAMPTZ
                  AT TIME ZONE 'UTC'
              ) IS DISTINCT FROM (
                (mutation->>'settledAt')::TIMESTAMPTZ
                  AT TIME ZONE 'UTC'
              )
              OR NOT (
                (mutation->>'expectedRecognizedRevenueUsd')::NUMERIC
                  IS DISTINCT FROM (mutation->>'recognizedRevenueUsd')::NUMERIC
                OR (mutation->>'expectedBonusConsumedUsd')::NUMERIC
                  IS DISTINCT FROM (mutation->>'bonusConsumedUsd')::NUMERIC
              )
              OR (mutation->>'recognizedRevenueUsd')::NUMERIC
                + (mutation->>'bonusConsumedUsd')::NUMERIC
                  IS DISTINCT FROM (mutation->>'settledUsd')::NUMERIC
            )
          )
      )
      OR EXISTS (
        -- Enterprise legacy settlement repair remains component-only unless
        -- this exact row is the audited FIFO rewrite authorized by an admin
        -- funding proof and the terminal plan snapshot.
        SELECT 1
        FROM "balance_ledger_allocation_repairs" allocation_repair
        WHERE account_row."type" = 'enterprise'
          AND allocation_repair."run_id" = target_run_id
          AND allocation_repair."billing_account_id" = target_account_id
          AND (
            allocation_repair."before_snapshot"
              - 'ledger_sequence'
              - 'recognized_revenue_usd'
              - 'bonus_consumed_usd'
          ) IS DISTINCT FROM (
            allocation_repair."after_snapshot"
              - 'ledger_sequence'
              - 'recognized_revenue_usd'
              - 'bonus_consumed_usd'
          )
          AND NOT "balance_admin_funding_allocation_repair_is_proven"(
            allocation_repair."id",
            target_account_id,
            target_run_id,
            repair_row."after_snapshot"
          )
      )
      OR EXISTS (
        -- Any repair audit that changed only allocation settlement/components
        -- (plus an optional sequence) must be represented by the terminal plan
        -- evidence above. Canonical grant/source rewrites are intentionally
        -- outside this component-only reverse check.
        SELECT 1
        FROM "balance_ledger_allocation_repairs" allocation_repair
        WHERE allocation_repair."run_id" = target_run_id
          AND allocation_repair."billing_account_id" = target_account_id
          AND allocation_repair."before_snapshot"->>'source'
            IS NOT DISTINCT FROM allocation_repair."after_snapshot"->>'source'
          AND allocation_repair."before_snapshot"->>'balance_grant_id'
            IS NOT DISTINCT FROM allocation_repair."after_snapshot"->>'balance_grant_id'
          AND (allocation_repair."before_snapshot"->>'amount_usd')::NUMERIC
            IS NOT DISTINCT FROM
              (allocation_repair."after_snapshot"->>'amount_usd')::NUMERIC
          AND (allocation_repair."before_snapshot"->>'discount_rate')::NUMERIC
            IS NOT DISTINCT FROM
              (allocation_repair."after_snapshot"->>'discount_rate')::NUMERIC
          AND (
            (allocation_repair."before_snapshot"->>'settled_usd')::NUMERIC
              IS DISTINCT FROM
                (allocation_repair."after_snapshot"->>'settled_usd')::NUMERIC
            OR (allocation_repair."before_snapshot"->>'recognized_revenue_usd')::NUMERIC
              IS DISTINCT FROM
                (allocation_repair."after_snapshot"->>'recognized_revenue_usd')::NUMERIC
            OR (allocation_repair."before_snapshot"->>'bonus_consumed_usd')::NUMERIC
              IS DISTINCT FROM
                (allocation_repair."after_snapshot"->>'bonus_consumed_usd')::NUMERIC
            OR (allocation_repair."before_snapshot"->>'settled_at')::TIMESTAMP
              IS DISTINCT FROM
                (allocation_repair."after_snapshot"->>'settled_at')::TIMESTAMP
          )
          AND NOT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(COALESCE(
              repair_row."after_snapshot"->'allocationMutations',
              '[]'::JSONB
            )) mutation
            WHERE mutation->>'allocationId' = allocation_repair."allocation_id"
          )
      )
      OR (
        account_row."type" = 'enterprise'
        AND NOT "balance_admin_funding_terminal_evidence_is_valid"(
          target_account_id,
          target_run_id,
          repair_row."after_snapshot"
        )
      )
      OR NOT "balance_ledger_evidence_terminal_is_valid"(
        target_account_id,
        target_run_id,
        repair_row."after_snapshot"
      )
      OR (repair_row."after_snapshot"->>'invoiceItemCount')::BIGINT
        IS DISTINCT FROM invoice_item_count
      OR (repair_row."after_snapshot"->>'unsafeInvoiceItemCount')::BIGINT
        IS DISTINCT FROM unsafe_invoice_item_count
      OR repair_row."after_snapshot"->>'invalidTransactionSequenceCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'invalidComponentCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'invalidAllocationSequenceCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'invalidGrantAllocationCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'unexpectedDebtCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'invalidSettlementCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'invalidConsumeAllocationCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'invalidGrantConservationCount' IS DISTINCT FROM '0'
      OR repair_row."after_snapshot"->>'ledgerStatus' IS DISTINCT FROM 'RECONCILED_V2'
      OR (repair_row."after_snapshot"->>'ledgerVersion')::INTEGER IS DISTINCT FROM 2
      OR repair_row."after_snapshot"->>'throughTransactionId'
        IS DISTINCT FROM account_row."balance_grant_ledger_through_transaction_id"
      OR ((repair_row."after_snapshot"->>'reconciledAt')::TIMESTAMPTZ AT TIME ZONE 'UTC')
        IS DISTINCT FROM account_row."balance_grant_ledger_reconciled_at"
    THEN
      RAISE EXCEPTION 'balance ledger promotion repair snapshot mismatch: %', target_account_id
        USING ERRCODE = '23514';
    END IF;
  END IF;
END
$function$;

DO $$
DECLARE
  path_def TEXT;
  promo_def TEXT;
  replay_def TEXT;
BEGIN
  SELECT pg_get_functiondef(
    'public.assert_balance_transaction_unique_wallet_path(text,numeric)'::regprocedure
  ) INTO path_def;
  SELECT pg_get_functiondef(
    'public.assert_balance_ledger_canonical_replay(text,text,text,text,text,text[])'::regprocedure
  ) INTO replay_def;
  SELECT pg_get_functiondef(
    'public.assert_balance_ledger_canonical_promotion(text,text,boolean)'::regprocedure
  ) INTO promo_def;

  IF position('wallet_delta_usd' IN path_def) = 0 THEN
    RAISE EXCEPTION 'gross wallet path did not learn wallet_delta_usd';
  END IF;
  IF position('sequenced cash path does not reach wallet' IN path_def) = 0 THEN
    RAISE EXCEPTION 'gross wallet path did not learn the cash-chain tail check';
  END IF;
  IF position('candidate_nature = ''BONUS''' IN replay_def) = 0
    OR position('wallet_delta_usd' IN replay_def) = 0 THEN
    RAISE EXCEPTION 'gross replay did not learn bonus/wallet_delta hole-fill';
  END IF;
  IF position('s."debt_source" = ''BILL_DEBIT''' IN promo_def) = 0 THEN
    RAISE EXCEPTION 'gross promotion did not learn BILL_DEBIT residuals';
  END IF;
  IF position('THEN 1' IN promo_def) > 0 THEN
    RAISE EXCEPTION 'gross promotion still requires exactly one debt allocation';
  END IF;
  IF position('grant_as_of' IN promo_def) = 0 THEN
    RAISE EXCEPTION 'gross promotion did not learn the financial-now grant window';
  END IF;
END
$$;
