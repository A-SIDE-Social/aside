import crypto from 'crypto';
import request from 'supertest';
import { app, createMutualFollow, createTestUser, deleteAccount, mediaKey, query, setupTestServer, testIdentity } from './helpers';
import { config } from '../src/config';
import * as storage from '../src/storage';
import { processMediaDeletionQueue } from '../src/services/mediaDeletion';
import { verifyIdentitySignature } from '../src/lib/identitySignature';

setupTestServer();
type Person = Awaited<ReturnType<typeof createTestUser>>;
const as = (person: Person) => ({
  get: (path: string) => request(app).get(path).auth(person.token, { type: 'bearer' }),
  post: (path: string, body: object = {}) => request(app).post(path).auth(person.token, { type: 'bearer' }).send(body),
  put: (path: string, body: object) => request(app).put(path).auth(person.token, { type: 'bearer' }).send(body),
  patch: (path: string, body: object) => request(app).patch(path).auth(person.token, { type: 'bearer' }).send(body),
  delete: (path: string) => request(app).delete(path).auth(person.token, { type: 'bearer' }),
});
const photo = (key: string, extra = {}) => ({ caption: 'x', media: [{ key, media_type: 'photo', position: 0, ...extra }] });
const pair = async () => {
  const [a, b] = [await createTestUser(), await createTestUser()];
  await createMutualFollow(a.user.id, b.user.id);
  return [a, b];
};
const disconnect = (a: Person, b: Person) =>
  query('DELETE FROM follows WHERE follower_id = ANY($1::uuid[]) AND followee_id = ANY($1::uuid[])', [[a.user.id, b.user.id]]);
const b64 = (n: number) => crypto.randomBytes(n).toString('base64');
const bundle = (identity = testIdentity(), kyber = 20) => ({
  identity_key_pub: identity.identity_key_pub,
  signed_prekey: identity.signedPrekey(1),
  one_time_prekeys: [{ id: 1, public: b64(33) }],
  kyber_prekeys: Array.from({ length: kyber }, (_, i) => ({ id: i + 1, public: b64(1568), signature: b64(64) })),
});
async function login(person: Person) {
  const credential = b64(32);
  const { rows } = await query(`INSERT INTO refresh_tokens (user_id, token_hash, expires_at)
    VALUES ($1, $2, now() + interval '1 day') RETURNING id`,
  [person.user.id, crypto.createHash('sha256').update(credential).digest('hex')]);
  return { id: rows[0].id, credential };
}

