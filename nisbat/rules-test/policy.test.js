const {before, after, test} = require('node:test');
const {initializeTestEnvironment, assertFails: deny, assertSucceeds: allow} = require('@firebase/rules-unit-testing');
const {doc, collection, setDoc, updateDoc, deleteDoc, getDoc, getDocs, query,
  where, writeBatch, serverTimestamp, setLogLevel, disableNetwork, enableNetwork,
  onSnapshot, orderBy, limit, limitToLast, startAfter, endBefore} = require('firebase/firestore');
const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const {createHash} = require('node:crypto');
const users = ['AliceTest','BobTest','CharlieTest'];
const [a,b,c] = users.map(uid => createHash('sha256').update(uid).digest('hex'));
const id = 'msg_1700000000000_00000000-0000-4000-8000-000000000001';
const code = '00000000-0000-4000-8000-000000000002';
const key = Buffer.alloc(32, 1).toString('base64');
const now = serverTimestamp;
let env, A, B, C, anon, unbound;
before(async () => {
  const port = Number(process.env.NISBAT_TEST_PORT);
  if (!Number.isInteger(port) || port < 1) throw Error('Run with run.ps1');
  setLogLevel('silent');
  env = await initializeTestEnvironment({projectId: 'demo-nisbat',
    firestore: {host: '127.0.0.1', port, rules: readFileSync('../firestore.rules', 'utf8')}});
  [A,B,C] = users.map(uid => env.authenticatedContext(uid,
    {firebase:{sign_in_provider:'anonymous',identities:{}}}).firestore());
  anon = env.unauthenticatedContext().firestore();
  unbound = env.authenticatedContext(users[0],{firebase:{sign_in_provider:'custom',identities:{}}}).firestore();
  await setDoc(doc(B,'v2_access',b,'contacts',a), {});
});
after(async () => env?.cleanup());

test('owner registration and rotation, server-only token lookup', async () => {
  const path = 'device_tokens/'+a;
  const data = {peerId:a, token:'synthetic', platform:'android', updatedAt: now()};
  await allow(setDoc(doc(A,path), data));
  await allow(setDoc(doc(A,path), {...data, token:'rotated'}));
  for (const actor of [anon, unbound, B, C]) {
    await deny(setDoc(doc(actor,path), data));
    await deny(getDoc(doc(actor,path)));
    await deny(deleteDoc(doc(actor,path)));
  }
  await deny(getDoc(doc(A,path)));
  await allow(deleteDoc(doc(A,path)));
});

test('presence requires an owner grant, revocation and no list', async () => {
  const path = 'v2_active_chat_presence/'+b;
  const data = {peerId:b, updatedAt:now(), clientUpdatedAtMs:1, x25519PublicKey:key};
  await deny(setDoc(doc(B,path), {...data,activeChatPeerId:a}));
  await allow(setDoc(doc(B,path),data));
  for (const displayName of ['', ' ', ' A', 'A ', '123', '#?!', 'abcdef', 'A\nB', 'A😀', null, 42]) {
    await deny(setDoc(doc(B,path), {...data,displayName}));
  }
  for (const displayName of ['安', 'حسن', '𐐀test', 'A\u0301lice', 'A-2 B']) {
    await allow(setDoc(doc(B,path), {...data,displayName}));
    assert.equal((await getDoc(doc(A,path))).data().displayName, displayName);
  }
  await deny(setDoc(doc(A,path), {...data,displayName:'Eve'}));
  const viewing = path+'/viewing/'+a;
  await allow(setDoc(doc(B,viewing),{updatedAt:now()}));
  await allow(getDoc(doc(A,viewing)));
  await allow(setDoc(doc(B,'v2_access',b,'contacts',c),{}));
  await deny(getDoc(doc(C,viewing)));
  await deny(getDocs(collection(C,path+'/viewing')));
  await allow(deleteDoc(doc(B,'v2_access',b,'contacts',c)));
  await allow(deleteDoc(doc(B,viewing)));
  await allow(getDoc(doc(A,path)));
  await deny(setDoc(doc(A,path),data));
  await deny(getDoc(doc(C,path)));
  await deny(getDocs(collection(A,'v2_active_chat_presence')));
  await allow(deleteDoc(doc(B,'v2_access',b,'contacts',a)));
  await deny(getDoc(doc(A,path)));
  await allow(setDoc(doc(B,'v2_access',b,'contacts',a),{}));
});

