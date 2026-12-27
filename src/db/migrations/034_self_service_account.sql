ALTER TABLE email_otps DROP CONSTRAINT email_otps_purpose_check;
ALTER TABLE email_otps ADD CONSTRAINT email_otps_purpose_check
  CHECK (purpose IN ('login', 'messaging-device-change', 'email-change-current', 'email-change-new',
    'account-deletion'));

-- Set once a device has signed a claim with its identity key.
ALTER TABLE device_keys ADD COLUMN identity_verified_at timestamptz;

-- One outstanding challenge per login session. Deleted on use.
CREATE TABLE device_key_challenges (
  session_id uuid PRIMARY KEY REFERENCES refresh_tokens(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  device_key_id uuid NOT NULL REFERENCES device_keys(id) ON DELETE CASCADE,
  nonce bytea NOT NULL,
  expires_at timestamptz NOT NULL
);
CREATE INDEX device_key_challenges_user ON device_key_challenges (user_id);
CREATE INDEX device_key_challenges_key ON device_key_challenges (device_key_id);

CREATE INDEX messages_last_unencrypted ON messages (conversation_id, created_at DESC)
  WHERE ciphertext IS NULL;