describe('media ownership', () => {
  let removed: string[];
  let spy: jest.SpyInstance;
  beforeEach(async () => {
    removed = [];
    await query('DELETE FROM media_deletion_queue');
    spy = jest.spyOn(storage, 'deleteStorageObjects').mockImplementation(async (keys) => { removed.push(...keys); });
  });
  afterEach(() => spy.mockRestore());

  test('rejects media keys that belong to another user', async () => {
    const [owner, other] = await pair();
    const published = mediaKey('owner.jpg');
    await as(owner).post('/v1/posts', photo(published)).expect(201);
    const pending = (await as(owner).post('/v1/posts/upload-url', { content_type: 'image/jpeg' }).expect(200)).body.uploads[0].key;
    const avatar = (await as(owner).post('/v1/users/me/upload-url', { content_type: 'image/jpeg' }).expect(200)).body.key;
    for (const key of [published, pending]) {
      await as(other).post('/v1/posts', photo(key)).expect(400);
      await as(other).post('/v1/posts', photo(mediaKey('own.mp4'), { thumbnail_key: key })).expect(400);
      await as(other).post('/v1/stories', { key, media_type: 'photo' }).expect(400);
    }
    await as(other).patch('/v1/users/me', { avatar_url: avatar }).expect(400);
    await as(owner).post('/v1/posts', photo(pending)).expect(201);
    await as(owner).patch('/v1/users/me', { avatar_url: avatar }).expect(200);
  });

  test.each(['dm/abc', 'voice-captions/x.m4a', 'avatar-abc', 'https://example.com/x.jpg', '../x', '', 7])(
    'rejects media key %p', async (key: any) => {
      const person = await createTestUser();
      await as(person).post('/v1/posts', photo(key)).expect(400);
      await as(person).post('/v1/stories', { key, media_type: 'photo' }).expect(400);
    });

  test('avatar_url only accepts and returns avatar objects', async () => {
    const [person, viewer] = await pair();
    for (const avatar_url of ['owner.jpg', 'dm/abc', 'voice-captions/x.m4a', 'https://tracker.example/pixel.gif', { a: 1 }]) {
      await as(person).patch('/v1/users/me', { avatar_url }).expect(400);
    }
    for (const stored of ['owner.jpg', 'https://tracker.example/pixel.gif']) {
      await query('UPDATE users SET avatar_url = $2 WHERE id = $1', [person.user.id, stored]);
      expect((await as(viewer).get(`/v1/users/${person.user.id}`).expect(200)).body.user.avatar_url).toBeNull();
      expect((await as(person).get('/v1/users/me').expect(200)).body.user.avatar_url).toBeNull();
    }
    await as(person).patch('/v1/users/me', { avatar_url: `avatar-${crypto.randomUUID()}` }).expect(200);
    await as(person).patch('/v1/users/me', { avatar_url: '' }).expect(200);
  });

  test('post deletion removes media and thumbnail unless still in use', async () => {
    const person = await createTestUser();
    const [key, thumb] = [mediaKey('clip.mp4'), mediaKey('thumb.jpg')];
    const first = (await as(person).post('/v1/posts', photo(key, { thumbnail_key: thumb })).expect(201)).body.post.id;
    const second = (await as(person).post('/v1/posts', photo(key)).expect(201)).body.post.id;
    await as(person).delete(`/v1/posts/${first}`).expect(200);
    expect(removed).toEqual([thumb]);
    await as(person).delete(`/v1/posts/${second}`).expect(200);
    expect(removed).toEqual([thumb, key]);
    expect((await query('SELECT 1 FROM media_deletion_queue')).rows).toHaveLength(0);
  });

  test('deleting rows that reference another user does not delete their media', async () => {
    const [owner, other] = await pair();
    const keys = [1, 2, 3, 4].map((n) => mediaKey(`shared${n}.jpg`));
    for (const key of keys) await as(owner).post('/v1/posts', photo(key)).expect(201);
    const post = (await as(other).post('/v1/posts', { caption: 'x' }).expect(201)).body.post.id;
    const attach = (id: string) => query(`INSERT INTO post_media (post_id, media_url, thumbnail_url, media_type, position)
      VALUES ($1, $2, $3, 'photo', 0)`, [id, keys[0], keys[1]]);
    await attach(post);
    await as(other).delete(`/v1/posts/${post}`).expect(200);
    await attach((await as(other).post('/v1/posts', { caption: 'x' }).expect(201)).body.post.id);
    await query('UPDATE users SET avatar_url = $2 WHERE id = $1', [other.user.id, keys[2]]);
    await query(`INSERT INTO stories (user_id, media_url, media_type, expires_at)
      VALUES ($1, $2, 'photo', now() + interval '1 day')`, [other.user.id, keys[3]]);
    expect((await deleteAccount(other.user.id, other.token)).status).toBe(200);
    await query('UPDATE media_deletion_queue SET not_before = now(), last_attempt_at = NULL');
    await processMediaDeletionQueue();
    expect(removed).toEqual([]);
  });

  test('account deletion holds media without an owner record for 30 days', async () => {
    const person = await createTestUser();
    const recorded = (await as(person).post('/v1/posts/upload-url', { content_type: 'image/jpeg' }).expect(200)).body.uploads[0].key;
    const older = mediaKey('older.jpg');
    for (const key of [recorded, older]) await as(person).post('/v1/posts', photo(key)).expect(201);
    expect((await deleteAccount(person.user.id, person.token)).status).toBe(200);
    expect(removed).toEqual([recorded]);
    const { rows } = await query(`SELECT object_key, not_before > now() + interval '29 days' AS held FROM media_deletion_queue`);
    expect(rows).toEqual([{ object_key: older, held: true }]);
    await query("UPDATE media_deletion_queue SET not_before = now() - interval '1 second'");
    await processMediaDeletionQueue();
    expect(removed).toEqual([recorded, older]);
  });

  test('queued media cannot be attached, and claims wait for the worker', async () => {
    const person = await createTestUser();
    const key = mediaKey('racing.jpg');
    await query("INSERT INTO media_deletion_queue (object_key, not_before) VALUES ($1, now() + interval '1 day')", [key]);
    await as(person).post('/v1/posts', photo(key)).expect(400);
    await query('UPDATE media_deletion_queue SET not_before = now()');
    let release!: () => void;
    const started = new Promise<void>((begin) => {
      spy.mockImplementation(() => new Promise<void>((done) => { release = done; begin(); }));
    });
    const deleting = processMediaDeletionQueue();
    await started;
    let settled = false;
    const attaching = as(person).post('/v1/posts', photo(key)).then((res) => { settled = true; return res; });
    await new Promise((resolve) => setTimeout(resolve, 150));
    expect(settled).toBe(false);
    release();
    await deleting;
    await attaching;
  });
});

