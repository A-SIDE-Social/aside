import { Request, Response, NextFunction } from 'express';
import jwt from 'jsonwebtoken';
import crypto from 'crypto';
import { config } from '../config';
import { query } from '../db/pool';
import type { FailureAuthResult } from '../performance';
import { sessionIsLive } from '../lib/session';

export interface AuthPayload {
  userId: string;
  /** Missing from admin tokens and from tokens issued by older servers. */
  sessionId?: string;
}

declare global {
  namespace Express {
    interface Request {
      user?: AuthPayload;
    }
  }
}

export async function activeUserExists(userId: string): Promise<boolean> {
  const { rows } = await query(
    'SELECT 1 FROM users WHERE id = $1 AND deleted_at IS NULL',
    [userId],
  );
  return rows.length > 0;
}

export function readAccessToken(token: string): AuthPayload {
  const payload = jwt.verify(token, config.jwtSecret, { algorithms: ['HS256'] });
  if (typeof payload === 'string' || typeof payload.userId !== 'string') throw new Error('Invalid token');
  return payload as AuthPayload;
}

export async function accessState({ userId, sessionId }: AuthPayload): Promise<'active' | 'inactive' | 'signed_out'> {
  const { rows: [account] } = await query(
    `SELECT $2::uuid IS NULL OR ${sessionIsLive('$2::uuid', 'users.id')} AS signed_in
     FROM users WHERE id = $1 AND deleted_at IS NULL`, [userId, sessionId ?? null]);
  if (!account) return 'inactive';
  return account.signed_in ? 'active' : 'signed_out';
}

export const authenticate = requireAccess(false);

/** For cleanup that released apps only do after signing out. */
export const authenticateAfterSignOut = requireAccess(true);

function requireAccess(allowSignedOut: boolean) {
  return (req: Request, res: Response, next: NextFunction) => checkAccess(req, res, next, allowSignedOut);
}

async function checkAccess(
  req: Request,
  res: Response,
  next: NextFunction,
  allowSignedOut: boolean,
): Promise<void> {
  const setAuthResult = (result: FailureAuthResult) => {
    res.locals.authResult = result;
    if (result !== 'accepted') res.locals.failureStage = 'auth';
  };
  const header = req.headers.authorization;
  if (!header?.startsWith('Bearer ')) {
    setAuthResult('missing_or_malformed');
    res.status(401).json({ error: 'Missing or invalid authorization header' });
    return;
  }

  const token = header.slice(7);
  let payload: AuthPayload;
  try {
    payload = readAccessToken(token);
  } catch {
    setAuthResult('invalid_or_expired');
    res.status(401).json({ error: 'Invalid or expired token' });
    return;
  }

  try {
    const state = await accessState(payload);
    if (state === 'inactive') {
      setAuthResult('inactive_account');
      res.status(401).json({ error: 'Account is no longer active' });
      return;
    }
    if (state === 'signed_out' && !allowSignedOut) {
      setAuthResult('invalid_or_expired');
      res.status(401).json({ error: 'Invalid or expired token' });
      return;
    }
    setAuthResult('accepted');
    req.user = payload;
    next();
  } catch (err) {
    next(err);
  }
}

export function generateAccessToken(userId: string, sessionId?: string): string {
  return jwt.sign({ userId, ...(sessionId ? { sessionId } : {}) }, config.jwtSecret,
    { expiresIn: config.jwtExpiresIn } as jwt.SignOptions);
}

export function generateRefreshToken(userId: string): string {
  return jwt.sign({ userId }, config.jwtRefreshSecret, {
    expiresIn: config.refreshTokenExpiresIn, jwtid: crypto.randomUUID(), algorithm: 'HS256',
  } as jwt.SignOptions);
}
