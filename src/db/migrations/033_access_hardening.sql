-- No FK: rows must survive account deletion until the object is removed.
CREATE TABLE media_objects (
  object_key text PRIMARY KEY,
  owner_user_id uuid NOT NULL,
  purpose text NOT NULL CHECK (purpose IN ('post', 'story', 'avatar')),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX media_objects_owner ON media_objects (owner_user_id);

ALTER TABLE media_deletion_queue
  ADD COLUMN not_before timestamptz NOT NULL DEFAULT now();

-- Old rows can hold full URLs.
CREATE FUNCTION media_key_matches(stored text, key text) RETURNS boolean AS $$
  SELECT stored = key OR (stored ~* '^https?://'
    AND right(split_part(split_part(stored, '?', 1), '#', 1), length(key) + 1) = '/' || key)
$$ LANGUAGE sql IMMUTABLE;

CREATE FUNCTION media_key_in_use(key text, ignored_user uuid DEFAULT NULL) RETURNS boolean AS $$
  SELECT EXISTS (SELECT 1 FROM users u
      WHERE u.id IS DISTINCT FROM ignored_user AND media_key_matches(u.avatar_url, key))
    OR EXISTS (SELECT 1 FROM post_media m JOIN posts p ON p.id = m.post_id
      WHERE p.user_id IS DISTINCT FROM ignored_user
        AND (media_key_matches(m.media_url, key) OR media_key_matches(m.thumbnail_url, key)))
    OR EXISTS (SELECT 1 FROM stories s
      WHERE s.user_id IS DISTINCT FROM ignored_user AND media_key_matches(s.media_url, key))
    OR EXISTS (SELECT 1 FROM messages g
      WHERE g.sender_id IS DISTINCT FROM ignored_user AND media_key_matches(g.media_url, key))
    OR EXISTS (SELECT 1 FROM dm_attachment_objects d
      WHERE d.uploaded_by_user_id IS DISTINCT FROM ignored_user AND d.object_key = key)
    OR EXISTS (SELECT 1 FROM post_voice_captions v
      WHERE v.uploaded_by_user_id IS DISTINCT FROM ignored_user AND v.object_key = key)
$$ LANGUAGE sql STABLE;

-- Objects with no recorded owner are held for 30 days.
CREATE OR REPLACE FUNCTION enqueue_deleted_user_media()
RETURNS trigger AS $$
BEGIN
  INSERT INTO media_deletion_queue (object_key, not_before)
  SELECT DISTINCT media.object_key,
    CASE WHEN media.object_key LIKE 'avatar-%'
           OR EXISTS (SELECT 1 FROM media_objects o
                WHERE o.object_key = media.object_key AND o.owner_user_id = OLD.id)
           OR EXISTS (SELECT 1 FROM dm_attachment_objects d
                WHERE d.object_key = media.object_key AND d.uploaded_by_user_id = OLD.id)
         THEN now() ELSE now() + INTERVAL '30 days' END
  FROM (
    SELECT OLD.avatar_url
    UNION ALL
    SELECT pm.media_url
      FROM post_media pm JOIN posts p ON p.id = pm.post_id
      WHERE p.user_id = OLD.id
    UNION ALL
    SELECT pm.thumbnail_url
      FROM post_media pm JOIN posts p ON p.id = pm.post_id
      WHERE p.user_id = OLD.id
    UNION ALL
    SELECT s.media_url FROM stories s WHERE s.user_id = OLD.id
    UNION ALL
    SELECT m.media_url
      FROM messages m
      WHERE m.sender_id = OLD.id
         OR m.recipient_id = OLD.id
         OR m.conversation_id IN (
           SELECT c.id FROM conversations c
           WHERE c.conversation_type = 'direct'
             AND (c.user_a_id = OLD.id OR c.user_b_id = OLD.id)
         )
    UNION ALL
    SELECT d.object_key
      FROM dm_attachment_objects d
      WHERE d.uploaded_by_user_id = OLD.id
  ) AS media(object_key)
  WHERE media.object_key IS NOT NULL
    AND media.object_key != ''
    AND media.object_key !~* '^https?://'
    AND NOT EXISTS (SELECT 1 FROM media_objects o
      WHERE o.object_key = media.object_key AND o.owner_user_id <> OLD.id)
    AND NOT EXISTS (SELECT 1 FROM dm_attachment_objects d
      WHERE d.object_key = media.object_key AND d.uploaded_by_user_id <> OLD.id)
    AND NOT EXISTS (SELECT 1 FROM post_voice_captions v
      WHERE v.object_key = media.object_key AND v.uploaded_by_user_id <> OLD.id)
  ON CONFLICT (object_key) DO NOTHING;

  -- User-targeted audit payloads can contain before/after email addresses.
  -- Keep the action/timestamp trail but remove its target-specific payload.
  UPDATE admin_audit
     SET details = NULL
   WHERE target_user_id = OLD.id;

  RETURN OLD;
END;
$$ LANGUAGE plpgsql;

-- Existing plaintext messages keep envelope_type = 'legacy_plaintext'.
UPDATE conversations SET is_e2ee = true WHERE is_e2ee IS DISTINCT FROM true;
ALTER TABLE conversations ALTER COLUMN is_e2ee SET DEFAULT true;

-- Backs the per-peer bundle limit. Rows are pruned after a day.
CREATE TABLE key_bundle_fetches (
  requester_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  target_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  fetched_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX key_bundle_fetches_pair ON key_bundle_fetches (requester_id, target_id, fetched_at);
CREATE INDEX key_bundle_fetches_age ON key_bundle_fetches (fetched_at);
