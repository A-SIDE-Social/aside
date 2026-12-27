import type { PoolClient } from 'pg';
import { query } from '../db/pool';
import { AppError } from '../middleware/errorHandler';

export type MediaPurpose = 'post' | 'story' | 'avatar';

const AVATAR_KEY = /^avatar-[A-Za-z0-9-]{1,100}$/;
// No slashes, which keeps out dm/ and voice-captions/.
const MEDIA_KEY = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,199}$/;

export const isAvatarKey = (value: unknown): value is string =>
  typeof value === 'string' && AVATAR_KEY.test(value);

export function assertMediaKey(value: unknown): asserts value is string {
  if (typeof value !== 'string' || !MEDIA_KEY.test(value) || value.startsWith('avatar-')) {
    throw new AppError(400, 'Each media item needs an uploaded file');
  }
}

export async function recordUpload(key: string, ownerId: string, purpose: MediaPurpose): Promise<void> {
  await query('INSERT INTO media_objects (object_key, owner_user_id, purpose) VALUES ($1, $2, $3)',
    [key, ownerId, purpose]);
}

// Shared with the deletion worker. Held until commit.
export async function lockMediaKeys(client: Pick<PoolClient, 'query'>, keys: string[]): Promise<void> {
  await client.query(`SELECT pg_advisory_xact_lock(hashtextextended('media:' || k, 0))
    FROM (SELECT DISTINCT k FROM unnest($1::text[]) AS k ORDER BY k) AS ordered`, [keys]);
}

/** Must run in the same transaction as the insert. */
export async function claimMediaKeys(
  client: Pick<PoolClient, 'query'>, userId: string, keys: string[],
): Promise<void> {
  if (!keys.length) return;
  await lockMediaKeys(client, keys);
  const { rows } = await client.query(`SELECT 1 FROM unnest($1::text[]) AS k
    WHERE EXISTS (SELECT 1 FROM media_objects o WHERE o.object_key = k AND o.owner_user_id <> $2)
       OR EXISTS (SELECT 1 FROM media_deletion_queue q WHERE q.object_key = k)
       OR media_key_in_use(k, $2)
    LIMIT 1`, [keys, userId]);
  if (rows.length) throw new AppError(400, 'An uploaded file is unavailable. Please upload it again.');
}
