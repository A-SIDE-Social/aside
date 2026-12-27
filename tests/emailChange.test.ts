import crypto from 'crypto';
import request from 'supertest';
import { app, createTestUser, query, setupTestServer } from './helpers';
import { config } from '../src/config';
import { requestEmailOtp, verifyEmailOtp } from '../src/services/emailOtp';

const mockSendEmail = jest.fn();
jest.mock('postmark', () => ({ ServerClient: jest.fn().mockImplementation(() => ({ sendEmail: mockSendEmail })) }));
setupTestServer();

const original = { nodeEnv: config.nodeEnv, devOtp: config.devOtp, postmarkApiToken: config.postmarkApiToken };
const sha = (value: string) => crypto.createHash('sha256').update(value).digest('hex');
const lastTo = (email: string) => [...mockSendEmail.mock.calls].reverse().find(call => call[0].To === email)?.[0];
const codeFor = (email: string): string => lastTo(email).Subject.slice(0, 6);

beforeEach(async () => {
  await query('DELETE FROM email_otps');
  config.nodeEnv = 'production';
  config.devOtp = '';
  config.postmarkApiToken = 'isolated-test-token';
  mockSendEmail.mockReset().mockResolvedValue({ ErrorCode: 0 });
});
afterEach(() => { Object.assign(config, original); });

async function login(userId: string) {
  const credential = crypto.randomBytes(32).toString('base64');
  await query("INSERT INTO refresh_tokens(user_id, token_hash, expires_at) VALUES($1, $2, now() + interval '1 year')",
    [userId, sha(credential)]);
  return credential;
}

async function account() {
  const { user, token } = await createTestUser();
  const email = `${user.id}@old.example`;
  await query('UPDATE users SET email = $2, email_hash = $3 WHERE id = $1', [user.id, email, sha(email)]);
  const refresh_token = await login(user.id);
  const post = (step: string, body: object = {}) => request(app).post(`/v1/users/me/email/${step}`)
    .auth(token, { type: 'bearer' }).send({ refresh_token, ...body });
  const ticket = async (): Promise<string> => {
    await post('start').expect(200);
    return (await post('verify', { code: codeFor(email) }).expect(200)).body.ticket;
  };
  return { user, token, email, refresh_token, post, ticket, next: `${user.id}@new.example` };
}
const saved = async (id: string) => (await query('SELECT email, email_hash FROM users WHERE id = $1', [id])).rows[0];

test('changes the address after both inboxes are confirmed, keeping the session', async () => {
  const a = await account();
  const ticket = await a.ticket();
  await a.post('new', { ticket, email: ` ${a.next.toUpperCase()} ` }).expect(200);
  expect((await saved(a.user.id)).email).toBe(a.email);

  const done = await a.post('confirm', { ticket, email: a.next, code: codeFor(a.next) }).expect(200);
  expect(done.body).toEqual({ email: a.next });
  expect(await saved(a.user.id)).toEqual({ email: a.next, email_hash: sha(a.next) });
  expect((await query('SELECT 1 FROM email_otps')).rows).toHaveLength(0);
  expect((await query('SELECT 1 FROM refresh_tokens WHERE user_id = $1 AND revoked_at IS NULL', [a.user.id])).rows).toHaveLength(1);

  const notice = lastTo(a.email);
  expect(notice.Subject).toMatch(/was changed/);
  expect(notice.TextBody).not.toContain(a.next);

  // A lost response can be retried even though the code is spent.
  await a.post('confirm', { ticket, email: a.next, code: '000000' }).expect(200);
  await a.post('new', { ticket, email: 'third@new.example' }).expect(409);
});

test('needs the current inbox first', async () => {
  const a = await account();
  await a.post('new', { email: a.next }).expect(409);
  await a.post('new', { ticket: 'not-a-ticket', email: a.next }).expect(409);
  await a.post('start').expect(200);
  const wrong = codeFor(a.email) === '111111' ? '222222' : '111111';
  expect((await a.post('verify', { code: wrong }).expect(400)).body.code).toBe('otp_invalid');
  expect(lastTo(a.next)).toBeUndefined();
});

