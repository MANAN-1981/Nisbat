const {test, after} = require('node:test');
const assert = require('node:assert/strict');
const admin = require('../functions/node_modules/firebase-admin');
const {handler, peer} = require('./function-harness');

const host = process.env.FIREBASE_DATABASE_EMULATOR_HOST;
assert.match(host || '', /^127\.0\.0\.1:\d+$/, 'Run with run-database.ps1');
const apps = Array.from({length: 4}, (_, i) => admin.initializeApp({
  projectId: 'demo-nisbat', databaseURL: 'https://demo-nisbat.firebaseio.com',
}, 'instance-' + i));
after(() => Promise.all(apps.map(app => app.delete())));

test('clients cannot read tokens or replace counters', async () => {
  const url = 'http://' + host + '/wakeup/' + peer('bob') + '.json?ns=demo-nisbat';
  for (const method of ['GET','PUT','DELETE']) {
    const response = await fetch(url,{method, body: method === 'PUT' ? '{"quota":0}' : undefined});
    assert.equal(response.status,401);
  }
});

test('a separate instance can replace or remove a token during the grant lookup', async () => {
  const route = apps[1].database().ref('wakeup/'+peer('rotating'));
  let replacement = 'current';
  const sender = handler({database:apps[0].database(), allowed:async () => {
    await route.child('token').set(replacement);
    return true;
  }});
  await sender.register('rotating','old');
  await sender.wake('rotating',1);
  assert.equal(sender.sent[0].token,'current');
  replacement = null;
  await sender.wake('rotating',2);
  assert.equal(sender.sent.length,1);
  assert.equal((await route.child('quota').get()).val().ids.length,1);
  // A token-only route can disappear completely while the sender checks access.
  const missing = handler({database:apps[0].database(), allowed:async () => {
    await apps[1].database().ref('wakeup/'+peer('removed')+'/token').set(null);
    return true;
  }});
  await missing.register('removed');
  assert.equal((await missing.wake('removed',1)).status,204);
  assert.equal(missing.sent.length,0);
});

test('direct and FCM workers compete atomically for the same message and the last slots', {timeout:30000}, async () => {
  const workers = apps.map(app => handler({database:app.database()}));
  const sent = () => workers.reduce((n,w) => n+w.sent.length,0);
  const countClaims = responses => responses.filter(r => r.headers['X-Nisbat-Alert-Day']).length;
  const [first] = workers;
  const route = apps[0].database().ref('wakeup/'+peer('mixed'));
  assert.equal((await first.claim('mixed',0)).headers['X-Nisbat-Alert-Day'],'2026-07-01');
  await first.register('mixed');
  const same = await Promise.all(workers.map((w,i) => i%2 ? w.claim('mixed',1) : w.wake('mixed',1)));
  assert.equal(sent()+countClaims(same),1);
  for (let i=2; i<45; i++) await first.claim('mixed',i);
  assert.equal((await route.child('quota').get()).val().ids.length,45);
  const before = sent();
  const final = await Promise.all(Array.from({length:16},(_,i) => {
    const w = workers[i%workers.length];
    return i%2 ? w.claim('mixed',45+i) : w.wake('mixed',45+i);
  }));
  for (const response of [...same,...final]) assert.equal(response.status,204);
  assert.equal(sent()-before+countClaims(final),5);
  const state = (await route.get()).val();
  assert.equal(state.token,'device');
  assert.equal(state.quota.ids.length,50);
  assert.equal(new Set(state.quota.ids).size,50);
});

test('independent instances race for the last five slots and rotate a token', {timeout:30000}, async () => {
  const workers = apps.map(app => handler({database:app.database()}));
  const [first] = workers;
  const count = () => workers.reduce((n,w) => n + w.sent.length,0);
  await first.register('bob');
  await Promise.all(workers.map(w => w.wake('bob',0)));
  assert.equal(count(),1);
  for (let i=1; i<45; i++) await first.wake('bob',i);
  assert.equal(count(),45);
  await Promise.all([
    first.register('bob','replacement'),
    ...Array.from({length:20},(_,i) => workers[i%4].wake('bob',45+i,'user'+i)),
  ]);
  assert.equal(count(),50);
  const route = apps[0].database().ref('wakeup/'+peer('bob'));
  const state = (await route.get()).val();
  assert.equal(state.token,'replacement');
  assert.equal(state.quota.ids.length,50);
  assert.equal(new Set(state.quota.ids).size,50);
  await first.wake('bob',70);
  assert.equal(count(),50);
  first.time.now += 86400000;
  await first.wake('bob',71);
  assert.equal(count(),51);
  assert.equal(first.sent.at(-1).token,'replacement');
  assert.equal((await route.child('quota').get()).val().ids.length,1);
});
