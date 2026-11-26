-- Standalone because CREATE INDEX CONCURRENTLY cannot run in a transaction.
-- Supports finance balance overview queries that restrict ledger transactions
-- by direct product before applying cumulative or accounting-month boundaries.
CREATE INDEX CONCURRENTLY "balance_transactions_product_created_id_idx"
  ON "balance_transactions"("product_id", "created_at", "id");
