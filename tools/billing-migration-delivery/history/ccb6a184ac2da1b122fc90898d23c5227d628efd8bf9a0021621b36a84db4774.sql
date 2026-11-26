-- Enterprise v3, gateway layer: add the voucher leg to the funding reservation.
--
-- Problem this fixes (incident §7.9).
-- The v3 gross ledger splits a charge into four legs:
--   paid/cash, voucher, approved credit, unapproved debt
-- (see 20261027002200_enterprise_gross_ledger_followups for token_usage).
-- The gateway reservation layer was never migrated. It still carries the v2
-- three-leg identity:
--   reserved_amount_usd = collected_usd + approved_credit_usd + unapproved_debt_usd
-- and has no voucher column at all.
--
-- The v3 writer (billing.service.ts reserveGatewayBalanceFunding) now does:
--   voucherUsd    = min(reserved, non-expiring voucher capacity)
--   afterVoucher  = reserved - voucherUsd
--   reserved      = afterVoucher + voucherUsd
--   collected/approved/debt sum to afterVoucher
-- Hence reserved - (collected + approved + debt) == voucherUsd. With the
-- three-leg CHECK still in place, any reservation with voucherUsd > 0 violates
-- the constraint and the INSERT fails with 23514.
--
-- Evidence from the UAT database (read-only):
--  * 147 voucher-funded reservation slices exist, all created before
--    2026-10-26; collected_usd covered the voucher on every one of them
--    (v2 semantics: the voucher was cash).
--  * zero voucher slices exist after 2026-10-26, and zero reservation
--    payloads carry voucherGrantSlices, although 3,945 reservations were
--    created in that window.
-- So voucher-funded reservations are not rare, they are impossible.
--
-- Note the CHECK itself is not wrong. It is the correct expression of the v2
-- model. The defect is that nothing moved it when the model changed. This
-- migration moves it.
--
-- Scope. This migration only unblocks writing the reservation. It does not
-- touch grant expiry; that cash-leg correction is 20261101000200.

-- ---------------------------------------------------------------------------
-- 1. The missing leg.
-- ---------------------------------------------------------------------------
ALTER TABLE "gateway_usage_funding_reservations"
  ADD COLUMN IF NOT EXISTS "voucher_usd" DECIMAL(20,12) NOT NULL DEFAULT 0;

-- Existing rows are all three-leg consistent (the old CHECK is still enforced
-- on them) and receive voucher_usd = 0, so the four-leg identity holds for
-- every stored row without a backfill. VALIDATE below proves that rather than
-- assuming it.
ALTER TABLE "gateway_usage_funding_reservations"
  DROP CONSTRAINT IF EXISTS "gateway_usage_funding_reservations_amount_check";

ALTER TABLE "gateway_usage_funding_reservations"
  ADD CONSTRAINT "gateway_usage_funding_reservations_amount_check" CHECK (
    "reserved_amount_usd" >= 0
    AND "collected_usd" >= 0
    AND "voucher_usd" >= 0
    AND "approved_credit_usd" >= 0
    AND "unapproved_debt_usd" >= 0
    AND "credit_configured_limit_usd" >= 0
    AND "credit_limit_usd" >= 0
    AND "reserved_amount_usd" =
      "collected_usd" + "voucher_usd"
      + "approved_credit_usd" + "unapproved_debt_usd"
  ) NOT VALID;

ALTER TABLE "gateway_usage_funding_reservations"
  VALIDATE CONSTRAINT "gateway_usage_funding_reservations_amount_check";

-- ---------------------------------------------------------------------------
-- 2. The financial snapshot is immutable; the new leg joins the snapshot.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  definition TEXT;
  occurrences INT;
BEGIN
  SELECT replace(pg_get_functiondef(
    'enforce_gateway_usage_funding_reservation_immutability()'::regprocedure
  ), E'\r', '') INTO definition;

  -- NEW branch
  BEGIN
    occurrences := (
      length(definition)
      - length(replace(
        definition,
        'NEW."reserved_amount_usd", NEW."collected_usd",',
        ''
      ))
    ) / length('NEW."reserved_amount_usd", NEW."collected_usd",');
    IF occurrences <> 1 THEN
      RAISE EXCEPTION 'immutability NEW snapshot anchor count % (want 1)', occurrences;
    END IF;
    definition := replace(
      definition,
      'NEW."reserved_amount_usd", NEW."collected_usd",',
      'NEW."reserved_amount_usd", NEW."collected_usd", NEW."voucher_usd",'
    );

    occurrences := (
      length(definition)
      - length(replace(
        definition,
        'OLD."reserved_amount_usd", OLD."collected_usd",',
        ''
      ))
    ) / length('OLD."reserved_amount_usd", OLD."collected_usd",');
    IF occurrences <> 1 THEN
      RAISE EXCEPTION 'immutability OLD snapshot anchor count % (want 1)', occurrences;
    END IF;
    definition := replace(
      definition,
      'OLD."reserved_amount_usd", OLD."collected_usd",',
      'OLD."reserved_amount_usd", OLD."collected_usd", OLD."voucher_usd",'
    );

    EXECUTE definition;
  END;
