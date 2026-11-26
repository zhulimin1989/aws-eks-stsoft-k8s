BEGIN;
SET LOCAL lock_timeout = '5s';

-- 只收部署后的 Kafka 投递，不回填或重解释历史资金记录。
CREATE TABLE billing_usage_ingress (
  id BIGSERIAL PRIMARY KEY,
  topic TEXT NOT NULL,
  partition INTEGER NOT NULL CHECK (partition >= 0),
  source_offset BIGINT NOT NULL CHECK (source_offset >= 0),
  request_id TEXT NOT NULL,
  ordering_key TEXT NOT NULL,
  ordering_sequence BIGINT,
  payload JSONB NOT NULL,
  source_value BYTEA NOT NULL,
  source_key BYTEA,
  source_timestamp TEXT,
  authentication_headers JSONB NOT NULL,
  authenticated BOOLEAN NOT NULL,
  source_hash TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'RECEIVING' CHECK (state IN ('RECEIVING','PENDING','PROCESSING','SUCCEEDED')),
  block_partition BOOLEAN NOT NULL DEFAULT FALSE,
  attempts INTEGER NOT NULL DEFAULT 0,
  next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
  lease_id TEXT,
  lease_until TIMESTAMPTZ,
  last_error TEXT,
  received_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  completed_at TIMESTAMPTZ,
  UNIQUE(topic,partition,source_offset),
  CHECK ((state='PROCESSING') = (lease_id IS NOT NULL AND lease_until IS NOT NULL))
);
CREATE INDEX billing_usage_ingress_due ON billing_usage_ingress(next_attempt_at,id) WHERE state<>'SUCCEEDED';
CREATE INDEX billing_usage_ingress_request ON billing_usage_ingress(request_id) WHERE state<>'SUCCEEDED';
CREATE INDEX billing_usage_ingress_order ON billing_usage_ingress(ordering_key,ordering_sequence,id) WHERE state<>'SUCCEEDED';
CREATE UNIQUE INDEX billing_usage_ingress_account_processing ON billing_usage_ingress(ordering_key) WHERE state='PROCESSING';
CREATE INDEX billing_usage_ingress_expired ON billing_usage_ingress(lease_until) WHERE state='PROCESSING';
CREATE INDEX billing_usage_ingress_blocked_partition ON billing_usage_ingress(topic,partition,source_offset)
  WHERE block_partition AND state<>'SUCCEEDED';

CREATE FUNCTION billing_usage_ingress_immutable() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'billing usage ingress evidence is immutable'; END IF;
  IF (to_jsonb(OLD)-ARRAY['state','ordering_key','ordering_sequence','block_partition','attempts','next_attempt_at','lease_id','lease_until','last_error','completed_at'])
    IS DISTINCT FROM (to_jsonb(NEW)-ARRAY['state','ordering_key','ordering_sequence','block_partition','attempts','next_attempt_at','lease_id','lease_until','last_error','completed_at'])
    OR (OLD.state<>'RECEIVING' AND (OLD.ordering_key IS DISTINCT FROM NEW.ordering_key OR OLD.ordering_sequence IS DISTINCT FROM NEW.ordering_sequence))
    OR (OLD.state<>'RECEIVING' AND NEW.state='RECEIVING')
    OR (OLD.state='SUCCEEDED' AND NEW IS DISTINCT FROM OLD)
  THEN RAISE EXCEPTION 'billing usage ingress evidence is immutable'; END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER billing_usage_ingress_immutable BEFORE UPDATE OR DELETE ON billing_usage_ingress
  FOR EACH ROW EXECUTE FUNCTION billing_usage_ingress_immutable();

CREATE TABLE billing_accounting_reconciliation_runs (
  id TEXT PRIMARY KEY,
  slot BIGINT NOT NULL UNIQUE,
  state TEXT NOT NULL CHECK (state IN ('RUNNING','SUCCEEDED','FAILED')),
  lease_id TEXT NOT NULL,
  lease_until TIMESTAMPTZ NOT NULL,
  started_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  completed_at TIMESTAMPTZ,
  report JSONB,
  last_error TEXT
);
CREATE INDEX billing_accounting_reconciliation_expired ON billing_accounting_reconciliation_runs(lease_until) WHERE state='RUNNING';
COMMIT;
