-- Follow-ups for the gross ledger:
--   * voucher bonus is not cash collected
--   * accounts the voucher cash repair had to skip are listed, not dropped
--   * the old (account, month, note) write-off unique index no longer blocks a new receipt

ALTER TABLE "token_usage"
  ADD COLUMN IF NOT EXISTS "customer_voucher_consumed_usd" DECIMAL(20,12) NOT NULL DEFAULT 0;

ALTER TABLE "token_usage" DROP CONSTRAINT IF EXISTS "token_usage_customer_funding_classification_check";
ALTER TABLE "token_usage"
  ADD CONSTRAINT "token_usage_customer_funding_classification_check" CHECK (
    "customer_charge_usd" >= 0
    AND "customer_collected_usd" >= 0
    AND "customer_voucher_consumed_usd" >= 0
    AND "customer_approved_receivable_usd" >= 0
    AND "customer_unapproved_debt_usd" >= 0
    AND (
      NOT "customer_funding_classification_complete"
      OR "customer_collected_usd"
        + "customer_voucher_consumed_usd"
        + "customer_approved_receivable_usd"
        + "customer_unapproved_debt_usd" = "customer_charge_usd"
    )
  ) NOT VALID;
-- Existing rows stay valid under the old three-way split. New writes must
-- include customer_voucher_consumed_usd. VALIDATE is deferred so rows that
-- temporarily folded a voucher into collected are not rejected on deploy.

CREATE TABLE IF NOT EXISTS "enterprise_voucher_cash_repair_gaps" (
  "billing_account_id" TEXT PRIMARY KEY,
  "cash_usd" DECIMAL(20,12) NOT NULL,
  "active_grant_usd" DECIMAL(20,12) NOT NULL,
  "detected_at" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP
);

INSERT INTO "enterprise_voucher_cash_repair_gaps" (
  "billing_account_id",
  "cash_usd",
  "active_grant_usd"
)
SELECT
  w."billing_account_id",
  w."cash_usd",
  COALESCE(g.active_grant_usd, 0)
FROM "account_wallets" w
JOIN "billing_accounts" a ON a."id" = w."billing_account_id"
LEFT JOIN (
  SELECT
    grant_row."billing_account_id",
    SUM(
      grant_row."remaining_amount_usd"
      - CASE
          WHEN grant_row."source" = 'VOUCHER'
            THEN grant_row."remaining_bonus_amount_usd"
          ELSE 0
        END
    ) AS active_grant_usd
  FROM "balance_grants" grant_row
  WHERE grant_row."is_expired" = FALSE
    AND (grant_row."expires_at" IS NULL OR grant_row."expires_at" > NOW())
  GROUP BY grant_row."billing_account_id"
) g ON g."billing_account_id" = w."billing_account_id"
WHERE a."deleted_at" IS NULL
  AND w."cash_usd" IS DISTINCT FROM COALESCE(g.active_grant_usd, 0)
ON CONFLICT ("billing_account_id") DO NOTHING;

DROP INDEX IF EXISTS "enterprise_bill_write_off_receipt_month_key";
