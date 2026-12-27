import { Server as HttpServer } from 'http';
import { Server, Socket } from 'socket.io';
import { query } from './db/pool';
import { accessState, readAccessToken } from './middleware/auth';
import { corsOrigin } from './lib/cors';
import { sessionIsLive } from './lib/session';
import { performanceEnabled, socketConnections } from './performance';

const RECHECK_MS = 30_000;

let io: Server;

export function initSocket(httpServer: HttpServer): Server {
  io = new Server(httpServer, {
    cors: { origin: corsOrigin },
    // Clients only listen, so nothing they send should be large.
    maxHttpBufferSize: 16 * 1024,
  });

  io.use(async (socket: Socket, next) => {
    const token = socket.handshake.auth?.token;
    if (!token) return next(new Error('Authentication required'));

    try {
      const access = readAccessToken(token);
      const state = await accessState(access);
      if (state === 'inactive') return next(new Error('Account is no longer active'));
      if (state === 'signed_out') return next(new Error('Invalid token'));
      socket.data = { userId: access.userId, sessionId: access.sessionId };
      next();
    } catch {
      next(new Error('Invalid token'));
    }
  });

  io.on('connection', (socket: Socket) => {
    const measured = performanceEnabled();
    if (measured) socketConnections.inc();
    const { userId } = socket.data;
    socket.join(`user:${userId}`);

    socket.on('disconnect', () => {
      if (measured) socketConnections.dec();
      socket.leave(`user:${userId}`);
    });
  });

  const recheck = setInterval(() => closeEndedConnections(), RECHECK_MS);
  recheck.unref();
  httpServer.on('close', () => clearInterval(recheck));

  return io;
}

/** Drops open connections whose account or login has ended. */
export function closeEndedConnections(userId?: string): void {
  void dropEnded(userId).catch(() => { console.warn('Could not recheck open connections'); });
}

async function dropEnded(userId?: string): Promise<void> {
  const open = [...(io?.sockets.sockets.values() ?? [])]
    .filter((socket) => socket.data.userId && (!userId || socket.data.userId === userId));
  if (!open.length) return;
  const { rows } = await query<{ id: string }>(
    `SELECT c.id FROM unnest($1::text[], $2::uuid[], $3::uuid[]) AS c(id, user_id, session_id)
     JOIN users u ON u.id = c.user_id AND u.deleted_at IS NULL
     WHERE c.session_id IS NULL OR ${sessionIsLive('c.session_id', 'c.user_id')}`,
    [open.map((s) => s.id), open.map((s) => s.data.userId), open.map((s) => s.data.sessionId ?? null)]);
  const allowed = new Set(rows.map((row) => row.id));
  for (const socket of open) if (!allowed.has(socket.id)) socket.disconnect(true);
}

export function getIO(): Server {
  return io;
}
