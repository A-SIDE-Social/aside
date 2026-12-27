import { getClient, query } from '../db/pool';
import { lockMediaKeys } from '../lib/mediaOwnership';
import { deleteStorageObjects } from '../storage';

export async function processMediaDeletionQueue(limit = 500): Promise<number> {
  // Failed or abandoned uploads are never kept indefinitely. Deleting the
  // reservation queues its private object through the same durable trigger.
  await query(`DELETE FROM post_voice_captions
    WHERE post_id IS NULL AND created_at < NOW() - INTERVAL '24 hours'`);
  const { rows } = await query<{ object_key: string }>(
    `UPDATE media_deletion_queue
        SET attempts = attempts + 1,
            last_attempt_at = NOW(),
            last_error = NULL
      WHERE object_key IN (
        SELECT object_key
          FROM media_deletion_queue
         WHERE not_before <= NOW()
           AND (last_attempt_at IS NULL
            OR last_attempt_at < NOW() - INTERVAL '5 minutes')
         ORDER BY enqueued_at ASC
         LIMIT $1
         FOR UPDATE SKIP LOCKED
      )
      RETURNING object_key`,
    [limit],
  );
  if (rows.length === 0) return 0;

  const keys = rows.map((row) => row.object_key);
  const client = await getClient();
  try {
    // Keep the locks until storage confirms, or a post could attach a key
    // we're about to delete.
    await client.query('BEGIN');
    await lockMediaKeys(client, keys);
    const { rows: unused } = await client.query<{ k: string }>(
      'SELECT k FROM unnest($1::text[]) AS k WHERE NOT media_key_in_use(k)', [keys]);
    const removable = unused.map((row) => row.k);
    if (removable.length) await deleteStorageObjects(removable);
    await client.query('DELETE FROM media_objects WHERE object_key = ANY($1::text[])', [removable]);
    await client.query('DELETE FROM media_deletion_queue WHERE object_key = ANY($1::text[])', [keys]);
    await client.query('COMMIT');
    return keys.length;
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    const message = err instanceof Error ? err.message : String(err);
    await query(
      `UPDATE media_deletion_queue
          SET last_error = $2
        WHERE object_key = ANY($1::text[])`,
      [keys, message.slice(0, 1000)],
    );
    throw err;
  } finally {
    client.release();
  }
}
