import crypto from 'crypto';
import jwt from 'jsonwebtoken';
import { PoolClient } from 'pg';
import { config } from '../config';
import { getClient, query } from '../db/pool';
import { OtpDeliveryError, sendLockedLoginEmail, sendOtpEmail, EmailOtpPurpose } from '../email';
import { AppError } from '../middleware/errorHandler';

// Each code allows five tries, and this caps them across codes. Enough for
// any number of typos, but far too few to work through a million codes.
export const MAX_WRONG_CODES_PER_DAY = 50;
const hash = (value: string) => crypto.createHash('sha256').update(value).digest('hex');

/** Something a signed-in account confirms with an emailed code. */
export interface AccountAction {
  purpose: Exclude<EmailOtpPurpose, 'login'>;
  userId: string;
}

// Anyone can try to sign in, so those codes are counted by address. The rest
// need an account and are counted for that account only. Both are stored in
// email_hash.
const countKey = (email: string, action?: AccountAction) =>
  hash(action ? `${action.purpose}:${action.userId}` : email);

async function wrongCodes(client: Pick<PoolClient, 'query'>, key: string): Promise<{ wrong: number; retry_after: number }> {
  const { rows } = await client.query(
    `SELECT count(*)::int AS wrong,
            CEIL(EXTRACT(EPOCH FROM min(failed_at) + INTERVAL '24 hours' - now()))::int AS retry_after
     FROM email_otp_failures WHERE email_hash = $1 AND failed_at > now() - INTERVAL '24 hours'`, [key]);
  return rows[0];
}

const UNLOCK = 'sign-in-unlock';
const unlockKey = () => crypto.createHmac('sha256', config.jwtSecret).update('sign-in-unlock-v1').digest();

/** Only ever emailed to the address itself, so opening it proves who's asking. */
function unlockLink(email: string): string {
  const token = jwt.sign({ key: countKey(email) }, unlockKey(), { algorithm: 'HS256', audience: UNLOCK, expiresIn: '1h' });
  return `${config.publicApiUrl}/sign-in/unlock?token=${token}`;
}

/** What an unlock link is for, or null if it's expired or not one of ours. */
export function readUnlockToken(token: unknown): string | null {
  if (typeof token !== 'string' || token.length > 1024) return null;
  try {
    const payload = jwt.verify(token, unlockKey(), { algorithms: ['HS256'], audience: UNLOCK });
    return typeof payload !== 'string' && typeof payload.key === 'string' ? payload.key : null;
  } catch { return null; }
}

export async function clearWrongCodes(key: string): Promise<void> {
  await query('DELETE FROM email_otp_failures WHERE email_hash = $1', [key]);
}

export function usesReviewCode(email: string, now = Date.now()): boolean {
  return config.nodeEnv === 'production' && !!config.devOtp
    && config.devOtpAllowedEmails.includes(email)
    && config.devOtpExpiresAt !== null && now < config.devOtpExpiresAt;
}

/**
 * Mobile and admin login share one code and cooldown per address. Every other
 * purpose has its own, so asking for a login code can't cancel or delay it.
 */
