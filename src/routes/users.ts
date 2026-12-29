import { Router } from 'express';
import { v4 as uuidv4 } from 'uuid';
import { query, getClient } from '../db/pool';
import { asyncHandler, isMutualFollow, presentOwnAccount, resolveAvatarUrl } from '../helpers';
import { AppError } from '../middleware/errorHandler';
import { deleteUserWith } from '../services/userDeletion';
import { requestEmailOtp, verifyEmailOtp } from '../services/emailOtp';
import { sendAccountDeletedNotice } from '../email';
import { currentSession, sessionChanged } from '../lib/session';
import { processMediaDeletionQueue } from '../services/mediaDeletion';
import { authLimit, keyBundleLimit, uploadLimit, usernameLookupLimit } from '../middleware/rateLimit';
import { getPlanLimits, LIMITS, SYSTEM_USER_EMAIL } from '../constants';
import { config } from '../config';
import { getPresignedUploadUrl } from '../storage';
import { SLUG_REGEX } from '../lib/slugs';
import { assertUploadType } from '../lib/uploadTypes';
import { claimMediaKeys, isAvatarKey, recordUpload } from '../lib/mediaOwnership';
import { normalizeDisplayName } from '../lib/displayName';
import { writeLimit } from '../middleware/rateLimit';
import emailChangeRouter from './emailChange';
import { closeEndedConnections } from '../socket';

const router = Router();

router.use('/me/email', emailChangeRouter);

async function canFetchKeyBundle(requesterId: string, targetId: string): Promise<boolean> {
  if (requesterId === targetId) return false;
  if (await isMutualFollow(requesterId, targetId)) return true;

  const { rows } = await query(
    `SELECT 1
     FROM conversation_members requester
     JOIN conversation_members target
       ON target.conversation_id = requester.conversation_id
     WHERE requester.user_id = $1
       AND target.user_id = $2
     LIMIT 1`,
    [requesterId, targetId],
  );
  return rows.length > 0;
}

// GET /me
router.get(
  '/me',
  asyncHandler(async (req: any, res: any) => {
    const { rows } = await query(
      'SELECT * FROM users WHERE id = $1 AND deleted_at IS NULL',
      [req.user!.userId],
    );
    if (rows.length === 0) throw new AppError(404, 'User not found');

    const user = presentOwnAccount(rows[0], req);
    const plan = getPlanLimits(user.subscription_status);
    res.json({
      user,
      plan_limits: {
        feed_history_days: plan.feedHistoryDays,
        max_display_name_length: LIMITS.maxDisplayNameLength,
        max_photos_per_post: LIMITS.maxPhotosPerPost,
        max_groups: LIMITS.maxGroups,
        max_video_story_seconds: LIMITS.maxVideoStorySeconds,
        max_invites: LIMITS.maxInvites,
        max_bio_length: LIMITS.maxBioLength,
        max_caption_length: LIMITS.maxCaptionLength,
        max_comment_length: LIMITS.maxCommentLength,
        max_group_name_length: LIMITS.maxGroupNameLength,
        story_expiration_hours: LIMITS.storyExpirationHours,
      },
    });
  }),
);

// POST /me/upload-url - Get presigned upload URL for avatar media.
// Dedicated endpoint (previously cross-wired to /stories/upload-url). Key
// prefix is `avatars/` so bucket lifecycle rules can target avatars separately.
router.post(
  '/me/upload-url',
  uploadLimit,
  asyncHandler(async (req: any, res: any) => {
    const { content_type } = req.body;
    assertUploadType(content_type, 'images');

    // Flat key (no slash) to stay compatible with the dev upload handler,
    // which resolves a single `:filename` segment. `avatar-` prefix keeps
    // objects identifiable in storage logs / S3 listings.
    const key = `avatar-${uuidv4()}`;
    const isDev = config.nodeEnv === 'development' || config.nodeEnv === 'test';

    let upload_url: string;
    if (isDev) {
      const host = req.get('x-forwarded-host') || req.get('host');
      const proto = req.get('x-forwarded-proto') || req.protocol;
      const baseUrl = `${proto}://${host}`;
      upload_url = `${baseUrl}/v1/posts/upload/${key}`;
    } else {
      upload_url = await getPresignedUploadUrl(key, content_type);
    }
    await recordUpload(key, req.user!.userId, 'avatar');

    res.json({ upload_url, key });
  }),
);

