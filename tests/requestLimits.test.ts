import crypto from 'crypto';
import request from 'supertest';
import { app, createMutualFollow, createTestUser, query, setupTestServer } from './helpers';
import { MAX_NEW_CONTACTS_PER_MONTH } from '../src/routes/contacts';
import { AccountAction, MAX_WRONG_CODES_PER_DAY, requestEmailOtp, verifyEmailOtp } from '../src/services/emailOtp';
import { config } from '../src/config';
import { getPresignedPrivateUploadUrl, getPresignedUploadUrl, resolveStorageUrl } from '../src/storage';

setupTestServer();

const sha = (value: string) => crypto.createHash('sha256').update(value).digest('hex');
const send = (method: 'get' | 'post' | 'put' | 'patch', path: string, token: string, body?: object) =>
  request(app)[method](`/v1${path}`).auth(token, { type: 'bearer' }).send(body);

describe('request size', () => {
  const large = (size: number) => ({ padding: 'x'.repeat(size) });

  test('large bodies are refused, and before sign-in for the bigger limits', async () => {
    const { token } = await createTestUser();
    await request(app).post('/v1/auth/request-otp').send(large(200_000)).expect(413);
    await send('patch', '/users/me', token, large(200_000)).expect(413);
    await request(app).post('/v1/contacts/sync').send(large(6_000_000)).expect(401);
    await request(app).post('/v1/devices/keys/upload').send(large(600_000)).expect(401);
    await send('post', '/contacts/sync', token, large(6_000_000)).expect(413);
    await send('post', '/devices/keys/upload', token, large(600_000)).expect(413);
  });

  test('a full address book and a full set of keys still fit', async () => {
    const { token } = await createTestUser();
    const hashes = Array.from({ length: 5000 }, () => crypto.randomBytes(32).toString('hex'));
    await send('post', '/contacts/sync', token, { hashes }).expect(200);
    // Refused for its contents, not its size.
    await send('post', '/devices/keys/upload', token, large(300_000)).expect(400);
  });

  test('a message has its own limit', async () => {
    const { user, token } = await createTestUser();
    const { user: friend } = await createTestUser();
    await createMutualFollow(user.id, friend.id);
    const { rows: [chat] } = await query(
      `INSERT INTO conversations (conversation_type, user_a_id, user_b_id, created_by, is_e2ee)
       VALUES ('direct', LEAST($1::uuid, $2::uuid), GREATEST($1::uuid, $2::uuid), $1, true) RETURNING id`,
      [user.id, friend.id]);
    await query('INSERT INTO conversation_members (conversation_id, user_id) SELECT $1, unnest($2::uuid[])',
      [chat.id, [user.id, friend.id]]);
    const message = (size: number) => send('post', `/conversations/${chat.id}/messages`, token,
      { envelope_type: 'signal_1to1', ciphertext: Buffer.alloc(size, 1).toString('base64') });
    expect((await message(60_000)).status).toBe(413);
    expect((await message(10_000)).status).not.toBe(413);
  });
});

test('malformed values are a bad request rather than a server error', async () => {
  const { token } = await createTestUser();
  const errors = jest.spyOn(console, 'error').mockImplementation(() => {});
  for (const path of ['/posts/not-an-id', '/users/not-an-id', '/conversations/not-an-id']) {
    expect((await send('get', path, token)).status).toBeLessThan(500);
  }
  expect((await send('patch', '/users/me', token, { display_name: 'a\u0000b' })).status).toBeLessThan(500);
  expect(errors).not.toHaveBeenCalled();
  errors.mockRestore();
});

describe('contact lookup', () => {
  const sync = (token: string, hashes: unknown[]) => send('post', '/contacts/sync', token, { hashes });
  const spend = (userId: string, added: number, age = '0 days') =>
    query('INSERT INTO contact_lookups (user_id, added, looked_up_at) VALUES ($1, $2, now() - $3::interval)', [userId, added, age]);

  async function findable() {
    const { user } = await createTestUser();
    const hash = sha(user.id);
    await query("UPDATE users SET phone_hash = $2, email = id || '@example.test' WHERE id = $1", [user.id, hash]);
    return { id: user.id as string, hash };
  }
  const found = (res: request.Response) => res.body.matches.map((match: { id: string }) => match.id).sort();

  test('stops finding new people once the monthly allowance is spent', async () => {
    const { user, token } = await createTestUser();
    const [known, extra] = [await findable(), await findable()];
    expect(found(await sync(token, [known.hash]).expect(200))).toEqual([known.id]);
    await spend(user.id, MAX_NEW_CONTACTS_PER_MONTH - 1);
    // The address book they already had keeps working.
    expect(found(await sync(token, [extra.hash, known.hash]).expect(200))).toEqual([known.id]);
  });

  test('repeat syncs cost nothing and old lookups expire', async () => {
    const { user, token } = await createTestUser();
    const { id, hash } = await findable();
    await spend(user.id, MAX_NEW_CONTACTS_PER_MONTH, '31 days');
    for (let i = 0; i < 3; i++) expect(found(await sync(token, [hash]).expect(200))).toEqual([id]);
    expect((await query('SELECT added FROM contact_lookups WHERE user_id = $1', [user.id])).rows).toEqual([{ added: 1 }]);
  });

  test('ignores anything that is not a hash and forgets removed contacts', async () => {
    const { user, token } = await createTestUser();
    const [first, second] = [await findable(), await findable()];
    await sync(token, [first.hash, 'short', 7, null, { a: 1 }, first.hash]).expect(200);
    await sync(token, [second.hash]).expect(200);
    expect((await query('SELECT phone_hash FROM contact_hashes WHERE user_id = $1', [user.id])).rows)
      .toEqual([{ phone_hash: second.hash }]);
  });
});