test('single-use QR grant is atomic', async () => {
  const invite = 'v2_access/'+a+'/invites/current';
  const grant = 'v2_access/'+a+'/contacts/';
  for (const actor of [anon,unbound,B,C]) {
    await deny(setDoc(doc(actor, invite), {code,createdAt:now()}));
  }
  await deny(setDoc(doc(A, invite), {code:'bad',createdAt:now()}));
  const replaced = '00000000-0000-4000-8000-000000000004';
  await allow(setDoc(doc(A, invite), {code:replaced,createdAt:now()}));
  await allow(setDoc(doc(A, invite), {code,createdAt:now()}));
  for (const actor of [anon,A,B,C]) await deny(getDoc(doc(actor, invite)));
  await deny(deleteDoc(doc(C, invite)));
  await deny(setDoc(doc(B,grant+b), {invite:code}));
  function join(db, uid, secret = code, reciprocal = true) {
    const batch = writeBatch(db);
    batch.set(doc(db, grant+uid), {invite:secret});
    batch.delete(doc(db, invite));
    if (reciprocal) batch.set(doc(db, 'v2_access',uid,'contacts',a), {});
    return batch.commit();
  }
  await deny(join(C,c,replaced));
  await deny(join(C,c,code,false));
  await deny(join(A,a));
  await allow(join(B,b));
  await deny(join(B,b));
  await deny(join(C,c));
  await allow(getDocs(collection(A,grant.slice(0,-1))));
  await deny(getDocs(collection(B,grant.slice(0,-1))));
});

test('expired invitations, login timestamps and unrelated collections stay private', async () => {
  const stale = '00000000-0000-4000-8000-000000000003';
  const path = 'v2_access/'+a+'/invites/current';
  await env.withSecurityRulesDisabled(async context => {
    await setDoc(doc(context.firestore(),path), {code:stale,createdAt:new Date(0)});
  });
  const batch = writeBatch(C);
  batch.set(doc(C, 'v2_access',a,'contacts',c), {invite:stale});
  batch.delete(doc(C,path));
  batch.set(doc(C,'v2_access',c,'contacts',a), {});
  await deny(batch.commit());
  for (const db of [anon, A, C]) {
    await deny(getDoc(doc(db,'login_clock',a)));
    await deny(setDoc(doc(db,'login_clock',a),{issuedAt:1}));
    await deny(getDoc(doc(db,'unrelated','unused')));
  }
});

test('the old queue cannot bypass the server notification cap', async () => {
  const path = 'fcm_wakeup_queue/new';
  const data = {senderPeerId:a,recipientPeerId:b,messageId:id,createdAt:now()};
  await deny(setDoc(doc(A,path), {...data,preview:'sample'}));
  await deny(setDoc(doc(A,path), {...data,notificationText:'sample'}));
  await deny(setDoc(doc(C,path), data));
  await deny(setDoc(doc(C,path), {...data,senderPeerId:c}));
  await deny(getDoc(doc(B,path)));
  await deny(setDoc(doc(A,path), data));
  await deny(setDoc(doc(B,'wakeup/'+b), {day:'2030-01-01',ids:[]}));
});

test('relay retries, owner-only history and receipt bound to original', async () => {
  const inbox = 'v2_relay_messages/'+b+'/inbox';
  const item = 'msg_'+a+'_'+id;
  const receipt = 'v2_relay_messages/'+a+'/inbox/ack_'+b+'_'+id;
  const msg = {fromPeerId:a,msgId:id,type:'text',payload:'opaque',seq:1,sentAt:1,createdAt:now()};
  const ack = {fromPeerId:b,msgId:id,type:'ack',createdAt:now()};
  await deny(setDoc(doc(B,receipt),ack));
  await deny(setDoc(doc(A,inbox,id),msg));
  await deny(setDoc(doc(A,inbox,item),{...msg,seq:-1}));
  await allow(setDoc(doc(A,inbox,item),msg));
  await allow(setDoc(doc(B,'v2_access',b,'contacts',c),{}));
  await deny(setDoc(doc(C,inbox,item),{...msg,fromPeerId:c}));
  await allow(setDoc(doc(C,inbox,'msg_'+c+'_'+id),{...msg,fromPeerId:c}));
  await allow(deleteDoc(doc(B,inbox,'msg_'+c+'_'+id)));
  await allow(deleteDoc(doc(B,'v2_access',b,'contacts',c)));
  await allow(setDoc(doc(A,inbox,item),{...msg,payload:'updated'}));
  await deny(setDoc(doc(C,inbox,item),msg));
  await allow(getDocs(collection(B,inbox)));
  for (const actor of [A,C,anon]) {
    await deny(getDocs(collection(actor,inbox)));
    await deny(getDoc(doc(actor,inbox,item)));
    await deny(deleteDoc(doc(actor,inbox,item)));
  }
  await deny(setDoc(doc(C,receipt),{...ack,fromPeerId:c}));
  await allow(setDoc(doc(B,receipt),ack));
  await allow(deleteDoc(doc(B,inbox,item)));
  await allow(getDoc(doc(A,receipt)));
  await allow(deleteDoc(doc(A,receipt)));
  await env.withSecurityRulesDisabled(async context => {
    await setDoc(doc(context.firestore(),inbox,id),msg);
  });
  await allow(setDoc(doc(B,receipt),ack));
  await allow(deleteDoc(doc(B,inbox,id)));
  await allow(deleteDoc(doc(A,receipt)));
});

