-- Standalone because CREATE INDEX CONCURRENTLY cannot run in a transaction.
-- Supports finance consumption summaries that first restrict immutable
-- allocation facts by direct product and Shanghai accounting-month range.
CREATE INDEX CONCURRENTLY "balance_allocations_product_created_id_idx"
  ON "balance_consumption_allocations"("product_id", "created_at", "id");
