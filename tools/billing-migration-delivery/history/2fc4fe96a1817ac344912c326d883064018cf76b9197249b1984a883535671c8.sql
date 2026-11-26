-- v3 毛额账约束补 VALIDATE。
-- 这些约束加的时候用 NOT VALID 避免锁表扫描；各自的回填已经保证存量行满足，
-- 所以这里逐个 VALIDATE（SHARE UPDATE EXCLUSIVE，不阻塞读写，只挡并发 DDL）。
-- 只校验本批 v3 约束；更早年代的 NOT VALID 约束存量可能违规，不在本迁移范围。

ALTER TABLE "account_wallets"
  VALIDATE CONSTRAINT "account_wallets_cash_nonnegative_check";
ALTER TABLE "account_wallets"
  VALIDATE CONSTRAINT "account_wallets_arrears_nonnegative_check";

ALTER TABLE "balance_consumption_allocations"
  VALIDATE CONSTRAINT "balance_consumption_allocations_write_down_nonnegative_check";

ALTER TABLE "enterprise_credit_settlements"
  VALIDATE CONSTRAINT "enterprise_credit_settlements_amount_parts_check";

-- token_usage 行数大：VALIDATE 全表扫描但只持轻锁；若有历史行把券折进
-- customer_collected_usd，四项等式仍然成立（券列 0 + 现金含券 = charge），
-- 所以校验应当通过。失败则说明存在真正的拆分缺口，应停下排查而不是跳过。
ALTER TABLE "token_usage"
  VALIDATE CONSTRAINT "token_usage_customer_funding_classification_check";
