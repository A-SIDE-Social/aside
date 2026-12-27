import { Router } from 'express';
import { inTransaction, query } from '../db/pool';
import { writeLimit } from '../middleware/rateLimit';
import { asyncHandler, resolveAvatarUrl } from '../helpers';
import { AppError } from '../middleware/errorHandler';
import { LIMITS } from '../constants';

const router = Router();

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function checkDetails({ name, color, position }: { name?: unknown; color?: unknown; position?: unknown }) {
  if (name != null && (typeof name !== 'string' || !name || name.length > LIMITS.maxGroupNameLength)) {
    throw new AppError(400, `name must be ${LIMITS.maxGroupNameLength} characters or fewer`);
  }
  if (color != null && (typeof color !== 'string' || color.length > 32)) throw new AppError(400, 'Invalid color');
  if (position != null && !Number.isInteger(position)) throw new AppError(400, 'position must be a whole number');
}

// GET / - List current user's groups
router.get(
  '/',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;

    const { rows } = await query(
      `SELECT * FROM groups WHERE user_id = $1
       ORDER BY position ASC NULLS LAST, created_at ASC`,
      [userId],
    );

    res.json({ groups: rows });
  }),
);

// POST / - Create a group
router.post(
  '/',
  writeLimit,
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { name, color, position } = req.body;

    if (!name) throw new AppError(400, 'name is required');
    checkDetails(req.body);

    // Check group count limit
    const { rows: countRows } = await query(
      'SELECT COUNT(*)::int AS count FROM groups WHERE user_id = $1',
      [userId],
    );
    if (countRows[0].count >= LIMITS.maxGroups) {
      throw new AppError(400, `Maximum ${LIMITS.maxGroups} groups allowed`);
    }

    // Check uniqueness per user
    const { rows: existing } = await query(
      'SELECT id FROM groups WHERE user_id = $1 AND name = $2',
      [userId, name],
    );
    if (existing.length > 0) throw new AppError(409, 'A group with this name already exists');

    const { rows: groups } = await query(
      `INSERT INTO groups (user_id, name, color, position)
       VALUES ($1, $2, $3, $4) RETURNING *`,
      [userId, name, color || null, position ?? null],
    );

    res.status(201).json({ group: groups[0] });
  }),
);

// PATCH /:id - Update a group
router.patch(
  '/:id',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { id } = req.params;
    const { name, color, position } = req.body;

    // Verify ownership
    const { rows: existing } = await query(
      'SELECT * FROM groups WHERE id = $1 AND user_id = $2',
      [id, userId],
    );
    if (existing.length === 0) throw new AppError(404, 'Group not found');

    checkDetails(req.body);

    // Check name uniqueness if name is being changed
    if (name != null && name !== existing[0].name) {
      const { rows: dup } = await query(
        'SELECT id FROM groups WHERE user_id = $1 AND name = $2 AND id != $3',
        [userId, name, id],
      );
      if (dup.length > 0) throw new AppError(409, 'A group with this name already exists');
    }

    const { rows: groups } = await query(
      `UPDATE groups
       SET name = COALESCE($3, name),
           color = COALESCE($4, color),
           position = COALESCE($5, position),
           updated_at = NOW()
       WHERE id = $1 AND user_id = $2
       RETURNING *`,
      [id, userId, name ?? null, color ?? null, position ?? null],
    );

    res.json({ group: groups[0] });
  }),
);

// DELETE /:id - Delete a group
router.delete(
  '/:id',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { id } = req.params;

    // Verify ownership
    const { rows: existing } = await query(
      'SELECT id FROM groups WHERE id = $1 AND user_id = $2',
      [id, userId],
    );
    if (existing.length === 0) throw new AppError(404, 'Group not found');

    // Delete the list and its editable membership. post_groups labels cascade,
    // but immutable post_audience_members snapshots remain, so deleting a list
    // can never broaden the audience of an older post.
    await query('DELETE FROM groups WHERE id = $1', [id]);

    res.json({ message: 'Group deleted' });
  }),
);

// GET /:id/members - List members of a group
router.get(
  '/:id/members',
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { id } = req.params;

    // Verify ownership
    const { rows: existing } = await query(
      'SELECT id FROM groups WHERE id = $1 AND user_id = $2',
      [id, userId],
    );
    if (existing.length === 0) throw new AppError(404, 'Group not found');

    // List members filtered to active mutual follows
    const { rows } = await query(
      `SELECT u.id, u.username, u.display_name, u.avatar_url
       FROM group_members gm
       JOIN users u ON u.id = gm.member_user_id
       WHERE gm.group_id = $1
         AND u.deleted_at IS NULL
         AND EXISTS (
           SELECT 1 FROM follows f1
           JOIN follows f2
             ON f2.follower_id = f1.followee_id
             AND f2.followee_id = f1.follower_id
           WHERE f1.follower_id = $2
             AND f1.followee_id = gm.member_user_id
         )`,
      [id, userId],
    );

    for (const row of rows) {
      if (row.avatar_url) row.avatar_url = resolveAvatarUrl(row.avatar_url, req);
    }
    res.json({ members: rows });
  }),
);

// PUT /:id/members - Replace full member list
router.put(
  '/:id/members',
  writeLimit,
  asyncHandler(async (req: any, res: any) => {
    const userId = req.user!.userId;
    const { id } = req.params;
    const { user_ids } = req.body;

    if (!Array.isArray(user_ids)) throw new AppError(400, 'user_ids must be an array');

    // Verify ownership
    const { rows: existing } = await query(
      'SELECT id FROM groups WHERE id = $1 AND user_id = $2',
      [id, userId],
    );
    if (existing.length === 0) throw new AppError(404, 'Group not found');

    if (user_ids.some((uid: unknown) => typeof uid !== 'string' || !UUID.test(uid))) {
      throw new AppError(400, 'user_ids must contain valid ids');
    }
    const members = [...new Set((user_ids as string[]).map((uid) => uid.toLowerCase()))];
    const { rows: connected } = await query(
      `SELECT u.id FROM users u
       JOIN follows f1 ON f1.follower_id = $1 AND f1.followee_id = u.id
       JOIN follows f2 ON f2.follower_id = u.id AND f2.followee_id = $1
       WHERE u.id = ANY($2::uuid[]) AND u.deleted_at IS NULL`, [userId, members]);
    if (connected.length !== members.length) {
      throw new AppError(400, 'Everyone on a list must be a mutual follow');
    }

    // Together, so a failure can't leave the list empty.
    await inTransaction(async (client) => {
      await client.query('SELECT 1 FROM groups WHERE id = $1 FOR UPDATE', [id]);
      await client.query('DELETE FROM group_members WHERE group_id = $1', [id]);
      await client.query(
        'INSERT INTO group_members (group_id, member_user_id) SELECT $1, unnest($2::uuid[])', [id, members]);
    });

    res.json({ message: 'Members updated' });
  }),
);

export default router;
