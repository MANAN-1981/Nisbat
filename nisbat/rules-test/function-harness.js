const crypto = require('node:crypto');
const {readFileSync} = require('node:fs');
const code = readFileSync(require.resolve('../functions/index.js'), 'utf8');
const peer = uid => crypto.createHash('sha256').update(uid).digest('hex');
const message = i => '12345678-1234-4567-8123-' + String(i).padStart(12, '0');

function handler({send, database, allowed = () => true} = {}) {
  const sent = [], tokens = [], clocks = new Map(), records = new Map();
  const time = {now: Date.parse('2026-07-01T12:00:00Z')};
  class Clock extends Date {
    constructor(...args) { super(...(args.length ? args : [time.now])); }
    static now() { return time.now; }
  }
  const db = {
    doc: key => ({get: async () => ({exists: await allowed(key)})}),
    collection: name => ({doc: id => ({key: name+'/'+id})}),
    runTransaction: async fn => fn({
      get: async ref => ({data: () => clocks.get(ref.key)}),
      set: (ref,data) => clocks.set(ref.key,data),
    })
  };
  function ref(path) {
    const [root, peer, field] = path.split('/');
    const key = root + '/' + peer;
    const read = () => (field ? records.get(key)?.[field] : records.get(key)) ?? null;
    const write = value => records.set(key, field ? {...records.get(key), [field]:value} : value);
    return {
      child: key => ref(path + '/' + key),
      set: async value => write(value),
      get: async () => ({val: read}),
      transaction: async update => {
        const prior = read();
        const value = update(prior);
        if (value !== undefined) write(value);
        return {committed: value !== undefined,
          snapshot: {val: () => value === undefined ? prior : value}};
      },
    };
  }
  const mocks = {
    'firebase-functions/v2/https': {onRequest: (_,fn)=>fn},
    'firebase-functions': {logger: {warn() {}}},
    'node:crypto': crypto,
    'firebase-admin': {
      initializeApp() {},
      firestore: () => db,
      database: () => database || {ref},
      auth: () => ({
        verifyIdToken: async uid => {
          if (uid === 'invalid') throw Error('expired');
          return {uid, firebase:{sign_in_provider: uid === 'legacy' ? 'custom' : 'anonymous'}};
        },
        createCustomToken: async (uid, claims) => {
          tokens.push({uid, nisbat:claims.nisbat});
          return 'synthetic';
        }
      }),
      messaging: () => ({send: send || (async msg => sent.push(msg))})
    }
  };
  const api = {};
  require('node:vm').runInNewContext(code, {exports:api, require:id=>mocks[id],
    Date:Clock, Buffer, process:{env:{GCLOUD_PROJECT:'demo-nisbat'}}});
  async function post(uid, body, method = 'POST') {
    const headers = {};
    const status = await api.wakeup({method, body,
      get: name => name === 'Authorization' && uid ? 'Bearer '+uid : undefined
    }, {set: (key, value) => {headers[key] = value;}, sendStatus: n => n});
    return {status, headers};
  }
  const register = (uid, token = 'device') => post(uid, {token});
  const wake = (recipient, i, sender = 'alice') => post(sender, {
    recipientPeerId:peer(recipient), messageId:message(i)
  });
  const claim = (recipient, i, sender = 'alice') => post(recipient, {
    senderPeerId:peer(sender), messageId:message(i)
  });
  return {api, sent, tokens, time, records, post, register, wake, claim};
}

module.exports = {handler, peer, message};
