import crypto from 'crypto';
import request from 'supertest';
import { app, createTestUser, createMutualFollow, query, setupTestServer, testIdentity } from './helpers';
import { claimMessage } from '../src/routes/devices';

setupTestServer();
const b64 = (n: number) => crypto.randomBytes(n).toString('base64');

async function login(userId: string) {
  const credential = b64(32);
  const { rows: [row] } = await query(
    "INSERT INTO refresh_tokens(user_id, token_hash, expires_at) VALUES($1, $2, now() + interval '1 year') RETURNING id",
    [userId, crypto.createHash('sha256').update(credential).digest('hex')]);
  return { id: row.id as string, credential };
}

async function device() {
  const { user, token } = await createTestUser();
  const identity = testIdentity();
  const bundle = (from = identity) => ({
    identity_key_pub: from.identity_key_pub, signed_prekey: from.signedPrekey(1),
    one_time_prekeys: [{ id: 1, public: b64(33) }], kyber_prekeys: [{ id: 1, public: b64(1568), signature: b64(64) }],
  });
  const post = (path: string, session: { credential: string } | null, body: object = {}) =>
    request(app).post(`/v1/devices/${path}`).auth(token, { type: 'bearer' })
      .send({ owner_user_id: user.id, ...(session ? { refresh_token: session.credential } : {}), ...body });
  const challenge = async (session: { credential: string }) =>
    (await post('keys/challenge', session, { identity_key_pub: identity.identity_key_pub }).expect(200)).body;
  const signed = (c: { challenge: string; registration_id: string }, from = identity) => ({
    challenge: c.challenge,
    signature: from.sign(claimMessage(user.id, c.registration_id, Buffer.from(c.challenge, 'base64'))),
  });
  const row = async () => (await query(
    'SELECT * FROM device_keys WHERE user_id = $1 AND revoked_at IS NULL', [user.id])).rows[0];
  const status = () => request(app).get('/v1/devices/keys/status').auth(token, { type: 'bearer' }).expect(200);
  return { user, token, identity, bundle, post, challenge, signed, row, status };
}

test('a signed challenge binds an older registration without changing its keys', async () => {
  const d = await device();
  const keys = d.bundle();
  const first = await d.post('keys/upload', null, keys).expect(200);
  expect(first.body.identity_verified).toBe(false);
  const before = await d.row();
  const session = await login(d.user.id);
  await d.post('keys/claim', session, d.signed(await d.challenge(session))).expect(200);
  const after = await d.row();
  expect(after).toMatchObject({ id: before.id, identity_key_pub: before.identity_key_pub, owner_session_id: session.id });
  expect(after.identity_verified_at).not.toBeNull();
  expect((await d.status()).body).toEqual({ identity_key_pub: d.identity.identity_key_pub, identity_verified: true,
    one_time_prekeys_remaining: 1, kyber_prekeys_remaining: 1 });
  expect((await d.post('keys/upload', session, keys).expect(200)).body.identity_verified).toBe(true);
});

test('signing in again moves the registration with a signature, not a session alone', async () => {
  const d = await device();
  const keys = d.bundle();
  const old = await login(d.user.id);
  await d.post('keys/upload', old, keys).expect(200);
  const fresh = await login(d.user.id);
  await d.post('keys/upload', fresh, keys).expect(409);
  const c = await d.challenge(fresh);
  await d.post('keys/claim', fresh, d.signed(c, testIdentity())).expect(409);
  expect((await d.row()).owner_session_id).toBe(old.id);
  await d.post('keys/claim', fresh, d.signed(await d.challenge(fresh))).expect(200);
  expect((await d.row()).owner_session_id).toBe(fresh.id);
  await d.post('keys/upload', fresh, keys).expect(200);
  await d.post('keys/upload', old, keys).expect(409);
});

test('a challenge works once, for its own session, before it expires', async () => {
  const d = await device();
  const [a, b] = [await login(d.user.id), await login(d.user.id)];
  await d.post('keys/upload', a, d.bundle()).expect(200);

  const bad = await d.challenge(a);
  await d.post('keys/claim', a, d.signed(bad, testIdentity())).expect(409);
  await d.post('keys/claim', a, d.signed(bad)).expect(409);

  const borrowed = d.signed(await d.challenge(a));
  await d.post('keys/claim', b, borrowed).expect(409);

  const replaced = d.signed(await d.challenge(a));
  const current = d.signed(await d.challenge(a));
  await d.post('keys/claim', a, replaced).expect(409);
  const results = await Promise.all([d.post('keys/claim', a, current), d.post('keys/claim', a, current)]);
  expect(results.map(r => r.status).sort()).toEqual([200, 409]);

  const late = d.signed(await d.challenge(a));
  await query("UPDATE device_key_challenges SET expires_at = now() - interval '1 second'");
  expect((await d.post('keys/claim', a, late).expect(409)).body.code).toBe('key_claim_expired');
});