// PATCH /me
router.patch(
  '/me',
  writeLimit,
  asyncHandler(async (req: any, res: any) => {
    const { display_name, bio, avatar_url } = req.body;
    const fields: string[] = [];
    const values: any[] = [];
    let idx = 1;

    if (display_name !== undefined) {
      fields.push(`display_name = $${idx++}`);
      values.push(normalizeDisplayName(display_name));
    }
    if (bio !== undefined) {
      if (bio !== null && (typeof bio !== 'string' || bio.length > LIMITS.maxBioLength)) {
        throw new AppError(400, `Bio must be ${LIMITS.maxBioLength} characters or fewer`);
      }
      fields.push(`bio = $${idx++}`);
      values.push(bio);
    }
    if (avatar_url !== undefined) {
      fields.push(`avatar_url = $${idx++}`);
      if (avatar_url && !isAvatarKey(avatar_url)) {
        throw new AppError(400, 'Upload a profile picture before saving it');
      }
      values.push(avatar_url || null);
    }

    if (fields.length === 0) throw new AppError(400, 'No fields to update');

    fields.push(`updated_at = NOW()`);
    values.push(req.user!.userId);

    const client = await getClient();
    let rows: any[];
    try {
      await client.query('BEGIN');
      if (avatar_url) await claimMediaKeys(client, req.user!.userId, [avatar_url]);
      ({ rows } = await client.query(
        `UPDATE users SET ${fields.join(', ')} WHERE id = $${idx} AND deleted_at IS NULL RETURNING *`,
        values,
      ));
      await client.query('COMMIT');
    } catch (error) {
      await client.query('ROLLBACK').catch(() => {});
      throw error;
    } finally {
      client.release();
    }
    if (rows.length === 0) throw new AppError(404, 'User not found');

    res.json({ user: presentOwnAccount(rows[0], req) });
  }),
);

// GET /search?q=... — mutual-follow-only user search.
//
// Used by family management and older search UI surfaces. Keep the
// response shape stable, but do not expose the full user base: every
// returned user must already be mutually connected with the caller.
router.get(
  '/search',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const q = (req.query.q as string || '').trim();
    if (!q || q.length < 1) throw new AppError(400, 'Search query is required');

    const { rows } = await query(
      `SELECT u.id, u.display_name, u.avatar_url
       FROM users u
       JOIN follows outbound
         ON outbound.follower_id = $1
        AND outbound.followee_id = u.id
       JOIN follows inbound
         ON inbound.follower_id = u.id
        AND inbound.followee_id = $1
       WHERE u.deleted_at IS NULL
         AND u.id != $1
         AND u.display_name ILIKE $2
       ORDER BY u.display_name ASC
       LIMIT 20`,
      [userId, `%${q}%`],
    );

    for (const row of rows) {
      if (row.avatar_url) row.avatar_url = resolveAvatarUrl(row.avatar_url, req);
    }
    res.json({ users: rows });
  }),
);

// GET /by-slug/:slug — exact-match lookup of a user by their personal
// invite slug. Used by the in-app "Send request to [Name]?" confirmation
// screen after a Universal Link / App Link opens the app from a tap on
// `<configured-app-url>/<slug>`.
//
// Returns the minimal payload needed to render that screen: id,
// display_name, avatar_url. NO bio, NO posts, NO follow-status,
// NO mutual-count — the goal is identity confirmation, not profile
// discovery.
//
// Hard rate-limited via usernameLookupLimit (20/min per authenticated
// user) so that even a compromised credential can't be used to walk
// the slug space.
router.get(
  '/by-slug/:slug',
  usernameLookupLimit,
  asyncHandler(async (req: any, res: any) => {
    const slug = (req.params.slug || '').toString().toLowerCase();
    if (!SLUG_REGEX.test(slug)) throw new AppError(400, 'Invalid slug format');

    // Mirror the rejection list from POST /invite-link/request — deleted
    // users and the system account are not addressable here either.
    const { rows } = await query(
      `SELECT id, display_name, avatar_url
       FROM users
       WHERE LOWER(invite_slug) = $1
         AND deleted_at IS NULL
         AND email != $2`,
      [slug, SYSTEM_USER_EMAIL],
    );
    if (rows.length === 0) throw new AppError(404, 'Invite link not found');

    res.json({ user: presentOwnAccount(rows[0], req) });
  }),
);

