import request from 'supertest';
import { app, createMutualFollow, createTestUser, query, setupTestServer } from './helpers';

setupTestServer();

const send = (method: 'get' | 'post' | 'put' | 'patch' | 'delete', path: string, token: string, body?: object) =>
  request(app)[method](`/v1${path}`).auth(token, { type: 'bearer' }).send(body);

async function people(count: number) {
  const all = [];
  for (let i = 0; i < count; i++) all.push(await createTestUser());
  for (const other of all.slice(1)) await createMutualFollow(all[0].user.id, other.user.id);
  return all;
}
async function groupOf(members: { user: any }[]): Promise<string> {
  const { rows: [chat] } = await query(
    `INSERT INTO conversations (conversation_type, name, created_by, is_e2ee) VALUES ('group', 'Trip', $1, true) RETURNING id`,
    [members[0].user.id]);
  await query(`INSERT INTO conversation_members (conversation_id, user_id, joined_at)
    SELECT $1, unnest($2::uuid[]), now() - interval '1 hour'`, [chat.id, members.map((m) => m.user.id)]);
  return chat.id;
}
const say = (chat: string, sender: string, ago: string) => query(
  `WITH sent AS (INSERT INTO messages (conversation_id, sender_id, ciphertext, envelope_type, created_at)
     VALUES ($1, $2, 'sealed', 'signal_group', now() - $3::interval) RETURNING created_at)
   UPDATE conversations SET last_message_at = (SELECT created_at FROM sent) WHERE id = $1`, [chat, sender, ago]);
const epoch = async (chat: string) => (await query('SELECT epoch FROM conversations WHERE id = $1', [chat])).rows[0].epoch;
const size = async (chat: string) =>
  Number((await query('SELECT count(*) FROM conversation_members WHERE conversation_id = $1', [chat])).rows[0].count);

test('new group members only see what is sent after they join', async () => {
  const [owner, friend, late] = await people(3);
  const chat = await groupOf([owner, friend]);
  await say(chat, owner.user.id, '10 minutes');
  await send('post', `/conversations/${chat}/members`, owner.token, { user_ids: [late.user.id] }).expect(200);
  const seen = async (token: string) => (await send('get', `/conversations/${chat}/messages`, token).expect(200)).body.messages.length;
  expect(await seen(friend.token)).toBe(1);
  expect(await seen(late.token)).toBe(0);
  const unread = async (token: string) => Number((await send('get', '/conversations', token).expect(200))
    .body.conversations.find((c: any) => c.id === chat).unread_count);
  expect(await unread(friend.token)).toBe(1);
  expect(await unread(late.token)).toBe(0);
  await say(chat, owner.user.id, '-1 seconds');
  expect(await seen(late.token)).toBe(1);
});

test('adding people at the same time cannot pass the group limit', async () => {
  const [owner, ...others] = await people(14);
  const chat = await groupOf([owner, ...others.slice(0, 7)]);
  const replies = await Promise.all(others.slice(7, 13).map((person) =>
    send('post', `/conversations/${chat}/members`, owner.token, { user_ids: [person.user.id] })));
  expect(replies.filter((res) => res.status === 200)).toHaveLength(2);
  expect(await size(chat)).toBe(10);
  expect(await epoch(chat)).toBe(2);
});

test('removing or leaving always changes the group key', async () => {
  const [owner, friend, other] = await people(3);
  const chat = await groupOf([owner, friend, other]);
  await send('delete', `/conversations/${chat}/members/${friend.user.id}`, owner.token).expect(200);
  expect(await epoch(chat)).toBe(1);
  await send('delete', `/conversations/${chat}/members/${friend.user.id}`, owner.token).expect(404);
  expect(await epoch(chat)).toBe(1);

  expect((await send('post', `/conversations/${chat}/leave`, owner.token).expect(400)).body.requires_admin_transfer).toBe(true);
  await send('post', `/conversations/${chat}/leave`, owner.token, { new_admin_id: friend.user.id }).expect(400);
  expect(await size(chat)).toBe(2);
  await send('post', `/conversations/${chat}/leave`, owner.token, { new_admin_id: other.user.id }).expect(200);
  expect(await epoch(chat)).toBe(2);
  expect((await send('post', `/conversations/${chat}/leave`, other.token).expect(200)).body.dissolved).toBe(true);
  expect((await query('SELECT 1 FROM conversations WHERE id = $1', [chat])).rows).toEqual([]);
});

