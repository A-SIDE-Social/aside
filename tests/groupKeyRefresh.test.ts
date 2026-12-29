import crypto from 'crypto';
import request from 'supertest';
import { app, createTestUser, pool, query, setupTestServer } from './helpers';

setupTestServer();

type Person = Awaited<ReturnType<typeof createTestUser>>;
const refresh = (person: Person, owner = person.user.id) =>
  request(app).post('/v1/devices/keys/group-refresh').auth(person.token, { type: 'bearer' }).send({ owner_user_id: owner });
const send = (person: Person, id: string, body: object) =>
  request(app).post(`/v1/conversations/${id}/messages`).auth(person.token, { type: 'bearer' })
    .send({ ciphertext: crypto.randomBytes(64).toString('base64'), ...body });
const groupMessage = (person: Person, id: string, epoch: number) =>
  send(person, id, { envelope_type: 'signal_group', conversation_epoch: epoch });
const epochOf = async (id: string) => (await query('SELECT epoch FROM conversations WHERE id = $1', [id])).rows[0].epoch;

async function chat(people: Person[], { type = 'group', encrypted = true } = {}): Promise<string> {
  const ids = people.map(person => person.user.id);
  const { rows: [{ id }] } = await query(
    `INSERT INTO conversations (conversation_type, name, created_by, is_e2ee, user_a_id, user_b_id)
     VALUES ($1, $2, $3, $4, LEAST($5::uuid, $6::uuid), GREATEST($5::uuid, $6::uuid)) RETURNING id`,
    [type, type === 'group' ? 'Friends' : null, ids[0], encrypted, ...(type === 'direct' ? ids : [null, null])]);
  await query('INSERT INTO conversation_members (conversation_id, user_id) SELECT $1, unnest($2::uuid[])', [id, ids]);
  return id;
}

let alice: Person, bob: Person, cara: Person;
beforeAll(async () => { [alice, bob, cara] = [await createTestUser(), await createTestUser(), await createTestUser()]; });

test('only this person’s encrypted groups change', async () => {
  const mine = [await chat([alice, bob]), await chat([bob, alice, cara])];
  const others = [await chat([bob, cara]), await chat([alice, cara], { encrypted: false }), await chat([alice, bob], { type: 'direct' })];
  const res = await refresh(alice).expect(200);
  expect(res.headers['cache-control']).toBe('private, no-store');
  expect(Math.abs(Date.parse(res.body.refreshed_at) - Date.now())).toBeLessThan(10_000);
  for (const id of mine) expect(await epochOf(id)).toBe(1);
  for (const id of others) expect(await epochOf(id)).toBe(0);
  await refresh(alice, bob.user.id).expect(403);
  await request(app).post('/v1/devices/keys/group-refresh').send({ owner_user_id: alice.user.id }).expect(401);
});

test('a message made with the old key is refused, and new ones are dated after the refresh', async () => {
  const id = await chat([alice, bob]);
  const before = (await groupMessage(bob, id, 0).expect(201)).body;
  const { refreshed_at } = (await refresh(alice).expect(200)).body;
  await groupMessage(bob, id, 0).expect(409);
  const after = (await groupMessage(bob, id, 1).expect(201)).body;
  const time = (body: any) => Date.parse((body.message ?? body).created_at);
  expect(time(before)).toBeLessThanOrEqual(Date.parse(refreshed_at));
  expect(time(after)).toBeGreaterThanOrEqual(Date.parse(refreshed_at));
});

test('a message already being sent when the refresh happens is refused', async () => {
  const id = await chat([alice, bob]);
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    await client.query('UPDATE conversations SET epoch = epoch + 1 WHERE id = $1', [id]);
    // Passes the first check, since the change isn't committed, then waits to save.
    const sending = groupMessage(bob, id, 0).then(res => res.status);
    for (let i = 0; i < 100; i++) {
      const { rows } = await query("SELECT 1 FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%INSERT INTO messages%'");
      if (rows.length) break;
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    await client.query('COMMIT');
    expect(await sending).toBe(409);
  } finally { client.release(); }
  expect((await query('SELECT 1 FROM messages WHERE conversation_id = $1', [id])).rows).toHaveLength(0);
});

test('people who share groups can refresh at the same time', async () => {
  const ids: string[] = [];
  for (let i = 0; i < 12; i++) ids.push(await chat(i % 2 ? [alice, bob, cara] : [cara, bob, alice]));
  for (let i = 0; i < 5; i++) {
    const all = await Promise.all([alice, bob, cara].map(person => refresh(person)));
    expect(all.map(res => res.status)).toEqual([200, 200, 200]);
  }
  for (const id of ids) expect(await epochOf(id)).toBe(15);
});