// GET /:id - Get user profile by ID
router.get(
  '/:id',
  asyncHandler(async (req: any, res: any) => {
    const { rows } = await query(
      'SELECT id, display_name, avatar_url, bio FROM users WHERE id = $1 AND deleted_at IS NULL',
      [req.params.id],
    );
    if (rows.length === 0) throw new AppError(404, 'User not found');

    const targetUser = rows[0];
    const mutual = await isMutualFollow(req.user!.userId, targetUser.id);

    const profile: any = {
      id: targetUser.id,
      display_name: targetUser.display_name,
      avatar_url: targetUser.avatar_url ? resolveAvatarUrl(targetUser.avatar_url, req) : null,
    };

    if (mutual) {
      profile.bio = targetUser.bio;
      profile.is_mutual_follow = true;
    }

    // Check if current user follows this user
    const { rows: followCheck } = await query(
      'SELECT 1 FROM follows WHERE follower_id = $1 AND followee_id = $2',
      [req.user!.userId, targetUser.id],
    );
    profile.is_following = followCheck.length > 0;

    // Check if this user follows the current user
    const { rows: reverseCheck } = await query(
      'SELECT 1 FROM follows WHERE follower_id = $1 AND followee_id = $2',
      [targetUser.id, req.user!.userId],
    );
    profile.is_followed_by = reverseCheck.length > 0;

    // Count the target user's mutual follows. Mirrors the list query in
    // GET /follows/mutual/:userId so the displayed list and the count
    // never disagree (e.g. viewing a friend whose only mutual is you —
    // the list shows you, the count must say 1).
    // Strangers don't see it.
    if (!mutual && targetUser.id !== req.user!.userId) return res.json({ user: profile });
    const { rows: mutualCount } = await query(
      `SELECT COUNT(*) AS count
       FROM follows f1
       JOIN follows f2
         ON f2.follower_id = f1.followee_id
         AND f2.followee_id = f1.follower_id
       JOIN users u ON u.id = f1.followee_id
       WHERE f1.follower_id = $1
         AND u.deleted_at IS NULL
         AND u.email != $2`,
      [targetUser.id, SYSTEM_USER_EMAIL],
    );
    profile.mutual_follow_count = Number(mutualCount[0]?.count || 0);

    res.json({ user: profile });
  }),
);

// GET /me/notification-preferences
router.get(
  '/me/notification-preferences',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { rows } = await query(
      'SELECT connections, posts, comments, messages FROM notification_preferences WHERE user_id = $1',
      [userId],
    );

    const prefs = rows.length > 0
      ? rows[0]
      : { connections: true, posts: true, comments: true, messages: true };

    res.json({ notification_preferences: prefs });
  }),
);

// PATCH /me/notification-preferences
router.patch(
  '/me/notification-preferences',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { connections, posts, comments, messages } = req.body;

    // Validate at least one field
    if (connections === undefined && posts === undefined && comments === undefined && messages === undefined) {
      throw new AppError(400, 'At least one preference field is required');
    }

    const { rows } = await query(
      `INSERT INTO notification_preferences (user_id, connections, posts, comments, messages, updated_at)
       VALUES ($1,
         COALESCE($2, true), COALESCE($3, true), COALESCE($4, true), COALESCE($5, true),
         NOW()
       )
       ON CONFLICT (user_id) DO UPDATE SET
         connections = COALESCE($2, notification_preferences.connections),
         posts = COALESCE($3, notification_preferences.posts),
         comments = COALESCE($4, notification_preferences.comments),
         messages = COALESCE($5, notification_preferences.messages),
         updated_at = NOW()
       RETURNING connections, posts, comments, messages`,
      [userId, connections ?? null, posts ?? null, comments ?? null, messages ?? null],
    );

    res.json({ notification_preferences: rows[0] });
  }),
);

// POST /me/feed-seen — mark Home as just-viewed.
//
// Bumps `users.last_feed_seen_at` to now. The unread-posts half of
// the app-icon badge count (see `getUserBadgeCount` in firebase.ts)
// counts posts created after this timestamp, so calling this clears
// the post side of the badge until the next post arrives.
//
// Mobile calls this on:
//   - FeedScreen mount (cold start when Home is the initial route)
//   - Bottom-nav Home tab tap (re-entering Home from another tab)
//
// Idempotent / cheap — single UPDATE, no return shape beyond 200.
router.post(
  '/me/feed-seen',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    await query(
      'UPDATE users SET last_feed_seen_at = NOW() WHERE id = $1',
      [userId],
    );
    res.json({ ok: true });
  }),
);

