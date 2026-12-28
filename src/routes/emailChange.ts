import { Router } from 'express';
import crypto from 'crypto';
import jwt from 'jsonwebtoken';
import { query } from '../db/pool';
import { asyncHandler } from '../helpers';
import { AppError } from '../middleware/errorHandler';
import { authLimit } from '../middleware/rateLimit';
import { config } from '../config';
import { requestEmailOtp, verifyEmailOtp } from '../services/emailOtp';
import { sendAddressInUseEmail, sendEmailChangedNotice } from '../email';
import { currentSession, digest, sessionChanged } from '../lib/session';
import { normalizeEmail } from '../lib/emailAddress';

// Mounted at /v1/users/me/email. The account keeps its current address until
// the last step, so stopping at any point changes nothing.
const router = Router();

const AUDIENCE = 'email-change';
const ticketKey = () => crypto.createHmac('sha256', config.jwtSecret).update('email-change-v1').digest();
const restart = () => new AppError(409, 'Start again to change your email.', undefined, 'email_change_restart');
const unavailable = () => new AppError(409, 'That email can’t be used. Try another one.', undefined, 'email_unavailable');

async function requireSession(userId: string, credential: unknown): Promise<string> {
  const sessionId = await currentSession({ query }, userId, credential);
  if (!sessionId) throw sessionChanged();
  return sessionId;
}

async function currentEmail(userId: string): Promise<string> {
  const { rows } = await query('SELECT email FROM users WHERE id = $1 AND deleted_at IS NULL', [userId]);
  if (!rows[0]?.email) throw restart();
  return rows[0].email;
}

function readCode(value: unknown): string {
  if (typeof value !== 'string' || !/^\d{6}$/.test(value)) {
    throw new AppError(400, 'Enter the six-digit email code', 'otp_incorrect', 'otp_invalid');
  }
  return value;
}

function readNewEmail(value: unknown): string {
  const email = normalizeEmail(value);
  if (!email) throw new AppError(400, 'Enter a valid email address');
  return email;
}

/** Proves the current address was confirmed by this account and session. */
function readTicket(value: unknown, userId: string, sessionId: string): string {
  try {
    if (typeof value !== 'string' || value.length > 4096) throw restart();
    const payload = jwt.verify(value, ticketKey(), { algorithms: ['HS256'], audience: AUDIENCE });
    if (typeof payload === 'string' || payload.userId !== userId || payload.sessionId !== sessionId ||
        typeof payload.emailHash !== 'string') throw restart();
    return payload.emailHash;
  } catch { throw restart(); }
}

const isTaken = async (email: string) =>
  (await query('SELECT 1 FROM users WHERE LOWER(email) = $1 LIMIT 1', [email])).rows.length > 0;

// 1. Email a code to the current address.
router.post('/start', authLimit, asyncHandler(async (req: any, res: any) => {
  const { userId } = req.user!;
  await requireSession(userId, req.body?.refresh_token);
  await requestEmailOtp(await currentEmail(userId), 'email-change-current');
  res.json({ message: 'Code sent' });
}));

// 2. Exchange that code for a ticket.
router.post('/verify', authLimit, asyncHandler(async (req: any, res: any) => {
  const { userId } = req.user!;
  const code = readCode(req.body?.code);
  const sessionId = await requireSession(userId, req.body.refresh_token);
  const email = await currentEmail(userId);
  await verifyEmailOtp(email, code, async () => {}, { purpose: 'email-change-current', userId });
  const ticket = jwt.sign({ userId, sessionId, emailHash: digest(email) }, ticketKey(),
    { algorithm: 'HS256', audience: AUDIENCE, expiresIn: '20m' });
  res.set('Cache-Control', 'private, no-store').json({ ticket });
}));

// 3. Email a code to the new address. May be repeated to fix a typo.
router.post('/new', authLimit, asyncHandler(async (req: any, res: any) => {
  const { userId } = req.user!;
  const newEmail = readNewEmail(req.body?.email);
  const sessionId = await requireSession(userId, req.body.refresh_token);
  const emailHash = readTicket(req.body.ticket, userId, sessionId);
  const email = await currentEmail(userId);
  if (digest(email) !== emailHash) throw restart();
  if (email.toLowerCase() === newEmail) throw new AppError(400, 'That’s already your sign-in email.');
  await requestEmailOtp(newEmail, 'email-change-new', await isTaken(newEmail) ? sendAddressInUseEmail : undefined);
  res.json({ message: 'Code sent' });
}));

// 4. Switch over once the new address is confirmed.
router.post('/confirm', authLimit, asyncHandler(async (req: any, res: any) => {
  const { userId } = req.user!;
  const newEmail = readNewEmail(req.body?.email);
  const code = readCode(req.body.code);
  const sessionId = await requireSession(userId, req.body.refresh_token);
  const emailHash = readTicket(req.body.ticket, userId, sessionId);
  const previous = await currentEmail(userId);
  // The change went through but the response was lost.
  if (previous === newEmail) return res.json({ email: newEmail });
  if (digest(previous) !== emailHash) throw restart();

  await verifyEmailOtp(newEmail, code, async client => {
    // Before the account row: signing in locks these in the same order.
    await client.query('DELETE FROM email_otps WHERE email = $1', [previous]);
    if (await currentSession(client, userId, req.body.refresh_token) !== sessionId) throw sessionChanged();
    const { rows: [account] } = await client.query(
      'SELECT email FROM users WHERE id = $1 AND deleted_at IS NULL FOR UPDATE', [userId]);
    if (!account?.email || digest(account.email) !== emailHash) throw restart();
    const { rows: taken } = await client.query(
      'SELECT 1 FROM users WHERE LOWER(email) = $1 AND id <> $2 LIMIT 1', [newEmail, userId]);
    if (taken.length) throw unavailable();
    try {
      await client.query('UPDATE users SET email = $2, email_hash = $3, updated_at = now() WHERE id = $1',
        [userId, newEmail, digest(newEmail)]);
    } catch (error) {
      if ((error as { code?: string }).code === '23505') throw unavailable();
      throw error;
    }
  }, { purpose: 'email-change-new', userId });

  void sendEmailChangedNotice(previous).catch(() => { console.warn('[Email] Email change notice failed'); });
  res.json({ email: newEmail });
}));

export default router;