describe('comment access', () => {
  test('unfollowing blocks likes and edits but not delete', async () => {
    const [author, friend] = await pair();
    const stranger = await createTestUser();
    const post = (await as(author).post('/v1/posts', { caption: 'x' }).expect(201)).body.post.id;
    const comment = (await as(friend).post(`/v1/posts/${post}/comments`, { body: 'mine' }).expect(201)).body.comment.id;
    await as(friend).post(`/v1/comments/${comment}/like`).expect(200);
    await as(friend).get(`/v1/comments/${comment}/likes`).expect(200);
    await disconnect(author, friend);
    for (const person of [friend, stranger]) {
      await as(person).post(`/v1/comments/${comment}/like`).expect(404);
      await as(person).delete(`/v1/comments/${comment}/like`).expect(404);
      await as(person).get(`/v1/comments/${comment}/likes`).expect(404);
      await as(person).put(`/v1/comments/${comment}`, { body: 'changed' }).expect(404);
    }
    const { rows } = await query('SELECT body, (SELECT count(*)::int FROM comment_likes WHERE comment_id = c.id) AS likes FROM comments c WHERE id = $1', [comment]);
    expect(rows[0]).toEqual({ body: 'mine', likes: 1 });
    await as(friend).delete(`/v1/comments/${comment}`).expect(200);
  });
});

describe('conversation encryption', () => {
  test.each([undefined, false, true])('is_e2ee: %p still creates encrypted conversations', async (is_e2ee) => {
    const [a, b] = await pair();
    expect((await as(a).post('/v1/conversations', { user_id: b.user.id, is_e2ee }).expect(201)).body.conversation.is_e2ee).toBe(true);
    expect((await as(a).post('/v1/conversations', { member_ids: [b.user.id], name: 'g', is_e2ee }).expect(201)).body.conversation.is_e2ee).toBe(true);
  });

  test('concurrent creates return one conversation', async () => {
    const [a, b] = await pair();
    const results = await Promise.all([a, b, a, b, a, b].map((person) =>
      as(person).post('/v1/conversations', { user_id: (person === a ? b : a).user.id })));
    expect(results.map((r) => r.status).sort()).toEqual([200, 200, 200, 200, 200, 201]);
    const ids = new Set(results.map((r) => r.body.conversation.id));
    expect(ids.size).toBe(1);
    const { rows } = await query('SELECT count(*)::int AS n FROM conversation_members WHERE conversation_id = $1', [[...ids][0]]);
    expect(rows[0].n).toBe(2);
  });

  test('rejects plaintext with encryption_required', async () => {
    const [a, b] = await pair();
    const id = (await as(a).post('/v1/conversations', { user_id: b.user.id }).expect(201)).body.conversation.id;
    for (const body of [{ body: 'hi' }, { media_url: 'x.jpg' }]) {
      const res = await as(a).post(`/v1/conversations/${id}/messages`, body).expect(400);
      expect(res.body.code).toBe('encryption_required');
    }
    expect((await query('SELECT 1 FROM messages WHERE conversation_id = $1', [id])).rows).toHaveLength(0);
  });
});