// Deletion is confirmed by email so a borrowed or stolen phone isn't enough.
router.post('/me/deletion-code', authLimit, asyncHandler(async (req: any, res: any) => {
  const { userId } = req.user!;
  if (!await currentSession({ query }, userId, req.body?.refresh_token)) throw sessionChanged();
  await requestEmailOtp(await deletableAccount(userId), 'account-deletion');
  res.json({ message: 'Code sent' });
}));

async function deletableAccount(userId: string): Promise<string> {
  if (config.adminUserIds.includes(userId)) throw new AppError(403, 'Admins can’t delete their own account.');
  const { rows } = await query('SELECT email FROM users WHERE id = $1 AND deleted_at IS NULL', [userId]);
  if (!rows[0]) throw new AppError(404, 'User not found');
  if (!rows[0].email) throw new AppError(409, `Contact ${config.supportEmail} to delete this account.`);
  return rows[0].email;
}

// DELETE /me - Permanently delete the current account
router.delete(
  '/me',
  authLimit,
  asyncHandler(async (req: any, res: any) => {
    const { userId } = req.user!;
    const { code, refresh_token } = req.body ?? {};
    if (typeof code !== 'string' || !/^\d{6}$/.test(code)) {
      throw new AppError(400, 'Enter the six-digit email code', 'otp_incorrect', 'otp_invalid');
    }
    const email = await deletableAccount(userId);
    await verifyEmailOtp(email, code, async client => {
      if (!await currentSession(client, userId, refresh_token)) throw sessionChanged();
      if (!await deleteUserWith(client, userId)) throw new AppError(404, 'User not found');
    }, { purpose: 'account-deletion', userId });
    closeEndedConnections(userId);
    void sendAccountDeletedNotice(email).catch(() => { console.warn('[Email] Deletion notice failed'); });

    // Relational deletion has committed. Object storage is intentionally
    // processed afterward; failures leave durable queue rows for retry and
    // must not resurrect or partially restore the account.
    try {
      await processMediaDeletionQueue();
    } catch (err) {
      console.warn('Account media cleanup queued for retry:', err);
    }

    res.json({ message: 'Account deleted' });
  }),
);

// Read the current public identity without consuming a prekey. Clients check
// before sending so a saved ratchet cannot hide an explicit device change.
router.get('/:id/key-identity', asyncHandler(async (req: any, res: any) => {
  if (!await canFetchKeyBundle(req.user!.userId, req.params.id)) {
    throw new AppError(403, 'A connection or shared conversation is required');
  }
  const row = (await query('SELECT identity_key_pub FROM device_keys WHERE user_id=$1 AND revoked_at IS NULL', [req.params.id])).rows[0];
  if (!row) throw new AppError(404, 'No active key set for this user', undefined, 'peer_keys_unavailable');
  res.set('Cache-Control', 'private, no-store').json({ identity_key_pub: row.identity_key_pub.toString('base64') });
}));