export async function requestEmailOtp(
  email: string,
  purpose: EmailOtpPurpose = 'login',
  // Replaces the code email, so an address with an account looks no different.
  sendInstead?: (email: string) => Promise<void>,
): Promise<void> {
  const isDev = config.nodeEnv === 'development' || config.nodeEnv === 'test';
  // Login only.
  const skipDelivery = !!config.devOtp && (isDev || (purpose === 'login' && usesReviewCode(email)));
  const code = skipDelivery ? config.devOtp : crypto.randomInt(100000, 1000000).toString();
  const codeHash = hash(code);

  const client = await getClient();
  let otpId: string;
  let locked = false;
  try {
    await client.query('BEGIN');
    // Serialize the check and replacement even when there is no existing row.
    // The transaction ends before Postmark is called; network delays hold no lock.
    await client.query("SELECT pg_advisory_xact_lock(hashtextextended('email-otp:' || $1::text, 0))", [email]);
    const { rows: recent } = await client.query(
      `SELECT GREATEST(1, CEIL(EXTRACT(EPOCH FROM
         created_at + INTERVAL '30 seconds' - clock_timestamp())))::int AS retry_after_seconds
       FROM email_otps WHERE email = $1 AND purpose = $2
       AND created_at > clock_timestamp() - INTERVAL '30 seconds'`, [email, purpose],
    );
    if (recent.length) throw new AppError(429, 'Please wait before requesting another code',
      'rate_limited', 'otp_cooldown', recent[0].retry_after_seconds);
    await client.query('DELETE FROM email_otps WHERE email = $1 AND purpose = $2', [email, purpose]);
    const { rows } = await client.query<{ id: string }>(
      `INSERT INTO email_otps (email, code_hash, expires_at, created_at, purpose)
       VALUES ($1, $2, clock_timestamp() + INTERVAL '10 minutes', clock_timestamp(), $3) RETURNING id`,
      [email, codeHash, purpose],
    );
    otpId = rows[0].id;
    locked = purpose === 'login' && (await wrongCodes(client, countKey(email))).wrong >= MAX_WRONG_CODES_PER_DAY;
    await client.query('COMMIT');
  } catch (error) {
    await client.query('ROLLBACK').catch(() => {
      console.warn('[OTP] Storage rollback failed');
    });
    throw error;
  } finally {
    client.release();
  }

  if (skipDelivery) return;
  try {
    if (sendInstead) await sendInstead(email);
    else if (locked) await sendLockedLoginEmail(email, code, unlockLink(email));
    else if (purpose === 'login') await sendOtpEmail(email, code);
    else await sendOtpEmail(email, code, purpose);
  } catch (error) {
    if (error instanceof OtpDeliveryError && error.definitelyRejected) {
      // Retain created_at to enforce the cooldown, but make this code unusable.
      // A delayed failure must never invalidate a subsequent request's code.
      await query('UPDATE email_otps SET expires_at = clock_timestamp() WHERE id = $1', [otpId])
        .catch(() => { console.warn('[OTP] Failed to expire rejected code'); });
    }
    // A timeout/connection loss may happen after acceptance. Preserve that code
    // until normal expiry and never automatically resend an ambiguous request.
    throw error;
  }
}

/** Serialize issuance, guesses, and consumption on the same address lock.
 * Account creation and session issuance use this client so a rejected form or
 * failed write leaves the valid code intact without keeping another pool slot.
 */
export async function verifyEmailOtp<T>(
  email: string,
  code: string,
  complete: (client: PoolClient) => Promise<T>,
  action?: AccountAction,
): Promise<T> {
  const purpose: EmailOtpPurpose = action?.purpose ?? 'login';
  const key = countKey(email, action);
  const client = await getClient();
  let inTransaction = false;
  try {
    await client.query('BEGIN');
    inTransaction = true;
    await client.query("SELECT pg_advisory_xact_lock(hashtextextended('email-otp:' || $1::text, 0))", [email]);
    const { rows } = await client.query(
      `SELECT * FROM email_otps WHERE email = $1 AND purpose = $2 AND expires_at > clock_timestamp()
       ORDER BY created_at DESC LIMIT 1 FOR UPDATE`, [email, purpose],
    );
    const otp = rows[0];
    if (!otp) throw new AppError(400, 'Invalid or expired code', 'otp_invalid_or_expired', 'otp_invalid');
    if (otp.attempts >= 5) {
      // Keep the row so exhausting guesses cannot bypass the resend cooldown.
      throw new AppError(429, 'Too many attempts. Please request a new code.',
        'otp_attempt_limit', 'otp_attempt_limit');
    }
    const recent = await wrongCodes(client, key);
    if (recent.wrong >= MAX_WRONG_CODES_PER_DAY) {
      if (!action) {
        throw new AppError(429, 'Too many wrong codes for this email. Request a new code, then open the link we send with it.',
          'otp_attempt_limit', 'otp_attempt_limit');
      }
      throw new AppError(429, 'Too many attempts. Please try again tomorrow.',
        'otp_attempt_limit', 'otp_attempt_limit', Math.max(1, recent.retry_after));
    }
    if (hash(code) !== otp.code_hash) {
      await client.query('UPDATE email_otps SET attempts = attempts + 1 WHERE id = $1', [otp.id]);
      await client.query("DELETE FROM email_otp_failures WHERE failed_at < now() - INTERVAL '24 hours'");
      await client.query('INSERT INTO email_otp_failures (email_hash) VALUES ($1)', [key]);
      await client.query('COMMIT');
      inTransaction = false;
      throw new AppError(400, 'Invalid code', 'otp_incorrect', 'otp_invalid');
    }
    const result = await complete(client);
    await client.query('DELETE FROM email_otps WHERE id = $1', [otp.id]);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    if (inTransaction) await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
