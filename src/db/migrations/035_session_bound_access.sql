-- Push tokens stop working when the login that registered them ends.
ALTER TABLE device_tokens ADD COLUMN session_id uuid REFERENCES refresh_tokens(id) ON DELETE CASCADE;
CREATE INDEX device_tokens_session ON device_tokens (session_id);

-- Wrong email codes, counted for a day across every code sent to an address.
CREATE TABLE email_otp_failures (
  email_hash text NOT NULL,
  failed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX email_otp_failures_email ON email_otp_failures (email_hash, failed_at);

-- How many new contacts each account has checked recently.
CREATE TABLE contact_lookups (
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  added integer NOT NULL,
  looked_up_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX contact_lookups_user ON contact_lookups (user_id, looked_up_at);