// GET /:id/keybundle — E2EE key bundle for a peer (Phase 1c).
//
// Returns the target user's identity public key, current signed
// prekey, ONE unconsumed one-time prekey, and ONE unconsumed Kyber
// prekey. Both prekeys are atomically marked consumed. If the user
// has no active keys, 404. If either prekey pool is empty, the
// response is 503 — libsignal's PreKeyBundle requires a Kyber
// prekey, so we can't hand out an incomplete bundle and expect the
// peer to do anything useful with it.
//
// Rate limit: 60/hour per caller (see keyBundleLimit comment), plus
// maxKeyBundlesPerPeerPerDay for each target.
router.get(
  '/:id/keybundle',
  keyBundleLimit,
  asyncHandler(async (req: any, res: any) => {
    const requesterId = req.user!.userId;
    const targetId = req.params.id;
    if (!targetId) throw new AppError(400, 'user id required');
    if (!(await canFetchKeyBundle(requesterId, targetId))) {
      throw new AppError(
        403,
        'Must be mutual followers or share a conversation to fetch a key bundle',
      );
    }

    const client = await getClient();
    try {
      await client.query('BEGIN');

      await client.query("SELECT pg_advisory_xact_lock(hashtextextended('key-bundle:' || $1 || ':' || $2, 0))",
        [requesterId, targetId]);
      const { rows: [recent] } = await client.query(
        `SELECT count(*)::int AS count,
                CEIL(EXTRACT(EPOCH FROM min(fetched_at) + INTERVAL '24 hours' - now()))::int AS retry_after
           FROM key_bundle_fetches
          WHERE requester_id = $1 AND target_id = $2 AND fetched_at > now() - INTERVAL '24 hours'`,
        [requesterId, targetId]);
      if (recent.count >= LIMITS.maxKeyBundlesPerPeerPerDay) {
        throw new AppError(429, 'Secure setup with this person was tried too often. Please try again later.',
          'rate_limited', 'key_bundle_limit', Math.max(1, recent.retry_after));
      }

      // Keep identity and prekeys in the same registry generation while an
      // explicit transfer or revoke waits. Concurrent peer reads can share it.
      await client.query('SELECT id FROM users WHERE id=$1 FOR SHARE', [targetId]);
      const keysResult = await client.query(
        `SELECT identity_key_pub,
                signed_prekey_id, signed_prekey_pub, signed_prekey_sig
         FROM device_keys
         WHERE user_id = $1 AND revoked_at IS NULL`,
        [targetId],
      );
      if (keysResult.rows.length === 0) {
        await client.query('ROLLBACK');
        throw new AppError(404, 'No active key set for this user', undefined, 'peer_keys_unavailable');
      }
      const dk = keysResult.rows[0];

      // Atomically pick + consume one OTPK. FOR UPDATE SKIP LOCKED
      // means concurrent callers never grab the same row: each gets
      // a different one, or null if the pool is empty.
      const otpkResult = await client.query(
        `WITH picked AS (
           SELECT id
           FROM one_time_prekeys
           WHERE user_id = $1 AND consumed_at IS NULL
           ORDER BY key_id ASC
           LIMIT 1
           FOR UPDATE SKIP LOCKED
         )
         UPDATE one_time_prekeys
         SET consumed_at = now()
         FROM picked
         WHERE one_time_prekeys.id = picked.id
         RETURNING one_time_prekeys.key_id, one_time_prekeys.key_pub`,
        [targetId],
      );

      // Same atomic pick pattern for Kyber. PQC-hybrid X3DH requires
      // it, so a null result means we can't hand out a usable bundle.
      const kpkResult = await client.query(
        `WITH picked AS (
           SELECT id
           FROM kyber_prekeys
           WHERE user_id = $1 AND consumed_at IS NULL
           ORDER BY key_id ASC
           LIMIT 1
           FOR UPDATE SKIP LOCKED
         )
         UPDATE kyber_prekeys
         SET consumed_at = now()
         FROM picked
         WHERE kyber_prekeys.id = picked.id
         RETURNING kyber_prekeys.key_id, kyber_prekeys.key_pub, kyber_prekeys.signature`,
        [targetId],
      );

      if (kpkResult.rows.length === 0) {
        // Rolls back the OTPK consumption — fair to the target user
        // to not burn their OTPK when we can't complete the bundle.
        await client.query('ROLLBACK');
        throw new AppError(
          503,
          'Target user has no Kyber prekeys available; ask them to open the app to replenish',
          undefined, 'peer_keys_unavailable',
        );
      }

      await client.query("DELETE FROM key_bundle_fetches WHERE fetched_at < now() - INTERVAL '24 hours'");
      await client.query('INSERT INTO key_bundle_fetches (requester_id, target_id) VALUES ($1, $2)',
        [requesterId, targetId]);
      await client.query('COMMIT');

      const oneTimePreKey =
        otpkResult.rows.length > 0
          ? {
              id: otpkResult.rows[0].key_id,
              public: Buffer.from(otpkResult.rows[0].key_pub).toString(
                'base64',
              ),
            }
          : null;

      const kyberPreKey = {
        id: kpkResult.rows[0].key_id,
        public: Buffer.from(kpkResult.rows[0].key_pub).toString('base64'),
        signature: Buffer.from(kpkResult.rows[0].signature).toString(
          'base64',
        ),
      };

      res.json({
        identity_key_pub: Buffer.from(dk.identity_key_pub).toString('base64'),
        signed_prekey: {
          id: dk.signed_prekey_id,
          public: Buffer.from(dk.signed_prekey_pub).toString('base64'),
          signature: Buffer.from(dk.signed_prekey_sig).toString('base64'),
        },
        one_time_prekey: oneTimePreKey,
        kyber_prekey: kyberPreKey,
      });
    } catch (err) {
      await client.query('ROLLBACK').catch(() => {});
      throw err;
    } finally {
      client.release();
    }
  }),
);

export default router;