test('offline inbox catches up once, then carries an encrypted read batch back', {timeout:15000}, async () => {
  const inbox = 'v2_relay_messages/'+b+'/inbox';
  const item = 'msg_'+a+'_'+id;
  const data = {fromPeerId:a,msgId:id,type:'text',payload:'ciphertext',seq:1,sentAt:1,createdAt:now()};
  await disableNetwork(B);
  let cancel;
  const received = new Promise((resolve, reject) => {
    cancel = onSnapshot(collection(B,inbox), {includeMetadataChanges:true}, {
      next: snapshot => { if (!snapshot.metadata.fromCache) resolve(snapshot.docs.map(d => d.id)); },
      error:reject
    });
  });
  try {
    try {
      await allow(setDoc(doc(A,inbox,item),data));
      await allow(setDoc(doc(A,inbox,item),data));
    } finally {
      await enableNetwork(B);
    }
    assert.deepEqual(await received, [item]);
  } finally {
    cancel();
  }
  const originalAck = 'v2_relay_messages/'+a+'/inbox/ack_'+b+'_'+id;
  await allow(setDoc(doc(B,originalAck), {fromPeerId:b,msgId:id,type:'ack',createdAt:now()}));
  await allow(deleteDoc(doc(B,inbox,item)));
  await allow(deleteDoc(doc(A,originalAck)));
  const batchId = '00000000-0000-4000-8000-000000000005';
  const batch = 'v2_relay_messages/'+a+'/inbox/msg_'+b+'_'+batchId;
  await allow(setDoc(doc(B,batch), {...data,fromPeerId:b,msgId:batchId,seq:0}));
  await deny(getDoc(doc(C,batch)));
  const ack = inbox+'/ack_'+a+'_'+batchId;
  await allow(setDoc(doc(A,ack), {fromPeerId:a,msgId:batchId,type:'ack',createdAt:now()}));
  await allow(deleteDoc(doc(A,batch)));
  await allow(deleteDoc(doc(B,ack)));
});

test('paged relay catch-up crosses timestamp ties even when the first page cannot be deleted', async () => {
  const inbox = 'v2_relay_messages/'+b+'/inbox';
  const items = collection(B,inbox);
  const order = orderBy('createdAt');
  const batch = writeBatch(A);
  for (let i=0; i<39; i++) {
    const msgId = '00000000-0000-4000-8000-'+String(i).padStart(12,'0');
    batch.set(doc(A,inbox,'msg_'+a+'_'+msgId),{fromPeerId:a,msgId,type:'text',
      payload:'opaque',seq:i,sentAt:1,createdAt:now()});
  }
  await allow(batch.commit());
  const live = (await allow(getDocs(query(items,order,limitToLast(16))))).docs;
  const gap = query(items,order,endBefore(live[0]),limit(16));
  const first = (await allow(getDocs(gap))).docs;
  const second = (await allow(getDocs(query(gap,startAfter(first.at(-1)))))).docs;
  const docs = [...first,...second,...live];
  assert.deepEqual(docs.map(d=>d.data().seq), Array.from({length:39},(_,i)=>i));
  const cleanup = writeBatch(B);
  for (const d of docs) cleanup.delete(d.ref);
  await allow(cleanup.commit());
});

test('offer query, role-bound answer, ICE, connection and cleanup', async () => {
  const room = 'v2_signaling_rooms/r';
  const offer = {fromPeerId:a,toPeerId:b,fromX25519PublicKey:key,offer:{sdp:'test',type:'offer'},connected:false,createdAt:now()};
  const answer = {answererPeerId:b,answererX25519PublicKey:key,answer:{sdp:'test',type:'answer'},answeredAt:now()};
  await deny(setDoc(doc(C,room),offer));
  await allow(setDoc(doc(A,room),offer));
  await allow(getDocs(query(collection(B,'v2_signaling_rooms'),where('toPeerId','==',b))));
  await deny(getDocs(collection(B,'v2_signaling_rooms')));
  await deny(getDoc(doc(C,room)));
  await deny(updateDoc(doc(A,room),answer));
  await deny(updateDoc(doc(B,room),{...answer,fromPeerId:c}));
  await allow(updateDoc(doc(B,room),answer));
  await allow(getDoc(doc(A,room)));
  const path = room+'/candidates/test';
  const candidate = {senderPeerId:b,candidate:'ice',sdpMid:null,sdpMLineIndex:0,createdAt:now()};
  await deny(setDoc(doc(A,path),candidate));
  await deny(setDoc(doc(B,path),{...candidate,sdpMLineIndex:null}));
  await allow(setDoc(doc(B,path+'-mid'),{...candidate,sdpMid:'data',sdpMLineIndex:null}));
  await allow(setDoc(doc(B,path),candidate));
  await allow(getDocs(collection(A,room+'/candidates')));
  await deny(getDoc(doc(C,path)));
  const late = writeBatch(B);
  late.update(doc(B,room),{connected:true,connectedAt:now()});
  late.set(doc(B,path+'-late'),candidate);
  await deny(late.commit());
  await allow(updateDoc(doc(A,room),{connected:true,connectedAt:now()}));
  await deny(setDoc(doc(B,path+'-late'),candidate));
  await allow(deleteDoc(doc(A,path)));
  await allow(deleteDoc(doc(A,path+'-mid')));
  assert.equal((await getDocs(collection(B,room+'/candidates'))).size,0);
  await deny(deleteDoc(doc(C,room)));
  await allow(deleteDoc(doc(B,room)));
});
