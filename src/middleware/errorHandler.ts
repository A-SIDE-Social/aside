import { Request, Response, NextFunction } from 'express';
import { FailureReason } from '../lib/failureReason';

export class AppError extends Error {
  constructor(
    public statusCode: number,
    message: string,
    public reason?: FailureReason,
    public code?: 'key_bundle_incomplete' | 'key_bundle_conflict' | 'key_prekey_conflict' | 'key_recovery_required'
      | 'otp_invalid' | 'otp_attempt_limit' | 'otp_cooldown' | 'auth_rate_limited' | 'encryption_required' | 'family_additions_paused' | 'key_bundle_limit'
      | 'otp_delivery_uncertain' | 'otp_delivery_failed' | 'registration_required' | 'key_session_changed'
      | 'key_claim_expired' | 'email_change_restart' | 'email_unavailable' | 'peer_keys_unavailable',
    public retryAfterSeconds?: number,
  ) {
    super(message);
    this.name = 'AppError';
  }
}

export function errorHandler(err: Error, _req: Request, res: Response, next: NextFunction): void {
  if (res.headersSent) { next(err); return; }
  if (err instanceof AppError) {
    res.locals.failureReason = err.reason;
    if (err.retryAfterSeconds != null) res.setHeader('Retry-After', err.retryAfterSeconds);
    res.status(err.statusCode).json({
      error: err.message,
      ...(err.code ? { code: err.code } : {}),
      ...(err.retryAfterSeconds != null ? { retry_after_seconds: err.retryAfterSeconds } : {}),
    });
    return;
  }

  // body-parser errors carry status + type; never reflect their message/body.
  // Do not trust arbitrary errors' status fields (e.g. provider HTTP failures).
  const bodyError = err as Error & { type?: string; status?: number };
  const bodyErrors: Record<string, [number, FailureReason, string]> = {
    'entity.parse.failed': [400, 'malformed_body', 'Invalid JSON body'],
    'request.size.invalid': [400, 'malformed_body', 'Invalid request body'],
    'request.aborted': [400, 'request_aborted', 'Request body was interrupted'],
    'entity.too.large': [413, 'payload_too_large', 'Request body is too large'],
    'encoding.unsupported': [415, 'unsupported_encoding', 'Unsupported request encoding'],
    'charset.unsupported': [415, 'unsupported_encoding', 'Unsupported request encoding'],
  };
  const knownBodyError = bodyError.type && Object.hasOwn(bodyErrors, bodyError.type)
    ? bodyErrors[bodyError.type] : undefined;
  if (knownBodyError && bodyError.status === knownBodyError[0]) {
    const [status, reason, message] = knownBodyError;
    res.locals.failureReason = reason;
    res.locals.failureStage = 'body';
    res.status(status).json({ error: message });
    return;
  }

  // Postgres refusing a malformed id, date, number or text.
  const sqlState = (err as { code?: unknown }).code;
  if (typeof sqlState === 'string' && ['22P02', '22007', '22008', '22003', '22021'].includes(sqlState)) {
    res.locals.failureReason = 'validation_failure';
    res.status(400).json({ error: 'Invalid request' });
    return;
  }

  // Database errors carry row values in their other fields.
  console.error('Unhandled error:', err.stack ?? err.message);
  res.status(500).json({ error: 'Internal server error' });
}