describe('key registration', () => {
  test('verifyIdentitySignature', () => {
    for (let i = 0; i < 20; i++) {
      const identity = testIdentity();
      const key = identity.signedPrekey(1);
      const parts = [identity.identity_key_pub, key.public, key.signature].map((v) => Buffer.from(v, 'base64'));
      expect(verifyIdentitySignature(parts[0], parts[1], parts[2])).toBe(true);
      for (const n of [0, 1, 2]) {
        const changed = parts.map((p) => Buffer.from(p));
        changed[n][12] ^= 1;
        expect(verifyIdentitySignature(changed[0], changed[1], changed[2])).toBe(false);
      }
      expect(verifyIdentitySignature(Buffer.from(testIdentity().identity_key_pub, 'base64'), parts[1], parts[2])).toBe(false);
    }
  });

  test('registration with a refresh token is bound to that session', async () => {
    const person = await createTestUser();
    const session = await login(person);
    const keys = bundle();
    await as(person).post('/v1/devices/keys/upload', { ...keys, refresh_token: 'stale' }).expect(409);
    await as(person).post('/v1/devices/keys/upload', { ...keys, refresh_token: session.credential }).expect(200);
    const active = async () => (await query('SELECT owner_session_id, identity_key_pub FROM device_keys WHERE user_id = $1 AND revoked_at IS NULL', [person.user.id])).rows;
    expect((await active())[0].owner_session_id).toBe(session.id);
    await as(person).post('/v1/devices/revoke').expect(200);
    await as(person).post('/v1/devices/keys/upload', bundle()).expect(409);
    expect((await active())[0].identity_key_pub.toString('base64')).toBe(keys.identity_key_pub);
    await as(person).post('/v1/devices/revoke', { refresh_token: session.credential }).expect(200);
    expect(await active()).toHaveLength(0);
  });

  test('registration without a refresh token still works', async () => {
    const person = await createTestUser();
    for (let i = 0; i < 2; i++) {
      await as(person).post('/v1/devices/keys/upload', bundle()).expect(200);
      await as(person).post('/v1/devices/revoke').expect(200);
    }
  });

  test('rejects signed prekeys from another identity', async () => {
    const person = await createTestUser();
    const identity = testIdentity();
    await as(person).post('/v1/devices/keys/upload', { ...bundle(identity), signed_prekey: testIdentity().signedPrekey(1) }).expect(400);
    await as(person).post('/v1/devices/keys/upload', bundle(identity)).expect(200);
    await as(person).post('/v1/devices/keys/rotate-signed', { signed_prekey: testIdentity().signedPrekey(2) }).expect(400);
    await as(person).post('/v1/devices/keys/rotate-signed', { signed_prekey: identity.signedPrekey(2) }).expect(200);
  });

  test('limits bundles per peer and reports remaining prekeys', async () => {
    const [target, peer] = await pair();
    const friend = await createTestUser();
    await createMutualFollow(target.user.id, friend.user.id);
    const keys = bundle();
    await as(target).post('/v1/devices/keys/upload', keys).expect(200);
    const results = await Promise.all(Array.from({ length: 12 }, () => as(peer).get(`/v1/users/${target.user.id}/keybundle`)));
    expect(results.filter((r) => r.status === 200)).toHaveLength(5);
    const limited = results.filter((r) => r.status === 429);
    expect(limited).toHaveLength(7);
    expect(limited[0].body.code).toBe('key_bundle_limit');
    expect(Number(limited[0].headers['retry-after'])).toBeGreaterThan(86000);
    await as(peer).get(`/v1/users/${target.user.id}/key-identity`).expect(200);
    await as(friend).get(`/v1/users/${target.user.id}/keybundle`).expect(200);
    const again = await as(target).post('/v1/devices/keys/upload', keys).expect(200);
    expect(again.body).toMatchObject({ kyber_prekey_count: 20, kyber_prekeys_remaining: 14, one_time_prekeys_remaining: 0 });
    await query("UPDATE key_bundle_fetches SET fetched_at = now() - interval '25 hours'");
    await as(peer).get(`/v1/users/${target.user.id}/keybundle`).expect(200);
  });
});

