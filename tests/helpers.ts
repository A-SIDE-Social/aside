import request from 'supertest';
import crypto from 'crypto';
import http from 'http';
import fs from 'fs';
import path from 'path';
import type { AddressInfo } from 'net';
import { app } from '../src/app';
import { pool, query } from '../src/db/pool';
import { initSocket } from '../src/socket';
import { generateAccessToken } from '../src/middleware/auth';
import { newSessionCredential } from '../src/services/refreshSession';

export { app, pool, query, generateAccessToken };

let server: http.Server;

// Helper to create a user directly in the DB and get a token
export async function createTestUser(overrides: Partial<{
  display_name: string;
  phone_e164: string;
  subscription_status: string;
}> = {}) {
  const autoUsername = `u${Math.random().toString(36).slice(2, 18)}`;
  const displayName = overrides.display_name || `Test User ${Math.random().toString(36).slice(2, 6)}`;
  const { rows } = await query(
    `INSERT INTO users (username, display_name, phone_e164, subscription_status)
     VALUES ($1, $2, $3, $4)
     RETURNING *`,
    [
      autoUsername,
      displayName,
      overrides.phone_e164 || `+1${Math.floor(Math.random() * 9000000000 + 1000000000)}`,
      overrides.subscription_status || 'free',
    ],
  );
  const user = rows[0];
  const token = generateAccessToken(user.id);
  return { user, token };
}

// A login session, with the credentials the app would hold for it
export async function login(userId: string) {
  const id = crypto.randomUUID();
  const refresh_token = newSessionCredential(id);
  await query(`INSERT INTO refresh_tokens (id, user_id, token_hash, expires_at, rotation_enabled)
    VALUES ($1, $2, $3, now() + interval '1 day', true)`,
    [id, userId, crypto.createHash('sha256').update(refresh_token).digest('hex')]);
  return { id, refresh_token, token: generateAccessToken(userId, id) };
}

export function serverUrl(): string {
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

// Confirms deletion the way the app does, with a login session and an email code
export async function deleteAccount(userId: string, token: string) {
  const sha = (value: string) => crypto.createHash('sha256').update(value).digest('hex');
  const refresh_token = crypto.randomUUID();
  const { rows: [{ email }] } = await query(
    "UPDATE users SET email = COALESCE(email, id || '@example.test') WHERE id = $1 RETURNING email", [userId]);
  await query("INSERT INTO refresh_tokens (user_id, token_hash, expires_at) VALUES ($1, $2, now() + interval '1 day')",
    [userId, sha(refresh_token)]);
  await query(`INSERT INTO email_otps (email, code_hash, expires_at, purpose)
    VALUES ($1, $2, now() + interval '10 minutes', 'account-deletion')`, [email, sha('123456')]);
  return request(app).delete('/v1/users/me').set('Authorization', `Bearer ${token}`)
    .send({ code: '123456', refresh_token });
}

// Helper to create mutual follow between two users
export async function createMutualFollow(userAId: string, userBId: string) {
  await query(
    `INSERT INTO follows (follower_id, followee_id) VALUES ($1, $2), ($2, $1)
     ON CONFLICT DO NOTHING`,
    [userAId, userBId],
  );
}

export function setupTestServer() {
  beforeAll(async () => {
    await query(`
      DROP SCHEMA public CASCADE;
      CREATE SCHEMA public;
      GRANT ALL ON SCHEMA public TO public;
    `);

    // Run all migrations in order
    const migrationsDir = path.join(__dirname, '../src/db/migrations');
    const migrationFiles = fs.readdirSync(migrationsDir)
      .filter((f: string) => f.endsWith('.sql'))
      .sort();
    for (const file of migrationFiles) {
      const sql = fs.readFileSync(path.join(migrationsDir, file), 'utf8');
      await query(sql);
    }

    server = http.createServer(app);
    initSocket(server);
    await new Promise<void>((resolve) => server.listen(0, resolve));
  });

  afterAll(async () => {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    await pool.end();
  });
}

export const mediaKey = (name: string) => `${crypto.randomUUID()}-${name}`;

const P = (1n << 255n) - 19n;
const mod = (value: bigint) => ((value % P) + P) % P;
function inverse(value: bigint): bigint {
  let [result, base, e] = [1n, mod(value), P - 2n];
  for (; e > 0n; e >>= 1n) { if (e & 1n) result = mod(result * base); base = mod(base * base); }
  return result;
}

// XEdDSA identity, for signed prekeys the API will accept
export function testIdentity() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync('ed25519');
  const edwards = publicKey.export({ format: 'der', type: 'spki' }).subarray(-32);
  const bytes = Buffer.from(edwards);
  bytes[31] &= 0x7f;
  const y = BigInt(`0x${bytes.reverse().toString('hex')}`);
  const u = mod((1n + y) * inverse(1n - y));
  const identity = Buffer.concat([Buffer.from([5]), Buffer.from(u.toString(16).padStart(64, '0'), 'hex').reverse()]);
  const sign = (message: Buffer) => {
    const signature = crypto.sign(null, message, privateKey);
    signature[63] |= edwards[31] & 0x80;
    return signature.toString('base64');
  };
  return {
    identity_key_pub: identity.toString('base64'),
    sign,
    signedPrekey(id: number) {
      const pub = crypto.randomBytes(33);
      return { id, public: pub.toString('base64'), signature: sign(pub) };
    },
  };
}
