CREATE TABLE public.obligation_log (
  request_key text PRIMARY KEY,
  command text NOT NULL,
  args jsonb NOT NULL,
  result_id bigint NOT NULL,
  before_state jsonb,
  after_state jsonb NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  actor text NOT NULL DEFAULT CURRENT_USER
);