describe('subscription webhooks', () => {
  const secret = config.revenuecatWebhookSecret;
  beforeAll(() => { config.revenuecatWebhookSecret = 'test-secret'; });
  afterAll(() => { config.revenuecatWebhookSecret = secret; });
  const event = (person: Person, type: string, extra = {}) => request(app).post('/v1/webhooks/revenuecat')
    .auth('test-secret', { type: 'bearer' })
    .send({ event: { id: crypto.randomUUID(), type, app_user_id: person.user.id, product_id: 'aside_pro_yearly', ...extra } }).expect(200);
  const day = 86400000;

  test.each([
    ['cancel keeps the paid period', 'CANCELLATION', { expiration_at_ms: Date.now() + 200 * day }, 'active'],
    ['refund', 'CANCELLATION', { cancel_reason: 'CUSTOMER_SUPPORT', expiration_at_ms: Date.now() + 200 * day }, 'expired'],
    ['cancel after period end', 'CANCELLATION', { expiration_at_ms: Date.now() - day }, 'cancelled'],
    ['billing issue with grace period', 'BILLING_ISSUE', { expiration_at_ms: Date.now() - day, grace_period_expiration_at_ms: Date.now() + 5 * day }, 'active'],
    ['expiration', 'EXPIRATION', { expiration_at_ms: Date.now() - day }, 'expired'],
  ])('%s', async (_name, type, extra, status) => {
    const [reader, author] = await pair();
    const old = (await as(author).post('/v1/posts', { caption: 'old' }).expect(201)).body.post.id;
    await query("UPDATE posts SET created_at = now() - interval '60 days' WHERE id = $1", [old]);
    await event(reader, 'INITIAL_PURCHASE', { expiration_at_ms: Date.now() + 200 * day });
    await event(reader, type, extra);
    expect((await as(reader).get('/v1/users/me').expect(200)).body.user.subscription_status).toBe(status);
    expect((await as(reader).get('/v1/subscriptions/status').expect(200)).body.subscription.status).toBe(status);
    expect((await as(reader).get('/v1/feed').expect(200)).body.posts).toHaveLength(status === 'active' ? 1 : 0);
    await as(reader).get(`/v1/posts/${old}`).expect(200);
  });
});

describe('billing failure event order', () => {
  const secret = config.revenuecatWebhookSecret;
  beforeAll(() => { config.revenuecatWebhookSecret = 'test-secret'; });
  afterAll(() => { config.revenuecatWebhookSecret = secret; });
  const day = 86400000;
  const ended = Date.now() - 1000;
  const issue = { type: 'BILLING_ISSUE', expiration_at_ms: ended, grace_period_expiration_at_ms: Date.now() + 5 * day };
  const cancel = { type: 'CANCELLATION', cancel_reason: 'BILLING_ERROR', expiration_at_ms: ended };
  const expire = { type: 'EXPIRATION', expiration_at_ms: ended };
  const noGrace = { ...issue, grace_period_expiration_at_ms: null };

  test.each([
    ['issue, cancel', [issue, cancel], 'active'],
    ['cancel, issue', [cancel, issue], 'active'],
    ['issue, cancel, expire', [issue, cancel, expire], 'expired'],
    ['no grace period', [noGrace, cancel, expire], 'expired'],
    ['expire first', [expire, noGrace, cancel], 'cancelled'],
  ])('%s', async (_name, events, status) => {
    const person = await createTestUser();
    const send = (event: object) => request(app).post('/v1/webhooks/revenuecat').auth('test-secret', { type: 'bearer' })
      .send({ event: { id: crypto.randomUUID(), app_user_id: person.user.id, product_id: 'aside_pro_yearly', ...event } }).expect(200);
    await send({ type: 'INITIAL_PURCHASE', expiration_at_ms: ended });
    for (const event of events) await send(event);
    expect((await as(person).get('/v1/users/me').expect(200)).body.user.subscription_status).toBe(status);
  });
});

test('upload routes are not mounted in production', async () => {
  const { nodeEnv } = config;
  try {
    jest.resetModules();
    process.env.NODE_ENV = 'production';
    for (const name of ['JWT_SECRET', 'JWT_REFRESH_SECRET', 'COOKIE_SECRET']) process.env[name] = `strong-${name}`;
    delete process.env.DEV_OTP;
    const { app: production } = require('../src/app');
    for (const res of [await request(production).get('/v1/posts/upload/x.jpg'), await request(production).put('/v1/posts/upload/x.jpg').send('x')]) {
      expect(res.status).toBe(401);
    }
    await require('../src/db/pool').pool.end();
  } finally {
    process.env.NODE_ENV = nodeEnv;
  }
});
