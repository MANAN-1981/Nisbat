const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const {handler, peer, message} = require('./function-harness');

test('only authenticated, paired senders can request a private metadata-only wakeup', async () => {
  let paired = true;
  const {sent, register, wake, post, records} = handler({
    allowed: key => paired && key === 'v2_access/'+peer('bob')+'/contacts/'+peer('alice'),
  });
  const body = {recipientPeerId:peer('bob'),messageId:message(1)};
  assert.equal((await post('alice',body,'GET')).status,405);
  assert.equal((await post('',body)).status,401);
  assert.equal((await post('invalid',body)).status,401);
  assert.equal((await post('legacy',body)).status,403);
  assert.equal((await post('bob',body)).status,400);
  for (const invalid of [
    {...body,recipientPeerId:'bad/path'}, {...body,messageId:[]},
    {...body,preview:'private'}, {...body,senderPeerId:peer('alice')},
    {...body,day:'2026-01-01'}, {token:'bad value'}, {token:'x'.repeat(4097)},
    {token:'bad',recipientPeerId:peer('bob')}, {token:'bad',quota:{}},
  ]) assert.equal((await post('alice',invalid)).status,400);
  await wake('bob',1); // No token.
  assert.equal((await register('bob')).status,204);
  await wake('bob',1,'mallory');
  assert.equal(records.size,1);
  const text = 'msg_1700000000000_'+message(1);
  await post('alice',{...body,messageId:text});
  await wake('bob',1);
  paired = false;
  await wake('bob',2);
  assert.equal(sent.length,2);
  for (const [i,messageId] of [text,message(1)].entries()) {
    assert.deepEqual({...sent[i].data}, {type:'direct_message', senderId:peer('alice'),
      recipientPeerId:peer('bob'),messageId,day:'2026-07-01'});
    assert.equal(sent[i].notification,undefined);
    assert.equal(sent[i].android.ttl,300000);
  }
});

test('a local display can claim only the authenticated recipient and cannot register a token', async () => {
  const {post, records, sent} = handler();
  const direct = {senderPeerId:peer('alice'),messageId:message(1)};
  assert.equal((await post('',direct)).status,401);
  assert.equal((await post('legacy',direct)).status,403);
  for (const payload of [
    {...direct,recipientPeerId:peer('carol')}, {...direct,token:'synthetic'},
    {...direct,day:'2030-01-01'}, {...direct,quota:{}}, {...direct,preview:'private'},
    {...direct,senderPeerId:peer('bob')}, {...direct,senderPeerId:'bad/path'},
    {...direct,messageId:[]}, {...direct,messageId:'invalid'},
  ]) {
    const {status,headers} = await post('bob',payload);
    assert.equal(status,400);
    assert.equal(headers['X-Nisbat-Alert-Day'],undefined);
  }
  assert.equal(records.size,0);
  assert.equal(sent.length,0);
});

test('direct displays and FCM share 50 slots, including a first claim without a token', async () => {
  let reads = 0;
  const {claim, wake, register, records, sent} = handler({allowed: () => ++reads});
  const header = 'X-Nisbat-Alert-Day';
  const day = '2026-07-01';
  const first = await claim('bob',1);
  assert.equal(first.status,204);
  assert.equal(first.headers[header],day);
  assert.equal(records.get('wakeup/'+peer('bob')).token,undefined);
  assert.equal((await claim('bob',1)).headers[header],undefined);
  assert.equal((await register('bob')).headers[header],undefined);
  await wake('bob',1);
  assert.equal(sent.length,0);
  assert.equal(reads,0);
  for (let i=2; i<=50; i++) {
    const response = i%2 ? await claim('bob',i,'carol') : await wake('bob',i);
    assert.equal(response.status,204);
    assert.equal(response.headers[header],i%2 ? day : undefined);
  }
  assert.equal((await claim('bob',51)).headers[header],undefined);
  await wake('bob',52);
  assert.equal(sent.length,25);
  assert.equal(reads,25);
  assert.equal(records.get('wakeup/'+peer('bob')).quota.ids.length,50);
  assert.equal((await claim('carol',51)).headers[header],day);
});

test('push and direct duplicates stay silent on either side of the first new UTC-day claim', async () => {
  const {sent,register,claim,wake,time,records} = handler();
  const header = 'X-Nisbat-Alert-Day';
  const path = 'wakeup/'+peer('bob');
  time.now = Date.parse('2026-12-31T23:59:59Z');
  await register('bob');
  await wake('bob',1);
  assert.equal((await claim('bob',2)).headers[header],'2026-12-31');
  time.now += 1000;
  for (let i=0; i<2; i++) {
    assert.equal((await claim('bob',1)).headers[header],undefined);
    await wake('bob',2);
    assert.equal(sent.length,1);
    if (i === 0) {
      assert.equal(records.get(path).quota.day,'2026-12-31');
      assert.equal((await claim('bob',3)).headers[header],'2027-01-01');
    }
  }
  assert.equal(records.get(path).quota.yesterday.length,2);
  for (let i=4; i<=52; i++) await wake('bob',i);
  assert.equal(sent.length,50);
  assert.equal(records.get(path).quota.ids.length,50);
  assert.equal((await claim('bob',53)).headers[header],undefined);
});