test('a challenge does not outlive the registration it was made for', async () => {
  const d = await device();
  const session = await login(d.user.id);
  await d.post('keys/upload', session, d.bundle()).expect(200);
  const stale = d.signed(await d.challenge(session));
  await d.post('revoke', session).expect(200);
  await d.post('keys/claim', session, stale).expect(409);
  await d.post('keys/challenge', session, { identity_key_pub: d.identity.identity_key_pub }).expect(404);

  const next = testIdentity();
  await d.post('keys/upload', session, d.bundle(next)).expect(200);
  await d.post('keys/claim', session, stale).expect(409);
  await d.post('keys/challenge', session, { identity_key_pub: d.identity.identity_key_pub }).expect(409);
  expect((await d.row()).identity_verified_at).toBeNull();
});

test('a challenge needs a live session and the right account', async () => {
  const d = await device();
  const session = await login(d.user.id);
  await d.post('keys/upload', session, d.bundle()).expect(200);
  const body = { identity_key_pub: d.identity.identity_key_pub };
  expect((await d.post('keys/challenge', null, body).expect(409)).body.code).toBe('key_session_changed');
  await d.post('keys/challenge', session, { ...body, owner_user_id: crypto.randomUUID() }).expect(403);
  const c = d.signed(await d.challenge(session));
  await query('UPDATE refresh_tokens SET revoked_at = now() WHERE id = $1', [session.id]);
  await d.post('keys/claim', session, c).expect(409);
});

test('new keys after signing out give the person’s groups a new epoch', async () => {
  const d = await device();
  const session = await login(d.user.id);
  const { rows: [group] } = await query("INSERT INTO conversations(conversation_type, name) VALUES('group', 'Trip') RETURNING id", []);
  await query('INSERT INTO conversation_members(conversation_id, user_id) VALUES($1, $2)', [group.id, d.user.id]);
  const epoch = async () => (await query('SELECT epoch FROM conversations WHERE id = $1', [group.id])).rows[0].epoch;
  const keys = d.bundle();
  await d.post('keys/upload', session, keys).expect(200);
  await d.post('keys/upload', session, keys).expect(200);
  expect(await epoch()).toBe(0);
  await d.post('revoke', session).expect(200);
  await d.post('keys/upload', session, d.bundle(testIdentity())).expect(200);
  expect(await epoch()).toBe(1);
});

test('status is empty before setup', async () => {
  const d = await device();
  expect((await d.status()).body).toEqual({ identity_key_pub: null, identity_verified: false,
    one_time_prekeys_remaining: 0, kyber_prekeys_remaining: 0 });
});

test('a chat reports when its last unencrypted message was sent', async () => {
  const [a, b] = [await createTestUser(), await createTestUser()];
  await createMutualFollow(a.user.id, b.user.id);
  const { rows: [chat] } = await query(
    "INSERT INTO conversations(conversation_type, user_a_id, user_b_id) VALUES('direct', LEAST($1::uuid, $2::uuid), GREATEST($1::uuid, $2::uuid)) RETURNING id",
    [a.user.id, b.user.id]);
  await query('INSERT INTO conversation_members(conversation_id, user_id) VALUES($1, $2), ($1, $3)', [chat.id, a.user.id, b.user.id]);
  const get = async () => (await request(app).get(`/v1/conversations/${chat.id}`)
    .auth(a.token, { type: 'bearer' }).expect(200)).body.conversation;
  expect((await get()).last_unencrypted_at).toBeNull();
  await query(`INSERT INTO messages(conversation_id, sender_id, body, envelope_type, created_at)
    VALUES($1, $2, 'old', 'legacy_plaintext', '2026-01-02T03:04:05Z'), ($1, $2, 'older', 'legacy_plaintext', '2026-01-01T00:00:00Z')`,
  [chat.id, b.user.id]);
  await query(`INSERT INTO messages(conversation_id, sender_id, ciphertext, envelope_type, protocol_version)
    VALUES($1, $2, '\\x01', 'signal_1to1', 2)`, [chat.id, b.user.id]);
  expect((await get()).last_unencrypted_at).toBe('2026-01-02T03:04:05.000Z');
});
