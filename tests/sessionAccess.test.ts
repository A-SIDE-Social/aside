import jwt from 'jsonwebtoken';
import request from 'supertest';
import { io as createSocket, Socket } from 'socket.io-client';
import { app, createMutualFollow, createTestUser, deleteAccount, login, query, serverUrl, setupTestServer } from './helpers';
import { config } from '../src/config';
import { getNewPostRecipientIds, getTokensByUser, getTokensForUsers } from '../src/firebase';
import { closeEndedConnections } from '../src/socket';

setupTestServer();

const sockets: Socket[] = [];
afterEach(() => { for (const socket of sockets.splice(0)) socket.disconnect(); });

async function connect(token: string): Promise<Socket> {
  const socket = createSocket(serverUrl(), { auth: { token }, transports: ['websocket'], forceNew: true, reconnection: false });
  sockets.push(socket);
  await new Promise<void>((resolve, reject) => {
    socket.once('connect', resolve);
    socket.once('connect_error', reject);
  });
  return socket;
}
const closed = (socket: Socket) => new Promise<string>((resolve) => { socket.once('disconnect', resolve); });
const me = (token: string) => request(app).get('/v1/users/me').auth(token, { type: 'bearer' });
const addPushToken = (token: string, value: string) => request(app).post('/v1/devices/token')
  .auth(token, { type: 'bearer' }).send({ token: value, platform: 'ios' }).expect(200);
const removePushToken = (token: string, value: string) => request(app).delete('/v1/devices/token')
  .auth(token, { type: 'bearer' }).send({ token: value });
const signOut = (refresh_token: string) =>
  request(app).delete('/v1/auth/session').send({ refresh_token }).expect(200);
const endSession = (id: string) => query('UPDATE refresh_tokens SET revoked_at = now() WHERE id = $1', [id]);

describe('access tokens', () => {
  test('stop working when their login ends', async () => {
    const { user } = await createTestUser();
    const [first, second] = [await login(user.id), await login(user.id)];
    await me(first.token).expect(200);
    await signOut(first.refresh_token);
    await me(first.token).expect(401);
    await me(second.token).expect(200);
    await endSession(second.id);
    await me(second.token).expect(401);
  });

  test('from a refresh belong to the same login', async () => {
    const { user } = await createTestUser();
    const session = await login(user.id);
    const res = await request(app).post('/v1/auth/refresh')
      .send({ refresh_token: session.refresh_token, rotation_nonce: 'n'.repeat(43) });
    expect(res.status).toBe(200);
    expect(jwt.decode(res.body.access_token)).toMatchObject({ userId: user.id, sessionId: session.id });
  });

  test('cannot borrow another account’s login', async () => {
    const { user } = await createTestUser();
    const { user: other } = await createTestUser();
    const { id } = await login(other.id);
    await me(jwt.sign({ userId: user.id, sessionId: id }, config.jwtSecret)).expect(401);
  });

  test('without a login still work, for sessions from before the update', async () => {
    const { token } = await createTestUser();
    await me(token).expect(200);
  });

  test('signed another way are refused', async () => {
    const { user } = await createTestUser();
    await me(jwt.sign({ userId: user.id }, config.jwtSecret, { algorithm: 'HS512' })).expect(401);
    await me(jwt.sign({ userId: user.id }, '', { algorithm: 'none' })).expect(401);
  });
});

describe('open connections', () => {
  test('close at sign-out while other devices stay connected', async () => {
    const { user } = await createTestUser();
    const [phone, tablet] = [await login(user.id), await login(user.id)];
    const [phoneSocket, tabletSocket] = [await connect(phone.token), await connect(tablet.token)];
    const end = closed(phoneSocket);
    await signOut(phone.refresh_token);
    expect(await end).toBe('io server disconnect');
    expect(tabletSocket.connected).toBe(true);
  });

  test('close when the account is deleted', async () => {
    const { user, token } = await createTestUser();
    const end = closed(await connect(token));
    expect((await deleteAccount(user.id, token)).status).toBe(200);
    expect(await end).toBe('io server disconnect');
  });

  test('close at the next check after an account is deactivated', async () => {
    const { user, token } = await createTestUser();
    const { token: otherToken } = await createTestUser();
    const [socket, other] = [await connect(token), await connect(otherToken)];
    const end = closed(socket);
    await query('UPDATE users SET deleted_at = now() WHERE id = $1', [user.id]);
    closeEndedConnections();
    expect(await end).toBe('io server disconnect');
    expect(other.connected).toBe(true);
  });

  test('are refused once the login has ended', async () => {
    const { user } = await createTestUser();
    const session = await login(user.id);
    await endSession(session.id);
    await expect(connect(session.token)).rejects.toThrow('Invalid token');
  });
});

