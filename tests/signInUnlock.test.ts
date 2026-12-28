import crypto from 'crypto';
import jwt from 'jsonwebtoken';
import request from 'supertest';
import { app, query, setupTestServer } from './helpers';
import { config } from '../src/config';
import { MAX_WRONG_CODES_PER_DAY } from '../src/services/emailOtp';

const mockSendEmail = jest.fn();
jest.mock('postmark', () => ({ ServerClient: jest.fn().mockImplementation(() => ({ sendEmail: mockSendEmail })) }));
setupTestServer();

const original = { ...config };
const sha = (value: string) => crypto.createHash('sha256').update(value).digest('hex');
let email = '';
let count = 0;

beforeEach(() => {
  email = `unlock-${++count}@example.com`;
  Object.assign(config, { nodeEnv: 'production', devOtp: '', postmarkApiToken: 'test', publicApiUrl: 'https://api.example.test' });
  mockSendEmail.mockReset().mockResolvedValue({ ErrorCode: 0 });
});
afterEach(() => { Object.assign(config, original); });

const verify = (code: string, address = email) =>
  request(app).post('/v1/auth/verify-otp').send({ email: address, code, display_name: 'Owner' });
async function newCode(address = email): Promise<{ code: string; link: string | null }> {
  await query("UPDATE email_otps SET created_at = created_at - interval '1 minute' WHERE email = $1", [address]);
  await request(app).post('/v1/auth/request-otp').send({ email: address }).expect(200);
  const { To, Subject, TextBody } = mockSendEmail.mock.calls.at(-1)[0];
  expect(To).toBe(address);
  return { code: Subject.slice(0, 6), link: TextBody.match(/^https:\/\/\S+$/m)?.[0] ?? null };
}
const other = (code: string) => (code === '000000' ? '000001' : '000000');
async function useUpLimit() {
  for (let i = 0; i < MAX_WRONG_CODES_PER_DAY / 5; i++) {
    const { code, link } = await newCode();
    expect(link).toBeNull();
    for (let n = 0; n < 5; n++) await verify(other(code)).expect(400);
  }
}
const path = (link: string) => link.replace('https://api.example.test', '');

test('the owner can sign in after someone else uses up the wrong-code limit', async () => {
  await useUpLimit();
  const { code, link } = await newCode();
  const refused = await verify(code).expect(429);
  expect(refused.body).toMatchObject({ code: 'otp_attempt_limit', error: expect.stringContaining('open the link') });
  // The app would count down from this, and there is nothing to wait for.
  expect(refused.body).not.toHaveProperty('retry_after_seconds');

  // Mail apps fetch links by themselves, so this alone must not unlock.
  const page = await request(app).get(path(link!)).expect(200);
  expect(page.text).toContain('<form method="post"');
  expect(page.headers).toMatchObject({ 'cache-control': 'private, no-store', 'referrer-policy': 'no-referrer' });
  await verify(code).expect(429);

  // Browsers send the page's own origin with the form.
  await request(app).post(path(link!)).set('Origin', 'https://api.example.test').type('form').send('').expect(200);
  await verify(code).expect(200);
  expect((await newCode()).link).toBeNull();
});

test('the limit still applies after unlocking', async () => {
  await useUpLimit();
  await request(app).post(path((await newCode()).link!)).expect(200);
  await useUpLimit();
  await verify((await newCode()).code).expect(429);
});

test('a link only unlocks the address it was sent to', async () => {
  await useUpLimit();
  const first = email;
  const { link } = await newCode();
  email = 'someone-else@example.com';
  await useUpLimit();
  await request(app).post(path(link!)).expect(200);
  await verify((await newCode(email)).code).expect(429);
  await verify((await newCode(first)).code, first).expect(200);
});

test('expired, altered and unrelated tokens do nothing', async () => {
  await useUpLimit();
  const { code, link } = await newCode();
  const token = new URL(link!).searchParams.get('token')!;
  const key = crypto.createHmac('sha256', config.jwtSecret).update('sign-in-unlock-v1').digest();
  const bad = [
    '', 'x', `${token}x`, 'x'.repeat(5000),
    jwt.sign({ key: sha(email) }, key, { audience: 'sign-in-unlock', expiresIn: -1 }),
    jwt.sign({ key: sha(email) }, key, { audience: 'email-change', expiresIn: '1h' }),
    jwt.sign({ key: sha(email) }, config.jwtSecret, { audience: 'sign-in-unlock', expiresIn: '1h' }),
  ];
  for (const value of bad) {
    for (const method of ['get', 'post'] as const) {
      await request(app)[method](`/sign-in/unlock?token=${value}`).expect(400);
    }
  }
  await request(app).post(`/sign-in/unlock?token=${token}&token=${token}`).expect(400);
  await request(app).post('/sign-in/unlock').expect(400);
  await verify(code).expect(429);
});
