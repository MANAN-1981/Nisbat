const {before, after, test} = require('node:test');
const {initializeTestEnvironment, assertFails: deny, assertSucceeds: allow} = require('@firebase/rules-unit-testing');
const {doc, collection, setDoc, updateDoc, deleteDoc, getDoc, getDocs, query,
  where, writeBatch, serverTimestamp, setLogLevel} = require('firebase/firestore');
const {readFileSync} = require('node:fs');
const a = 'a'.repeat(64), b = 'b'.repeat(64), c = 'c'.repeat(64);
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
  [A,B,C] = [a,b,c].map(uid => env.authenticatedContext(uid, {nisbat:true}).firestore());
  anon = env.unauthenticatedContext().firestore();
  unbound = env.authenticatedContext(a).firestore();
  await setDoc(doc(B,'access',b,'contacts',a), {});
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
  const path = 'active_chat_presence/'+b;
  const data = {peerId:b, updatedAt:now(), clientUpdatedAtMs:1, x25519PublicKey:key};
  await deny(setDoc(doc(B,path), {...data,activeChatPeerId:a}));
  await allow(setDoc(doc(B,path),data));
  const viewing = path+'/viewing/'+a;
  await allow(setDoc(doc(B,viewing),{updatedAt:now()}));
  await allow(getDoc(doc(A,viewing)));
  await allow(setDoc(doc(B,'access',b,'contacts',c),{}));
  await deny(getDoc(doc(C,viewing)));
  await deny(getDocs(collection(C,path+'/viewing')));
  await allow(deleteDoc(doc(B,'access',b,'contacts',c)));
  await allow(deleteDoc(doc(B,viewing)));
  await allow(getDoc(doc(A,path)));
  await deny(setDoc(doc(A,path),data));
  await deny(getDoc(doc(C,path)));
  await deny(getDocs(collection(A,'active_chat_presence')));
  await allow(deleteDoc(doc(B,'access',b,'contacts',a)));
  await deny(getDoc(doc(A,path)));
  await allow(setDoc(doc(B,'access',b,'contacts',a),{}));
});

test('single-use QR grant is atomic', async () => {
  const invite = 'access/'+a+'/invites/'+code;
  const grant = 'access/'+a+'/contacts/';
  await allow(setDoc(doc(A, invite), {createdAt:now()}));
  await deny(getDoc(doc(C, invite)));
  await deny(setDoc(doc(B,grant+b), {invite:code}));
  function join(db, uid) {
    const batch = writeBatch(db);
    batch.set(doc(db, grant+uid), {invite:code});
    batch.delete(doc(db, invite));
    batch.set(doc(db, 'access',uid,'contacts',a), {});
    return batch.commit();
  }
  await allow(join(B,b));
  await deny(join(C,c));
  await allow(getDocs(collection(A,grant.slice(0,-1))));
  await deny(getDocs(collection(B,grant.slice(0,-1))));
});

test('expired invitations, login timestamps and unrelated collections stay private', async () => {
  const stale = '00000000-0000-4000-8000-000000000003';
  const path = 'access/'+a+'/invites/'+stale;
  await env.withSecurityRulesDisabled(async context => {
    await setDoc(doc(context.firestore(),path), {createdAt:new Date(0)});
  });
  const batch = writeBatch(C);
  batch.set(doc(C, 'access',a,'contacts',c), {invite:stale});
  batch.delete(doc(C,path));
  batch.set(doc(C,'access',c,'contacts',a), {});
  await deny(batch.commit());
  for (const db of [anon, A, C]) {
    await deny(getDoc(doc(db,'login_clock',a)));
    await deny(setDoc(doc(db,'login_clock',a),{issuedAt:1}));
    await deny(getDoc(doc(db,'unrelated','unused')));
  }
});

test('wakeup permits only routing metadata, rejects old previews', async () => {
  const path = 'fcm_wakeup_queue/new';
  const data = {senderPeerId:a,recipientPeerId:b,messageId:id,createdAt:now()};
  await deny(setDoc(doc(A,path), {...data,preview:'sample'}));
  await deny(setDoc(doc(A,path), {...data,notificationText:'sample'}));
  await deny(setDoc(doc(C,path), data));
  await deny(setDoc(doc(C,path), {...data,senderPeerId:c}));
  await allow(setDoc(doc(A,path), data));
  await deny(getDoc(doc(B,path)));
  await deny(setDoc(doc(A,path), data));
});

test('relay retries, owner-only history and receipt bound to original', async () => {
  const inbox = 'relay_messages/'+b+'/inbox';
  const item = 'msg_'+a+'_'+id;
  const receipt = 'relay_messages/'+a+'/inbox/ack_'+b+'_'+id;
  const msg = {fromPeerId:a,msgId:id,type:'text',payload:'opaque',seq:1,sentAt:1,createdAt:now()};
  const ack = {fromPeerId:b,msgId:id,type:'ack',createdAt:now()};
  await deny(setDoc(doc(B,receipt),ack));
  await deny(setDoc(doc(A,inbox,id),msg));
  await deny(setDoc(doc(A,inbox,item),{...msg,seq:-1}));
  await allow(setDoc(doc(A,inbox,item),msg));
  await allow(setDoc(doc(B,'access',b,'contacts',c),{}));
  await deny(setDoc(doc(C,inbox,item),{...msg,fromPeerId:c}));
  await allow(setDoc(doc(C,inbox,'msg_'+c+'_'+id),{...msg,fromPeerId:c}));
  await allow(deleteDoc(doc(B,inbox,'msg_'+c+'_'+id)));
  await allow(deleteDoc(doc(B,'access',b,'contacts',c)));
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

test('offer query, role-bound answer, ICE, connection and cleanup', async () => {
  const room = 'signaling_rooms/r';
  const offer = {fromPeerId:a,toPeerId:b,fromX25519PublicKey:key,offer:{sdp:'test',type:'offer'},connected:false,createdAt:now()};
  const answer = {answererPeerId:b,answererX25519PublicKey:key,answer:{sdp:'test',type:'answer'},answeredAt:now()};
  await deny(setDoc(doc(C,room),offer));
  await allow(setDoc(doc(A,room),offer));
  await allow(getDocs(query(collection(B,'signaling_rooms'),where('toPeerId','==',b))));
  await deny(getDocs(collection(B,'signaling_rooms')));
  await deny(getDoc(doc(C,room)));
  await deny(updateDoc(doc(A,room),answer));
  await deny(updateDoc(doc(B,room),{...answer,fromPeerId:c}));
  await allow(updateDoc(doc(B,room),answer));
  await allow(getDoc(doc(A,room)));
  const path = room+'/candidates/test';
  const candidate = {senderPeerId:b,candidate:'ice',sdpMid:null,sdpMLineIndex:0,createdAt:now()};
  await deny(setDoc(doc(A,path),candidate));
  await allow(setDoc(doc(B,path),candidate));
  await allow(getDocs(collection(A,room+'/candidates')));
  await deny(getDoc(doc(C,path)));
  await allow(updateDoc(doc(A,room),{connected:true,connectedAt:now()}));
  await allow(deleteDoc(doc(A,path)));
  await deny(deleteDoc(doc(C,room)));
  await allow(deleteDoc(doc(B,room)));
});
