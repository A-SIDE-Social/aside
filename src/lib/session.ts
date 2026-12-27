import crypto from 'crypto';
import { AppError } from '../middleware/errorHandler';

/** A pool or an open transaction. */
export type Queryable = { query: (text: string, values?: any[]) => Promise<{ rows: any[] }> };

export const digest = (value: string) => crypto.createHash('sha256').update(value).digest('hex');

/** SQL for a login session that hasn't been ended. Arguments are column names or parameters. */
export const sessionIsLive = (id: string, userId: string) => `EXISTS (
  SELECT 1 FROM refresh_tokens live WHERE live.id = ${id} AND live.user_id = ${userId}
    AND live.revoked_at IS NULL AND live.expires_at > now())`;

export const sessionChanged = () =>
  new AppError(409, 'Refresh the current session and retry.', undefined, 'key_session_changed');

// Refresh credentials are only compared with current hashes; this operation
// does not rotate, extend, revive or consume a login session.
export async function currentSession(client: Queryable, userId: string, credential: unknown): Promise<string | null> {
  if (typeof credential !== 'string' || !credential || credential.length > 4096) return null;
  const { rows } = await client.query(`SELECT id FROM refresh_tokens WHERE user_id=$1 AND token_hash=$2
    AND revoked_at IS NULL AND expires_at > clock_timestamp() FOR SHARE`, [userId, digest(credential)]);
  return rows[0]?.id ?? null;
}
