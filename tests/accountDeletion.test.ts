import crypto from 'crypto';
import request from 'supertest';
import { app, createTestUser, query, setupTestServer } from './helpers';
import { config } from '../src/config';

const mockSendEmail = jest.fn();
jest.mock('postmark', () => ({ ServerClient: jest.fn().mockImplementation(() => ({ sendEmail: mockSendEmail })) }));
setupTestServer();

const original = { nodeEnv: config.nodeEnv, devOtp: config.devOtp, postmarkApiToken: config.postmarkApiToken,
  adminUserIds: config.adminUserIds };
beforeEach(() => {
  config.nodeEnv = 'production';
  config.devOtp = '';
  config.postmarkApiToken = 'isolated-test-token';
  mockSendEmail.mockReset().mockResolvedValue({ ErrorCode: 0 });
});
afterEach(() => { Object.assign(config, original); });

async function person() {
  const { user, token } = await createTestUser();
  const email = `${user.id}@example.test`;
  const refresh_token = crypto.randomUUID();
  await query('UPDATE users SET email = $2 WHERE id = $1', [user.id, email]);
  await query("INSERT INTO refresh_tokens(user_id, token_hash, expires_at) VALUES($1, $2, now() + interval '1 day')",
    [user.id, crypto.createHash('sha256').update(refresh_token).digest('hex')]);
  const code = () => request(app).post('/v1/users/me/deletion-code').auth(token, { type: 'bearer' }).send({ refresh_token });
  const remove = (body: object = {}) => request(app).delete('/v1/users/me').auth(token, { type: 'bearer' })
    .send({ refresh_token, ...body });
  const exists = async () => (await query('SELECT 1 FROM users WHERE id = $1', [user.id])).rows.length === 1;
  return { user, token, email, code, remove, exists };
}
const sentCode = () => mockSendEmail.mock.calls.at(-1)![0].Subject.slice(0, 6);

test('deletes the account with the emailed code, then says so', async () => {
  const p = await person();
  await p.code().expect(200);
  expect(mockSendEmail.mock.calls[0][0].TextBody).toMatch(/permanently deletes/);
  await p.remove({ code: sentCode() }).expect(200);
  expect(await p.exists()).toBe(false);
  expect((await query('SELECT 1 FROM email_otps WHERE email = $1', [p.email])).rows).toHaveLength(0);
  expect(mockSendEmail.mock.calls.at(-1)![0]).toMatchObject({ To: p.email, Subject: 'Your A/SIDE account was deleted' });
});

test('an access token alone deletes nothing', async () => {
  const p = await person();
  await p.remove().expect(400);
  await p.remove({ code: '000000' }).expect(400);
  await p.code().expect(200);
  const wrong = sentCode() === '111111' ? '222222' : '111111';
  await p.remove({ code: wrong }).expect(400);
  await p.remove({ code: sentCode(), refresh_token: 'other' }).expect(409);
  expect(await p.exists()).toBe(true);
  await p.remove({ code: sentCode() }).expect(200);
});

test('a login code cannot delete an account', async () => {
  const p = await person();
  await request(app).post('/v1/auth/request-otp').send({ email: p.email }).expect(200);
  await p.remove({ code: sentCode() }).expect(400);
  expect(await p.exists()).toBe(true);
});

test('admins are refused', async () => {
  const p = await person();
  config.adminUserIds = [p.user.id];
  await p.code().expect(403);
  await p.remove({ code: '123456' }).expect(403);
});

test('remaining group members are asked for fresh keys', async () => {
  const [p, friend] = [await person(), await createTestUser()];
  const { rows: [group] } = await query(
    "INSERT INTO conversations(conversation_type, name, created_by) VALUES('group', 'Trip', $1) RETURNING id", [p.user.id]);
  await query('INSERT INTO conversation_members(conversation_id, user_id) VALUES($1, $2), ($1, $3)',
    [group.id, p.user.id, friend.user.id]);
  await p.code().expect(200);
  await p.remove({ code: sentCode() }).expect(200);
  expect((await query('SELECT epoch, created_by FROM conversations WHERE id = $1', [group.id])).rows[0])
    .toEqual({ epoch: 1, created_by: friend.user.id });
});
