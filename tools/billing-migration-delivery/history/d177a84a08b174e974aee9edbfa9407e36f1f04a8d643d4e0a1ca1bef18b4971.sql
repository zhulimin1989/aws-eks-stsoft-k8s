-- RT-03 Plan A: represent a late-created expiry audit as an append-only proof
-- of its original financial attribution time. This migration never rewrites
-- balance_grant_expiries or balance_grants.
SET lock_timeout = '5s';
SET statement_timeout = '30s';

CREATE TABLE "balance_grant_late_expiry_adjustments" (
  "id" TEXT NOT NULL DEFAULT gen_random_uuid()::TEXT,
  "operation_key" TEXT NOT NULL,
  "proof_version" INTEGER NOT NULL DEFAULT 1,
  "billing_account_id" TEXT NOT NULL,
  "balance_grant_id" TEXT NOT NULL,
  "balance_grant_expiry_id" TEXT NOT NULL,
  "attributed_at" TIMESTAMP(3) NOT NULL,
  "audit_created_at" TIMESTAMP(3) NOT NULL,
  "evidence_sha256" TEXT NOT NULL,
  "finance_approval_ref" TEXT NOT NULL,
  "technical_approval_ref" TEXT NOT NULL,
  "database_identity" UUID NOT NULL,
  "created_at" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,

  CONSTRAINT "balance_grant_late_expiry_adjustments_pkey" PRIMARY KEY ("id"),
  CONSTRAINT "balance_grant_late_expiry_adjustments_operation_key_key"
    UNIQUE ("operation_key"),
  CONSTRAINT "balance_grant_late_expiry_adjustments_balance_grant_id_key"
    UNIQUE ("balance_grant_id"),
  CONSTRAINT "balance_grant_late_expiry_adjustments_expiry_id_key"
    UNIQUE ("balance_grant_expiry_id"),
  CONSTRAINT "balance_grant_late_expiry_adjustments_shape_check" CHECK (
    "proof_version" = 1
    AND btrim("operation_key") <> ''
    AND "evidence_sha256" ~ '^[0-9a-f]{64}$'
    AND "evidence_sha256" <> repeat('0', 64)
    AND btrim("finance_approval_ref") <> ''
    AND btrim("technical_approval_ref") <> ''
    AND btrim("finance_approval_ref") <> btrim("technical_approval_ref")
    AND "audit_created_at" > "attributed_at"
  ),
  CONSTRAINT "balance_grant_late_expiry_adjustments_account_fkey"
    FOREIGN KEY ("billing_account_id") REFERENCES "billing_accounts"("id")
    ON DELETE RESTRICT ON UPDATE CASCADE,
  CONSTRAINT "balance_grant_late_expiry_adjustments_grant_fkey"
    FOREIGN KEY ("balance_grant_id") REFERENCES "balance_grants"("id")
    ON DELETE RESTRICT ON UPDATE CASCADE,
  CONSTRAINT "balance_grant_late_expiry_adjustments_expiry_fkey"
    FOREIGN KEY ("balance_grant_expiry_id") REFERENCES "balance_grant_expiries"("id")
    ON DELETE RESTRICT ON UPDATE CASCADE
);

CREATE INDEX "balance_grant_late_expiry_adjustments_account_attributed_idx"
  ON "balance_grant_late_expiry_adjustments" ("billing_account_id", "attributed_at");

CREATE OR REPLACE FUNCTION "validate_balance_grant_late_expiry_adjustment"()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  control_row "balance_ledger_rollout_control"%ROWTYPE;
  current_system_identifier NUMERIC(20, 0);
  current_database_oid OID;
  grant_row "balance_grants"%ROWTYPE;
  expiry_row "balance_grant_expiries"%ROWTYPE;
  account_ledger_status TEXT;
  account_ledger_version INTEGER;
BEGIN
  SELECT * INTO control_row
  FROM "balance_ledger_rollout_control"
  WHERE "id" = 1
  FOR SHARE;

  SELECT "system_identifier"::NUMERIC(20, 0)
    INTO current_system_identifier
  FROM pg_control_system();
  SELECT oid INTO current_database_oid
  FROM pg_database
  WHERE datname = current_database();

  SELECT * INTO grant_row
  FROM "balance_grants"
  WHERE "id" = NEW."balance_grant_id"
  FOR SHARE;
  SELECT * INTO expiry_row
  FROM "balance_grant_expiries"
  WHERE "id" = NEW."balance_grant_expiry_id"
  FOR SHARE;
  SELECT
    "balance_grant_ledger_status",
    "balance_grant_ledger_version"
  INTO account_ledger_status, account_ledger_version
  FROM "billing_accounts"
  WHERE "id" = NEW."billing_account_id"
  FOR SHARE;

  IF control_row."phase" IS DISTINCT FROM 'V2_CONTRACT'
    OR control_row."database_name" IS DISTINCT FROM current_database()
    OR control_row."database_identity" IS DISTINCT FROM NEW."database_identity"
    OR control_row."database_system_identifier" IS DISTINCT FROM current_system_identifier
    OR control_row."database_oid" IS DISTINCT FROM current_database_oid
    OR account_ledger_status IS DISTINCT FROM 'RECONCILED_V2'
    OR account_ledger_version IS DISTINCT FROM 2
    OR grant_row."billing_account_id" IS DISTINCT FROM NEW."billing_account_id"
    OR grant_row."is_expired" IS DISTINCT FROM TRUE
    OR grant_row."expires_at" IS NULL
    OR grant_row."expires_at" IS DISTINCT FROM NEW."attributed_at"
    OR expiry_row."balance_grant_id" IS DISTINCT FROM NEW."balance_grant_id"
    OR expiry_row."billing_account_id" IS DISTINCT FROM NEW."billing_account_id"
    OR expiry_row."created_at" IS DISTINCT FROM NEW."audit_created_at"
  THEN
    RAISE EXCEPTION
      'late expiry adjustment proof mismatch operation=% grant=%',
      NEW."operation_key", NEW."balance_grant_id"
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END
$$;

CREATE OR REPLACE FUNCTION "reject_balance_grant_late_expiry_adjustment_mutation"()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION
    'balance grant late expiry adjustment is append-only: %', OLD."id"
    USING ERRCODE = '23514';
END
$$;

CREATE TRIGGER "balance_grant_late_expiry_adjustment_insert_guard"
BEFORE INSERT ON "balance_grant_late_expiry_adjustments"
FOR EACH ROW EXECUTE FUNCTION "validate_balance_grant_late_expiry_adjustment"();

CREATE TRIGGER "balance_grant_late_expiry_adjustment_append_only"
BEFORE UPDATE OR DELETE ON "balance_grant_late_expiry_adjustments"
FOR EACH ROW EXECUTE FUNCTION "reject_balance_grant_late_expiry_adjustment_mutation"();

COMMENT ON TABLE "balance_grant_late_expiry_adjustments" IS
  'Append-only proof that a late-created immutable expiry audit belongs to the grant expires_at financial boundary.';