test('50 per recipient across senders, duplicates and token rotation, reset at midnight UTC', async () => {
  let reads = 0;
  const {sent, register, wake, time} = handler({allowed: () => ++reads});
  time.now = Date.parse('2026-07-01T23:59:59Z');
  await register('bob');
  await Promise.all(Array.from({length:10}, () => wake('bob',1)));
  await wake('bob',1,'carol'); // Same ID, a different sender.
  assert.equal(sent.length,2);
  for (let i=2; i<=48; i++) assert.equal((await wake('bob',i)).status,204);
  assert.equal(sent.length,49);
  await register('bob','new-token');
  const accepted = await wake('bob',49);
  assert.equal(accepted.status,204);
  assert.equal(sent[49].token,'new-token');
  assert.equal(sent[49].android.ttl,1000);
  await register('bob','third-token');
  const before = reads;
  assert.deepEqual(await wake('bob',50,'carol'),accepted);
  assert.equal(reads,before);
  assert.equal(sent.length,50);
  await register('carol','other-token');
  await wake('carol',50);
  assert.equal(sent[50].token,'other-token');
  time.now += 1000;
  await wake('bob',51);
  assert.equal(sent[51].data.day,'2026-07-02');
  time.now -= 1000;
  await wake('bob',52);
  assert.equal(sent.length,52);
});

test('reservation uses the registration current after the grant check, including removal', async () => {
  const path = 'wakeup/'+peer('bob');
  let replacement = 'new';
  const {sent, register, wake, records} = handler({allowed: async () => {
    if (replacement) await register('bob',replacement);
    else records.get(path).token = null;
    return true;
  }});
  await register('bob','old');
  await wake('bob',1);
  assert.equal(sent[0].token,'new');
  replacement = null;
  await wake('bob',2);
  assert.equal(sent.length,1);
  assert.equal(records.get(path).quota.ids.length,1);
});

test('FCM failure keeps the reservation, invalid tokens never clear newer registrations', async () => {
  let calls = 0;
  const {register, wake, records} = handler({send:async () => {
    calls++;
    if (calls === 2) await register('bob','new');
    const code = calls === 1 ? 'messaging/server-unavailable' : 'messaging/registration-token-not-registered';
    throw Object.assign(Error('synthetic'), {code});
  }});
  const path = 'wakeup/'+peer('bob');
  await register('bob');
  await wake('bob',1);
  await wake('bob',1);
  assert.equal(calls,1);
  await wake('bob',2);
  assert.equal(records.get(path).token,'new');
  await wake('bob',3);
  assert.equal(records.get(path).token,null);
  assert.equal(records.get(path).quota.ids.length,3);
});

test('a failed quota transaction prevents FCM, without retrying the message', async () => {
  const {sent,wake} = handler({database:{ref:()=>({
    get:async()=>({val:()=> ({token:'device'})}),
    transaction:async()=>{throw Error('unavailable');},
  })}});
  assert.equal((await wake('bob',1)).status,503);
  assert.equal(sent.length,0);
});

test('1,000 recipients accept 50,000 daily alerts and each rejects number 51', async () => {
  const days = process.env.NISBAT_FULL_MONTH === '1' ? 30 : 1;
  const counts = new Map();
  let reads = 0;
  const {register,wake,time} = handler({
    allowed: () => ++reads,
    send: async ({token}) => counts.set(token,(counts.get(token)||0)+1),
  });
  const users = Array.from({length:1000},(_,i) => 'user'+i);
  for (const uid of users) await register(uid,uid);
  for (let day=1; day<=days; day++) {
    for (const uid of users) {
      for (let n=1; n<=51; n++) await wake(uid,day*100+n,'sender'+(n%4));
      assert.equal(counts.get(uid),day*50);
    }
    assert.equal(reads,day*50000);
    time.now += 86400000;
  }
  assert.equal(counts.size,1000);
});

test('only a current signed project-bound proof can mint the peer UID once', async () => {
  const {api,tokens,time} = handler();
  const {privateKey,publicKey} = crypto.generateKeyPairSync('ed25519');
  const bytes = Buffer.from(publicKey.export({format:'jwk'}).x,'base64url');
  const uid = crypto.createHash('sha256').update(bytes).digest('hex');
  const now = time.now;
  function login(project,issuedAt) {
    const proof = Buffer.from('nisbat-login-v1/'+project+'/'+issuedAt);
    const body = {issuedAt,publicKey:bytes.toString('base64'),
      signature:crypto.sign(null,proof,privateKey).toString('base64')};
    return api.peerLogin({method:'POST',body},{
      set(){}, sendStatus:status=>status, json:value=>value.token
    });
  }
  assert.equal(await login('other',now),403);
  assert.equal(await login('demo-nisbat',now-120000),400);
  assert.equal(await login('demo-nisbat',now),'synthetic');
  assert.equal(await login('demo-nisbat',now),409);
  assert.deepEqual(tokens,[{uid,nisbat:true}]);
});