END
$$;

-- ---------------------------------------------------------------------------
-- 3. A grant hold may now cover collected + voucher, not collected alone.
-- ---------------------------------------------------------------------------
-- Without this the voucher slice is still rejected: the hold trigger compares
-- the running slice total against collected_usd only, so any voucher slice
-- pushes it over the limit.
DO $$
DECLARE
  definition TEXT;
  occurrences INT;
  anchor TEXT;
  replacement TEXT;
BEGIN
  SELECT replace(pg_get_functiondef(
    'validate_gateway_usage_funding_grant_hold()'::regprocedure
  ), E'\r', '') INTO definition;

  anchor := '> reservation_collected_usd THEN';
  replacement := $r$> reservation_collected_usd + COALESCE((
          SELECT reservation_leg."voucher_usd"
          FROM "gateway_usage_funding_reservations" reservation_leg
          WHERE reservation_leg."id" = NEW."funding_reservation_id"
        ), 0) THEN$r$;
  anchor := replace(anchor, E'\r', '');
  replacement := replace(replacement, E'\r', '');

  occurrences := (
    length(definition) - length(replace(definition, anchor, ''))
  ) / length(anchor);
  IF occurrences <> 1 THEN
    RAISE EXCEPTION 'grant hold collected anchor count % (want 1)', occurrences;
  END IF;

  EXECUTE replace(definition, anchor, replacement);
END
$$;

-- ---------------------------------------------------------------------------
-- 4. Slice conservation, enforced at commit.
-- ---------------------------------------------------------------------------
-- The four-leg identity bounds the reservation total. It says nothing about
-- how the amount is distributed across grants, so a voucher leg could still
-- be written without matching slices, or slices could be written without
-- filling the declared legs. The bill side already carries an allocation
-- conservation guard (20261027001600). This is the reservation-side
-- counterpart.
--
-- Deferred: slices are inserted row by row right after the reservation, so the
-- totals are only complete at COMMIT.
CREATE OR REPLACE FUNCTION assert_gateway_funding_reservation_slice_conservation()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
DECLARE
  reservation_row RECORD;
  voucher_hold_usd NUMERIC;
  cash_hold_usd NUMERIC;
BEGIN
  SELECT "id", "collected_usd", "voucher_usd"
    INTO reservation_row
  FROM "gateway_usage_funding_reservations"
  WHERE "id" = COALESCE(NEW."funding_reservation_id", OLD."funding_reservation_id");

  -- Reservation removed in this transaction: nothing to conserve.
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT
    COALESCE(SUM(hold."amount_usd") FILTER (
      WHERE grant_row."source" = 'VOUCHER'
    ), 0),
    COALESCE(SUM(hold."amount_usd") FILTER (
      WHERE grant_row."source" <> 'VOUCHER'
    ), 0)
  INTO voucher_hold_usd, cash_hold_usd
  FROM "gateway_usage_funding_reservation_grants" hold
  JOIN "balance_grants" grant_row ON grant_row."id" = hold."balance_grant_id"
  WHERE hold."funding_reservation_id" = reservation_row."id";

  IF voucher_hold_usd IS DISTINCT FROM reservation_row."voucher_usd"
    OR cash_hold_usd IS DISTINCT FROM reservation_row."collected_usd"
  THEN
    RAISE EXCEPTION
      'gateway funding reservation slice conservation invalid reservation=% voucher_hold=% voucher_leg=% cash_hold=% cash_leg=%',
      reservation_row."id",
      voucher_hold_usd,
      reservation_row."voucher_usd",
      cash_hold_usd,
      reservation_row."collected_usd"
      USING ERRCODE = '23514';
  END IF;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS gateway_usage_funding_reservation_grants_conserve
  ON "gateway_usage_funding_reservation_grants";

CREATE CONSTRAINT TRIGGER gateway_usage_funding_reservation_grants_conserve
  AFTER INSERT OR UPDATE OR DELETE ON "gateway_usage_funding_reservation_grants"
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  EXECUTE FUNCTION assert_gateway_funding_reservation_slice_conservation();
