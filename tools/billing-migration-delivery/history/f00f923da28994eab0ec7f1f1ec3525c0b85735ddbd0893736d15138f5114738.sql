-- 全额结清要清空 credit_due_at，同时保留 approved_credit_usd 原值。
-- 旧检查要求分类完成且批准信用 > 0 时到期时间必须存在，结清更新会被拒绝。
-- 已写入 settled_at 的行允许到期时间为空；未结清的行规则不变。

ALTER TABLE "balance_consumption_allocations"
  DROP CONSTRAINT IF EXISTS "balance_allocations_approved_credit_due_check";

ALTER TABLE "balance_consumption_allocations"
  ADD CONSTRAINT "balance_allocations_approved_credit_due_check"
  CHECK (
    NOT "funding_classification_complete"
    OR "approved_credit_usd" = 0
    OR "settled_at" IS NOT NULL
    OR (
      "credit_policy_snapshot_complete"
      AND "credit_terms_days" IS NOT NULL
      AND "credit_terms_days" > 0
      AND "credit_due_at" IS NOT NULL
    )
  );
