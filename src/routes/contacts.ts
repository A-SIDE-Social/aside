import { Router } from 'express';
import crypto from 'crypto';
import { inTransaction, query } from '../db/pool';
import { asyncHandler, resolveAvatarUrl } from '../helpers';
import { AppError } from '../middleware/errorHandler';
import { writeLimit } from '../middleware/rateLimit';
import { SYSTEM_USER_EMAIL } from '../constants';

const router = Router();

const CONTACT_HASH = /^[0-9a-f]{64}$/;
const MAX_CONTACTS = 5000;
// A real address book changes slowly. Someone checking a list of strangers
// needs new entries every time, so those are what we count.
export const MAX_NEW_CONTACTS_PER_MONTH = 10000;

const saveContacts = (userId: string, contacts: string[]) => inTransaction(async (client) => {
  await client.query('SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE', [userId]);
  await client.query('DELETE FROM contact_hashes WHERE user_id = $1 AND NOT phone_hash = ANY($2::text[])',
    [userId, contacts]);
  await client.query("DELETE FROM contact_lookups WHERE user_id = $1 AND looked_up_at < now() - INTERVAL '30 days'",
    [userId]);
  const { rowCount: added } = await client.query(
    `INSERT INTO contact_hashes (user_id, phone_hash)
     SELECT $1, hash FROM unnest($2::text[]) WITH ORDINALITY AS c(hash, position)
     WHERE NOT EXISTS (SELECT 1 FROM contact_hashes k WHERE k.user_id = $1 AND k.phone_hash = c.hash)
     ORDER BY position
     LIMIT GREATEST(0, $3 - (SELECT COALESCE(SUM(l.added), 0) FROM contact_lookups l WHERE l.user_id = $1))`,
    [userId, contacts, MAX_NEW_CONTACTS_PER_MONTH]);
  if (added) await client.query('INSERT INTO contact_lookups (user_id, added) VALUES ($1, $2)', [userId, added]);
});

/**
 * Hash a phone number (E.164 format) using SHA-256.
 */
function hashPhone(phone: string): string {
  return crypto.createHash('sha256').update(phone).digest('hex');
}

/**
 * POST /sync — Upload hashed phone contacts, get matched A/SIDE users.
 *
 * Body: { hashes: string[] }
 * Response: { matches: [{ id, display_name, avatar_url, is_mutual }] }
 *
 * Pure read-side: stores the caller's contact hashes for future
 * cached `GET /matches` calls and returns matched users with their
 * current `is_mutual` follow state. We do NOT auto-create follows
 * from contact intersections — that surprises users (suddenly
 * following someone they didn't choose) and complicates App Review
 * disclosure. If user A wants to follow B, they tap Connect; if B
 * already followed A, /follows reports the result as mutual and
 * fires the new_mutual notification path automatically.
 */
router.post(
  '/sync',
  writeLimit,
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const hashes = req.body?.hashes;

    if (!Array.isArray(hashes) || hashes.length === 0) {
      throw new AppError(400, 'hashes array is required');
    }

    const contacts = [...new Set(hashes.slice(0, MAX_CONTACTS))]
      .filter((hash): hash is string => typeof hash === 'string' && CONTACT_HASH.test(hash));

    // Ensure the current user's own phone_hash is set
    const { rows: currentUser } = await query(
      'SELECT phone_e164, phone_hash, email_hash FROM users WHERE id = $1',
      [userId],
    );
    if (currentUser.length > 0 && currentUser[0].phone_e164 && !currentUser[0].phone_hash) {
      const myHash = hashPhone(currentUser[0].phone_e164);
      await query('UPDATE users SET phone_hash = $1 WHERE id = $2', [myHash, userId]);
    }

    await saveContacts(userId, contacts);

    // Find matches: other users whose phone_hash or email_hash
    // appears in our uploaded contacts. `is_mutual` reflects the
    // CURRENT follow state — if both directions already exist
    // (organically, not from contact sync) we surface that to the
    // client. We never write to the follows table from this route.
    const { rows: matches } = await query(
      `SELECT u.id, u.display_name, u.avatar_url,
              EXISTS (
                SELECT 1 FROM follows f1
                JOIN follows f2 ON f2.follower_id = f1.followee_id AND f2.followee_id = f1.follower_id
                WHERE f1.follower_id = $1 AND f1.followee_id = u.id
              ) AS is_mutual
       FROM users u
       JOIN contact_hashes ch ON (ch.phone_hash = u.phone_hash OR ch.phone_hash = u.email_hash) AND ch.user_id = $1
       WHERE u.id != $1
         AND u.deleted_at IS NULL
         AND u.email != $2`,
      [userId, SYSTEM_USER_EMAIL],
    );

    // Resolve avatar URLs
    for (const match of matches) {
      if (match.avatar_url) match.avatar_url = resolveAvatarUrl(match.avatar_url, req);
    }

    res.json({ matches });
  }),
);

/**
 * GET /matches — Get cached contact matches from last sync.
 */
router.get(
  '/matches',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;

    const { rows: matches } = await query(
      `SELECT u.id, u.display_name, u.avatar_url,
              EXISTS (
                SELECT 1 FROM follows f1
                JOIN follows f2 ON f2.follower_id = f1.followee_id AND f2.followee_id = f1.follower_id
                WHERE f1.follower_id = $1 AND f1.followee_id = u.id
              ) AS is_mutual
       FROM users u
       JOIN contact_hashes ch ON (ch.phone_hash = u.phone_hash OR ch.phone_hash = u.email_hash) AND ch.user_id = $1
       WHERE u.id != $1
         AND u.deleted_at IS NULL
         AND u.email != $2`,
      [userId, SYSTEM_USER_EMAIL],
    );

    for (const match of matches) {
      if (match.avatar_url) match.avatar_url = resolveAvatarUrl(match.avatar_url, req);
    }

    res.json({ matches });
  }),
);

export default router;