test('chat files open for people in the chat and nobody else', async () => {
  const [sender, friend, stranger] = await people(3);
  const chat = await groupOf([sender, friend]);
  const id = '7d9f1c1e-6a8f-4a53-9a57-0a4f0a1d2c3b';
  await query('INSERT INTO dm_attachment_objects (object_key, uploaded_by_user_id) VALUES ($1, $2)', [`dm/${id}`, sender.user.id]);
  const open = (token: string) => send('get', `/dm-attachments/${id}`, token);
  await open(friend.token).expect(404);
  await say(chat, sender.user.id, '1 minute');
  await open(sender.token).expect(200);
  await open(friend.token).expect(200);
  await open(stranger.token).expect(404);
  // Photos stay readable for the others after the sender leaves.
  await query('DELETE FROM conversation_members WHERE conversation_id = $1 AND user_id = $2', [chat, sender.user.id]);
  await open(friend.token).expect(200);
});

describe('lists', () => {
  const createList = async (token: string) =>
    (await send('post', '/groups', token, { name: 'Close', color: '#fff' })).body.group.id;
  const members = async (id: string) =>
    (await query('SELECT member_user_id FROM group_members WHERE group_id = $1', [id])).rows.map((row) => row.member_user_id).sort();

  test('a refused change leaves the list as it was', async () => {
    const [owner, friend] = await people(2);
    const { user: stranger } = await createTestUser();
    const id = await createList(owner.token);
    await send('put', `/groups/${id}/members`, owner.token, { user_ids: [friend.user.id, friend.user.id] }).expect(200);
    expect(await members(id)).toEqual([friend.user.id]);
    for (const user_ids of [[stranger.id], [friend.user.id, stranger.id], ['nope'], [null]]) {
      await send('put', `/groups/${id}/members`, owner.token, { user_ids }).expect(400);
    }
    expect(await members(id)).toEqual([friend.user.id]);
    await send('put', `/groups/${id}/members`, owner.token, { user_ids: [] }).expect(200);
    expect(await members(id)).toEqual([]);
  });

  test('names, colors and positions must be the right kind of value', async () => {
    const { token } = await createTestUser();
    for (const body of [{ name: { a: 1 } }, { name: 'A', color: 'x'.repeat(33) }, { name: 'A', color: ['red'] }]) {
      await send('post', '/groups', token, body).expect(400);
    }
    const id = await createList(token);
    for (const body of [{ name: 5 }, { position: 'first' }, { position: 1.5 }]) {
      await send('patch', `/groups/${id}`, token, body).expect(400);
    }
  });
});

describe('posts after access changes', () => {
  const post = async (userId: string) => (await query(
    "INSERT INTO posts (user_id, caption) VALUES ($1, 'Hello') RETURNING id", [userId])).rows[0].id;

  test('a reply does not notify someone who can no longer see the post', async () => {
    const [author, commenter, replier] = await people(3);
    const id = await post(author.user.id);
    const { body: { comment } } = await send('post', `/posts/${id}/comments`, commenter.token, { body: 'First' });
    const reply = () => send('post', `/posts/${id}/comments`, replier.token, { body: 'Reply', reply_to_comment_id: comment.id });
    const notified = async () => Number((await query(
      'SELECT count(*) FROM notifications WHERE user_id = $1 AND actor_id = $2', [commenter.user.id, replier.user.id])).rows[0].count);
    await reply().expect(201);
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(await notified()).toBe(1);
    await query('DELETE FROM follows WHERE follower_id = $1 AND followee_id = $2', [author.user.id, commenter.user.id]);
    await reply().expect(201);
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(await notified()).toBe(1);
  });

  test('a deactivated author’s posts can no longer be opened', async () => {
    const [author, friend] = await people(2);
    const id = await post(author.user.id);
    await send('get', `/posts/${id}`, friend.token).expect(200);
    await query('UPDATE users SET deleted_at = now() WHERE id = $1', [author.user.id]);
    await send('get', `/posts/${id}`, friend.token).expect(404);
    await send('get', `/posts/${id}/comments`, friend.token).expect(404);
  });
});