test('codes only work for the step they were sent for', async () => {
  const a = await account();
  await a.post('start').expect(200);
  await expect(verifyEmailOtp(a.email, codeFor(a.email), async () => true)).rejects.toMatchObject({ code: 'otp_invalid' });
  await query('DELETE FROM email_otps');
  await requestEmailOtp(a.email);
  await a.post('verify', { code: codeFor(a.email) }).expect(400);

  await query('DELETE FROM email_otps');
  const ticket = await a.ticket();
  await requestEmailOtp(a.next);
  await a.post('confirm', { ticket, email: a.next, code: codeFor(a.next) }).expect(400);
  expect((await saved(a.user.id)).email).toBe(a.email);
});

test('an address with an account answers the same way and gets a notice, not a code', async () => {
  const a = await account();
  const other = await account();
  const ticket = await a.ticket();
  const free = await a.post('new', { ticket, email: a.next }).expect(200);
  const taken = await a.post('new', { ticket, email: other.email }).expect(200);
  expect(taken.body).toEqual(free.body);
  expect(lastTo(other.email).Subject).toMatch(/already has an A\/SIDE account/);
  expect(lastTo(other.email).TextBody).not.toMatch(/\d{6}/);

  const again = [await a.post('new', { ticket, email: a.next }), await a.post('new', { ticket, email: other.email })];
  expect(again.map(r => [r.status, r.body.code])).toEqual([[429, 'otp_cooldown'], [429, 'otp_cooldown']]);
  const guess = await a.post('confirm', { ticket, email: other.email, code: '000000' }).expect(400);
  expect(guess.body.code).toBe('otp_invalid');
  expect((await saved(other.user.id)).email).toBe(other.email);
});

test('an address taken between the code and the last step is refused', async () => {
  const a = await account();
  const other = await account();
  const ticket = await a.ticket();
  await a.post('new', { ticket, email: a.next }).expect(200);
  await query('UPDATE users SET email = $2 WHERE id = $1', [other.user.id, a.next.toUpperCase()]);
  const response = await a.post('confirm', { ticket, email: a.next, code: codeFor(a.next) }).expect(409);
  expect(response.body.code).toBe('email_unavailable');
  expect((await saved(a.user.id)).email).toBe(a.email);
});

test('two accounts racing for one address: one gets it', async () => {
  const [a, b] = [await account(), await account()];
  const [ta, tb] = [await a.ticket(), await b.ticket()];
  await a.post('new', { ticket: ta, email: a.next }).expect(200);
  const code = codeFor(a.next);
  const results = await Promise.all([
    a.post('confirm', { ticket: ta, email: a.next, code }), b.post('confirm', { ticket: tb, email: a.next, code }),
  ]);
  expect(results.map(r => r.status).filter(status => status === 200)).toHaveLength(1);
  expect((await query('SELECT 1 FROM users WHERE email = $1', [a.next])).rows).toHaveLength(1);
});

test('a ticket belongs to one account, one session and one starting address', async () => {
  const [a, b] = [await account(), await account()];
  const ticket = await a.ticket();
  await b.post('new', { ticket, email: a.next }).expect(409);
  await a.post('new', { ticket, email: a.next, refresh_token: await login(a.user.id) }).expect(409);
  const missing = await a.post('new', { ticket, email: a.next, refresh_token: 'unknown' }).expect(409);
  expect(missing.body.code).toBe('key_session_changed');

  await query('UPDATE users SET email = $2 WHERE id = $1', [a.user.id, 'support-changed@old.example']);
  const stale = await a.post('new', { ticket, email: a.next }).expect(409);
  expect(stale.body.code).toBe('email_change_restart');
});

test('bad and unchanged addresses are refused without sending anything', async () => {
  const a = await account();
  const ticket = await a.ticket();
  mockSendEmail.mockClear();
  await a.post('new', { ticket, email: 'nope' }).expect(400);
  await a.post('new', { ticket, email: a.email }).expect(400);
  expect(mockSendEmail).not.toHaveBeenCalled();
});

test('a signed-out session cannot finish', async () => {
  const a = await account();
  const ticket = await a.ticket();
  await a.post('new', { ticket, email: a.next }).expect(200);
  await query('UPDATE refresh_tokens SET revoked_at = now() WHERE user_id = $1', [a.user.id]);
  await a.post('confirm', { ticket, email: a.next, code: codeFor(a.next) }).expect(409);
  expect((await saved(a.user.id)).email).toBe(a.email);
});
