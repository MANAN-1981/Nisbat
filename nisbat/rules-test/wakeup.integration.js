// firebase emulators:exec --only "auth,firestore,database" --project demo-nisbat "node --test rules-test/wakeup.integration.js"
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {once} = require('node:events');
const {createHash, randomUUID} = require('node:crypto');
const {initializeApp, deleteApp} = require('firebase/app');
const {connectAuthEmulator, getAuth, signInAnonymously} = require('firebase/auth');
const {connectFirestoreEmulator, getFirestore, serverTimestamp, doc, setDoc,
  getDocFromServer, deleteDoc, terminate} = require('firebase/firestore');
const express = require('../functions/node_modules/express');

test('authenticated wakeups share a quota and leave message delivery independent', {timeout: 90000}, async t => {
  const projectId = 'demo-nisbat';
  const {FIREBASE_AUTH_EMULATOR_HOST: authHost, FIRESTORE_EMULATOR_HOST: fireHost,
    FIREBASE_DATABASE_EMULATOR_HOST: rtHost} = process.env;
  assert.equal(process.env.GCLOUD_PROJECT, projectId);
  for (const host of [authHost, fireHost, rtHost]) assert.match(host || '', /^127\.0\.0\.1:\d+$/);
  process.env.FIREBASE_CONFIG = JSON.stringify({
    projectId, databaseURL: 'https://demo-nisbat-default-rtdb.firebaseio.com',
  });
  const {wakeup} = require('../functions/index');
  const admin = require('../functions/node_modules/firebase-admin');
  t.after(() => admin.app().delete());
  const sent = [];
  t.mock.method(admin.messaging(), 'send', async message => {
    sent.push(message);
    return 'simulated';
  });
  const app = express();
  app.use(express.json());
  app.post('/wakeup', wakeup);
  const server = app.listen(0, '127.0.0.1');
  t.after(() => { server.close(); server.closeAllConnections(); });
  await once(server, 'listening');
  const url = 'http://127.0.0.1:' + server.address().port + '/wakeup';
  assert.equal((await fetch(url, {method:'POST'})).status, 401);

  async function client(name) {
    const instance = initializeApp({projectId, apiKey:projectId}, name);
    const auth = getAuth(instance);
    connectAuthEmulator(auth, 'http://' + authHost, {disableWarnings:true});
    const db = getFirestore(instance);
    connectFirestoreEmulator(db, '127.0.0.1', Number(fireHost.split(':')[1]));
    t.after(async () => { await terminate(db); await deleteApp(instance); });
    const {user} = await signInAnonymously(auth);
    const id = createHash('sha256').update(user.uid).digest('hex');
    const token = await user.getIdToken();
    async function post(data) {
      const response = await fetch(url, {
        method:'POST', body:JSON.stringify(data), signal:AbortSignal.timeout(15000),
        headers:{Authorization:'Bearer ' + token, 'Content-Type':'application/json'},
      });
      assert.equal(response.status, 204);
      return response.headers.get('X-Nisbat-Alert-Day');
    }
    return {
      id, db, post,
      grant: other => doc(db, 'v2_access', id, 'contacts', other.id),
      wake: (other, messageId = randomUUID()) => post({recipientPeerId:other.id, messageId}),
    };
  }

  const [a, b, c] = await Promise.all(['alice', 'bob', 'carol'].map(client));
  await b.post({token:'first'});
  await c.post({token:'other'});
  await a.wake(b);
  assert.equal(sent.length, 0);
  await setDoc(b.grant(a), {});
  await setDoc(b.grant(c), {});
  await setDoc(c.grant(a), {});
  const first = randomUUID();
  await a.wake(b, first);
  await a.wake(b, first);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].data.senderId, a.id);
  assert.equal(sent[0].data.recipientPeerId, b.id);
  for (let i = 1; i < 48; i++) await (i % 2 ? a : c).wake(b);
  await b.post({token:'replacement'});
  const burst = await Promise.allSettled(Array.from({length:8}, (_, i) => (i % 2 ? a : c).wake(b)));
  for (const result of burst) if (result.status === 'rejected') throw result.reason;
  assert.equal(sent.length, 50);
  assert.equal(sent.filter(message => message.token === 'replacement').length, 2);

  const msgId = randomUUID();
  await a.wake(b, msgId);
  assert.equal(sent.length, 50);
  const path = 'v2_relay_messages/' + b.id + '/inbox/msg_' + a.id + '_' + msgId;
  await setDoc(doc(a.db, path), {type:'text', fromPeerId:a.id, msgId, payload:'opaque',
    seq:51, sentAt:Date.now(), createdAt:serverTimestamp()});
  assert.equal((await getDocFromServer(doc(b.db, path))).get('msgId'), msgId);
  const receipt = 'v2_relay_messages/' + a.id + '/inbox/ack_' + b.id + '_' + msgId;
  await setDoc(doc(b.db, receipt), {type:'ack', fromPeerId:b.id, msgId, createdAt:serverTimestamp()});
  assert.equal((await getDocFromServer(doc(a.db, receipt))).get('msgId'), msgId);
  await a.wake(c);
  assert.equal(sent.length, 51);
  assert.equal(sent.at(-1).token, 'other');
  await deleteDoc(c.grant(a));
  await a.wake(c);
  assert.equal(sent.length, 51);

  // Rotate after the real grant lookup but before the quota transaction starts.
  await setDoc(c.grant(a), {});
  const db = admin.firestore();
  const original = db.doc.bind(db);
  t.mock.method(db, 'doc', path => {
    const ref = original(path);
    const get = ref.get.bind(ref);
    ref.get = async () => {
      const grant = await get();
      await c.post({token:'latest'});
      return grant;
    };
    return ref;
  }, {times:1});
  await a.wake(c);
  assert.equal(sent.length, 52);
  assert.equal(sent.at(-1).token, 'latest');

  // A direct alert can reserve before token registration. Both delivery orders
  // must charge one slot per message and share the owner's daily allowance.
  const d = await client('dana');
  const direct = (messageId = randomUUID()) => d.post({senderPeerId:a.id, messageId});
  const directFirst = randomUUID();
  const day = await direct(directFirst);
  assert.match(day, /^\d{4}-\d{2}-\d{2}$/);
  assert.equal(sent.length, 52);
  await d.post({token:'dana'});
  await setDoc(d.grant(a), {});
  assert.equal(await a.wake(d, directFirst), null);
  assert.equal(sent.length, 52);
  const pushFirst = randomUUID();
  assert.equal(await a.wake(d, pushFirst), null);
  assert.equal(sent.length, 53);
  assert.equal(sent.at(-1).token, 'dana');
  assert.equal(sent.at(-1).data.day, day);
  assert.equal(await direct(pushFirst), null);
  for (let i = 2; i < 49; i++) assert.equal(await direct(), day);
  assert.equal(sent.length, 53);
  await a.wake(d);
  assert.equal(sent.length, 54);
  assert.equal(await direct(), null);
  assert.equal(await a.wake(d), null);
  assert.equal(sent.length, 54);
});
