const { logger } = require('firebase-functions');
const admin = require('firebase-admin');
const { onRequest } = require('firebase-functions/v2/https');
const { createHash, createPublicKey, verify } = require('node:crypto');

admin.initializeApp();

// Legacy clients still use this endpoint and login_clock. Current clients sign in anonymously.
exports.peerLogin = onRequest({ region: 'us-central1', maxInstances: 10 }, async (req, res) => {
  res.set('Cache-Control', 'no-store');
  if (req.method !== 'POST') return res.sendStatus(405);
  const { publicKey, signature, issuedAt } = req.body || {};
  if (typeof publicKey !== 'string' || typeof signature !== 'string' ||
      !/^[A-Za-z0-9+/]{43}=$/.test(publicKey) || !/^[A-Za-z0-9+/]{86}==$/.test(signature) ||
      !Number.isSafeInteger(issuedAt) || Math.abs(Date.now() - issuedAt) > 90000) {
    return res.sendStatus(400);
  }
  const bytes = Buffer.from(publicKey, 'base64');
  const key = createPublicKey({format:'jwk', key:{kty:'OKP', crv:'Ed25519', x:bytes.toString('base64url')}});
  const project = process.env.GCLOUD_PROJECT || process.env.GOOGLE_CLOUD_PROJECT;
  if (!project) return res.sendStatus(503);
  const proof = Buffer.from('nisbat-login-v1/' + project + '/' + issuedAt);
  if (!verify(null, proof, key, Buffer.from(signature, 'base64'))) return res.sendStatus(403);
  const uid = createHash('sha256').update(bytes).digest('hex');
  const db = admin.firestore();
  const ref = db.collection('login_clock').doc(uid);
  const accepted = await db.runTransaction(async tx => {
    const prior = await tx.get(ref);
    if ((prior.data()?.issuedAt || 0) >= issuedAt) return false;
    tx.set(ref, {issuedAt});
    return true;
  });
  if (!accepted) return res.sendStatus(409);
  const token = await admin.auth().createCustomToken(uid, {nisbat:true});
  return res.json({token});
});

const dailyLimit = 50;
const peer = /^[0-9a-f]{64}$/;
const message = /^(msg_[0-9]{13}_)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const utcDay = () => new Date().toISOString().slice(0, 10);
const validToken = token => typeof token === 'string' && /^\S{1,4096}$/.test(token);

function reserve(previous, day, id) {
  if (previous == null) return {day, ids: [id]};
  if (typeof previous.day !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(previous.day) ||
      previous.day > day || !Array.isArray(previous.ids) ||
      (previous.yesterday != null && !Array.isArray(previous.yesterday))) return;
  const sameDay = previous.day === day;
  const ids = sameDay ? previous.ids : [];
  // Keep duplicate protection across midnight without charging yesterday's slots.
  const yesterday = sameDay ? previous.yesterday :
    Date.parse(day) - Date.parse(previous.day) === 86400000 ? previous.ids : undefined;
  if (ids.length >= dailyLimit || ids.includes(id) || yesterday?.includes(id)) return;
  const next = {day, ids: [...ids, id]};
  if (yesterday) next.yesterday = yesterday;
  return next;
}

async function wakeup(senderId, recipientPeerId, messageId, local) {
  const route = admin.database().ref('wakeup/' + recipientPeerId);
  const day = utcDay();
  const id = createHash('sha256').update(senderId + '/' + messageId)
    .digest('base64url').slice(0, 22);
  // An authenticated recipient can claim only its own local display. No FCM or
  // contact lookup is needed for a message already received on that device.
  if (!local) {
    const current = (await route.get()).val();
    if (!validToken(current?.token) || !reserve(current.quota, day, id)) return;
    const grant = await admin.firestore().doc(
      `v2_access/${recipientPeerId}/contacts/${senderId}`).get();
    if (!grant.exists) return;
  }

  // Reserve against the registration that wins any concurrent token rotation.
  const result = await route.transaction(previous => {
    // RTDB may optimistically start with a cold cache. Compare with the server.
    if (!local && previous === null) return null;
    if (!local && !validToken(previous.token)) return;
    const quota = reserve(previous?.quota, day, id);
    if (quota) return {...previous, quota};
  });
  if (!result.committed || utcDay() !== day) return;
  if (local) return day;
  const token = result.snapshot.val()?.token;
  if (!validToken(token)) return;

  // Keep a slot even on an ambiguous FCM failure. Retrying could alert twice.
  const expires = Math.min(Date.now() + 300000, Date.parse(day) + 86400000);
  try {
    await admin.messaging().send({
      token,
      data: {type: 'direct_message', senderId, recipientPeerId, messageId, day},
      android: {priority: 'high', ttl: Math.max(0, expires - Date.now())},
      apns: {
        headers: {
          'apns-priority': '5',
          'apns-push-type': 'background',
          'apns-expiration': String(Math.floor(expires / 1000)),
        },
        payload: {aps: {contentAvailable: true}},
      },
    });
  } catch (error) {
    if (error.code === 'messaging/registration-token-not-registered' ||
        error.code === 'messaging/invalid-registration-token') {
      // A cold transaction may first see null. Never delete a newer registration.
      await route.child('token').transaction(value => value === null || value === token ? null : undefined);
    } else {
      logger.warn('Wakeup send failed', {code: error.code});
    }
  }
}

exports.wakeup = onRequest({
  region: 'us-central1', memory: '256MiB', cpu: 'gcf_gen1',
  minInstances: 0, maxInstances: 5, timeoutSeconds: 15,
}, async (req, res) => {
  res.set('Cache-Control', 'no-store');
  if (req.method !== 'POST') return res.sendStatus(405);
  const bearer = /^Bearer ([^\s]+)$/.exec(req.get('Authorization') || '');
  if (!bearer) return res.sendStatus(401);
  let auth;
  try {
    auth = await admin.auth().verifyIdToken(bearer[1]);
  } catch {
    return res.sendStatus(401);
  }
  if (auth.firebase?.sign_in_provider !== 'anonymous') return res.sendStatus(403);
  const me = createHash('sha256').update(auth.uid).digest('hex');
  const body = req.body || {};
  const {token, recipientPeerId, senderPeerId, messageId} = body;
  const fields = Object.keys(body).length;
  try {
    if (fields === 1 && validToken(token)) {
      await admin.database().ref('wakeup/' + me + '/token').set(token);
    } else if (fields === 2 && typeof messageId === 'string' && message.test(messageId)) {
      if (typeof recipientPeerId === 'string' && peer.test(recipientPeerId) && recipientPeerId !== me) {
        await wakeup(me, recipientPeerId, messageId, false);
      } else if (typeof senderPeerId === 'string' && peer.test(senderPeerId) && senderPeerId !== me) {
        const day = await wakeup(senderPeerId, me, messageId, true);
        if (day) res.set('X-Nisbat-Alert-Day', day);
      } else {
        return res.sendStatus(400);
      }
    } else {
      return res.sendStatus(400);
    }
    // Do not reveal another contact's activity or whether a device is registered.
    return res.sendStatus(204);
  } catch (error) {
    logger.warn('Wakeup unavailable', {code: error.code});
    return res.sendStatus(503);
  }
});