describe('push tokens', () => {
  test('stop receiving when the login that added them ends', async () => {
    const { user } = await createTestUser();
    const [first, second] = [await login(user.id), await login(user.id)];
    await addPushToken(first.token, `${user.id}-first`);
    await addPushToken(second.token, `${user.id}-second`);
    await endSession(first.id);
    expect(await getTokensForUsers([user.id])).toEqual([`${user.id}-second`]);
    expect(await getTokensByUser([user.id])).toEqual([{ userId: user.id, tokens: [`${user.id}-second`] }]);
    await signOut(second.refresh_token);
    expect((await query('SELECT token FROM device_tokens WHERE user_id = $1', [user.id])).rows)
      .toEqual([{ token: `${user.id}-first` }]);
  });

  test('can still be removed after signing out, but nothing else works', async () => {
    const { user } = await createTestUser();
    const session = await login(user.id);
    // Registered before logins were recorded, so ending the login keeps it.
    await query("INSERT INTO device_tokens (user_id, token, platform) VALUES ($1, $2, 'ios')", [user.id, `${user.id}-old`]);
    await signOut(session.refresh_token);
    await request(app).post('/v1/devices/token').auth(session.token, { type: 'bearer' })
      .send({ token: 'new', platform: 'ios' }).expect(401);
    await removePushToken(session.token, `${user.id}-old`).expect(200);
    expect(await getTokensForUsers([user.id])).toEqual([]);
  });

  test('do not receive anything for a deactivated account', async () => {
    const { user: author } = await createTestUser();
    const { user: friend, token } = await createTestUser();
    await createMutualFollow(author.id, friend.id);
    await addPushToken(token, `${friend.id}-phone`);
    const { rows: [post] } = await query(
      "INSERT INTO posts (user_id, caption) VALUES ($1, 'Hello') RETURNING id", [author.id]);
    expect(await getNewPostRecipientIds(author.id, post.id)).toEqual([friend.id]);
    await query('UPDATE users SET deleted_at = now() WHERE id = $1', [friend.id]);
    expect(await getNewPostRecipientIds(author.id, post.id)).toEqual([]);
    expect(await getTokensForUsers([friend.id])).toEqual([]);
  });
});

describe('signing out other devices', () => {
  const endOthers = (token: string, refresh_token?: string) => request(app).post('/v1/auth/sessions/end-others')
    .auth(token, { type: 'bearer' }).send({ refresh_token });

  test('ends every other login and keeps this one', async () => {
    const { user } = await createTestUser();
    const [here, there] = [await login(user.id), await login(user.id)];
    const { user: stranger } = await createTestUser();
    const theirs = await login(stranger.id);
    await addPushToken(here.token, `${user.id}-here`);
    await addPushToken(there.token, `${user.id}-there`);
    const [hereSocket, end] = [await connect(here.token), closed(await connect(there.token))];

    expect((await endOthers(here.token, here.refresh_token).expect(200)).body).toEqual({ ended: 1 });
    await me(here.token).expect(200);
    await me(there.token).expect(401);
    await me(theirs.token).expect(200);
    expect(await end).toBe('io server disconnect');
    expect(hereSocket.connected).toBe(true);
    expect((await query('SELECT token FROM device_tokens WHERE user_id = $1', [user.id])).rows)
      .toEqual([{ token: `${user.id}-here` }]);
  });

  test('needs this device’s own login', async () => {
    const { user } = await createTestUser();
    const { user: other } = await createTestUser();
    const [mine, second, theirs] = [await login(user.id), await login(user.id), await login(other.id)];
    for (const credential of [undefined, 'made-up', theirs.refresh_token]) {
      expect((await endOthers(mine.token, credential)).status).toBeGreaterThanOrEqual(400);
    }
    await me(second.token).expect(200);
  });
});
