const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const {readFileSync} = require('node:fs');
const code = readFileSync(require.resolve('../functions/index.js'), 'utf8');

function handler(send) {
  const sent = [], clocks = new Map(), tokens = [];
  const device = 'device_tokens/'+'b'.repeat(64);
  clocks.set(device, {token:'device'});
  const db = {
    collection: name => ({doc: id => ({
      key: name+'/'+id,
      get: async () => ({data: () => clocks.get(name+'/'+id)})
    })}),
    runTransaction: async fn => fn({
      get: async ref => ({data: () => clocks.get(ref.key)}),
      set: (ref,data) => clocks.set(ref.key,data),
      delete: ref => clocks.delete(ref.key),
    })
  };
  const mocks = {
    'firebase-functions/v2/firestore': {onDocumentCreated: (_,fn)=>fn},
    'firebase-functions/v2/https': {onRequest: (_,fn)=>fn},
    'firebase-functions': {logger: {info() {}, warn() {}, error(e) {throw Error(e)}}},
    'node:crypto': crypto,
    'firebase-admin': {
      initializeApp() {},
      firestore: () => db,
      auth: () => ({createCustomToken: async (uid, claims) => {
        tokens.push({uid, nisbat:claims.nisbat});
        return 'synthetic';
      }}),
      messaging: () => ({send: send || (async msg => sent.push(msg))})
    }
  };
  const api = {};
  require('node:vm').runInNewContext(code, {exports:api, require:id=>mocks[id],
    Buffer, process:{env:{GCLOUD_PROJECT:'demo-nisbat'}}});
  return {api, sent, tokens, clocks, device};
}

test('old and new wakeups send only metadata and preserve tap routing', async () => {
  const {api, sent} = handler();
  let removed = 0;
  const senderPeerId = 'a'.repeat(64);
  const marker = 'LOCAL_ONLY_762';
  const media = '12345678-1234-4567-8123-000000000001';
  const text = 'msg_1700000000000_'+media;
  const send = (id, messageId, extra={}) => api.sendWakeupPush({data:{
    createTime:{toMillis:Date.now},
    data:()=>({senderPeerId,recipientPeerId:id.repeat(64),messageId,...extra}),
    ref:{delete:async()=>{removed++}}
  }});
  await send('a',text);
  await send('c',text);
  await send('b','');
  assert.equal(sent.length,0);
  await send('b',text,{preview:marker,notificationText:marker,senderName:marker});
  await send('b',media);
  assert.equal(removed,5);
  assert.equal(sent.length,2);
  assert.ok(!JSON.stringify(sent).includes(marker));
  for (const [i,messageId] of [text,media].entries()) {
    assert.deepEqual({...sent[i].data}, {type:'direct_message', senderId:senderPeerId,
      recipientPeerId:'b'.repeat(64),messageId});
  }
});

test('push expiry, transient retry and token invalidation preserve a newer registration', async () => {
  let removed = 0, rotate = false, code = 'messaging/server-unavailable';
  const {api, clocks, device} = handler(async () => {
    if (rotate) clocks.set(device, {token:'new'});
    throw Object.assign(Error('synthetic'), {code});
  });
  const wake = (created = Date.now()) => api.sendWakeupPush({data:{
    createTime:{toMillis:()=>created},
    data:()=>({senderPeerId:'a'.repeat(64),recipientPeerId:'b'.repeat(64),
      messageId:'12345678-1234-4567-8123-000000000001'}),
    ref:{delete:async()=>{removed++}}
  }});
  await assert.rejects(wake(), /Temporary wakeup failure/);
  assert.equal(removed,0);
  await wake(0);
  assert.equal(removed,1);
  code = 'messaging/registration-token-not-registered';
  rotate = true;
  await wake();
  assert.equal(clocks.get(device).token,'new');
  rotate = false;
  await wake();
  assert.equal(clocks.has(device),false);
  assert.equal(removed,3);
});

test('only a current signed project-bound proof can mint the peer UID once', async () => {
  const {api,tokens} = handler();
  const {privateKey,publicKey} = crypto.generateKeyPairSync('ed25519');
  const bytes = Buffer.from(publicKey.export({format:'jwk'}).x,'base64url');
  const uid = crypto.createHash('sha256').update(bytes).digest('hex');
  const now = Date.now();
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