describe('email codes', () => {
  const done = async () => {};
  const store = (email: string, purpose: string) => query(
    `INSERT INTO email_otps (email, code_hash, expires_at, created_at, purpose)
     VALUES ($1, $2, now() + interval '10 minutes', now() - interval '1 minute', $3)`, [email, sha('123456'), purpose]);

  test('wrong codes are capped for a day across new codes', async () => {
    const email = 'guess@example.test';
    await store(email, 'login');
    await query('INSERT INTO email_otp_failures (email_hash) SELECT $1 FROM generate_series(1, $2)',
      [sha(email), MAX_WRONG_CODES_PER_DAY - 1]);
    await expect(verifyEmailOtp(email, '000000', done)).rejects.toMatchObject({ statusCode: 400 });
    await expect(verifyEmailOtp(email, '123456', done)).rejects.toMatchObject({ statusCode: 429 });
    await query("UPDATE email_otp_failures SET failed_at = now() - interval '25 hours'");
    await expect(verifyEmailOtp(email, '123456', done)).resolves.toBeUndefined();
  });

  test('a login code does not cancel one for another purpose', async () => {
    const email = 'owner@example.test';
    await store(email, 'account-deletion');
    await requestEmailOtp(email);
    await expect(verifyEmailOtp(email, '123456', done, { purpose: 'account-deletion', userId: crypto.randomUUID() }))
      .resolves.toBeUndefined();
  });

  const purposes: AccountAction['purpose'][] = [
    'messaging-device-change', 'email-change-current', 'email-change-new', 'account-deletion'];

  test.each(purposes)('sign-in attempts do not use up the limit for %s', async (purpose) => {
    const email = `${purpose}@example.test`;
    const action = { purpose, userId: crypto.randomUUID() };
    await query('INSERT INTO email_otp_failures (email_hash) SELECT $1 FROM generate_series(1, $2)',
      [sha(email), MAX_WRONG_CODES_PER_DAY]);
    await store(email, purpose);
    await expect(verifyEmailOtp(email, '123456', done, action)).resolves.toBeUndefined();
  });

  test('confirming something is still limited, for that account and purpose only', async () => {
    const email = 'limited@example.test';
    const action: AccountAction = { purpose: 'account-deletion', userId: crypto.randomUUID() };
    for (let i = 0; i < MAX_WRONG_CODES_PER_DAY / 5; i++) {
      await query('DELETE FROM email_otps WHERE email = $1', [email]);
      await store(email, action.purpose);
      for (let n = 0; n < 5; n++) {
        await expect(verifyEmailOtp(email, '000000', done, action)).rejects.toMatchObject({ statusCode: 400 });
      }
    }
    await query('DELETE FROM email_otps WHERE email = $1', [email]);
    await store(email, action.purpose);
    await expect(verifyEmailOtp(email, '123456', done, action))
      .rejects.toMatchObject({ statusCode: 429, retryAfterSeconds: expect.any(Number) });
    await expect(verifyEmailOtp(email, '123456', done, { ...action, userId: crypto.randomUUID() })).resolves.toBeUndefined();
    await store(email, 'login');
    await expect(verifyEmailOtp(email, '123456', done)).resolves.toBeUndefined();
  });
});

describe('uploads', () => {
  const paths = ['/posts/upload-url', '/stories/upload-url', '/users/me/upload-url', '/dm-attachments/upload-url'];

  test.each(paths)('%s refuses web pages and scripts', async (path) => {
    const { token } = await createTestUser();
    for (const content_type of ['text/html', 'image/svg+xml', 'application/javascript', 'image/jpeg; x', ['image/jpeg'], '']) {
      await send('post', path, token, { content_type }).expect(400);
    }
    await send('post', path, token, { content_type: 'image/jpeg' }).expect(200);
  });

  test('links only accept the type they were made for', async () => {
    const original = { ...config };
    Object.assign(config, { s3Endpoint: 'https://storage.example.test', s3AccessKey: 'key', s3SecretKey: 'secret' });
    try {
      for (const link of [await getPresignedUploadUrl('a.jpg', 'image/jpeg'), await getPresignedPrivateUploadUrl('dm/a', 'image/jpeg')]) {
        expect(new URL(link).searchParams.get('X-Amz-SignedHeaders')).toBe('content-type;host');
      }
    } finally { Object.assign(config, original); }
  });

  test('chat files never get a public link', () => {
    for (const key of ['dm/abc', '/dm/abc', 'DM/abc', 'voice-captions/abc']) expect(resolveStorageUrl(key)).toBe('');
  });
});

describe('profile details', () => {
  test('connection counts are only shown to connections', async () => {
    const { user, token } = await createTestUser();
    const { user: friend, token: friendToken } = await createTestUser();
    const { token: strangerToken } = await createTestUser();
    await query("UPDATE users SET email = id || '@example.test'");
    await createMutualFollow(user.id, friend.id);
    const count = async (viewer: string) => (await send('get', `/users/${user.id}`, viewer).expect(200)).body.user.mutual_follow_count;
    expect(await count(token)).toBe(1);
    expect(await count(friendToken)).toBe(1);
    expect(await count(strangerToken)).toBeUndefined();
  });

  test('a bio must be short text', async () => {
    const { token } = await createTestUser();
    await send('patch', '/users/me', token, { bio: 'x'.repeat(161) }).expect(400);
    await send('patch', '/users/me', token, { bio: { a: 1 } }).expect(400);
    await send('patch', '/users/me', token, { bio: 'x'.repeat(160) }).expect(200);
  });
});
