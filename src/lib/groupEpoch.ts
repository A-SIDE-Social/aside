import type { PoolClient } from 'pg';

/** Makes every other member of this person's groups send them a fresh group key. */
export async function bumpGroupEpochs(client: PoolClient, userId: string): Promise<void> {
  // Locked in the same order every time, since people who share groups can do
  // this at the same moment.
  await client.query(`UPDATE conversations SET epoch=epoch+1 WHERE id IN (
    SELECT id FROM conversations WHERE conversation_type='group' AND is_e2ee=true
      AND id IN (SELECT conversation_id FROM conversation_members WHERE user_id=$1)
    ORDER BY id FOR UPDATE)`, [userId]);
}
