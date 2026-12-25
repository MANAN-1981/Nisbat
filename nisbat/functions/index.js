const { onDocumentCreated } = require('firebase-functions/v2/firestore');
const { logger } = require('firebase-functions');
const admin = require('firebase-admin');
const { onRequest } = require('firebase-functions/v2/https');
const { createHash, createPublicKey, verify } = require('node:crypto');

admin.initializeApp();

// Only an identity holder can obtain the Firebase UID used by the rules.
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

exports.sendWakeupPush = onDocumentCreated('fcm_wakeup_queue/{eventId}', async (event) => {
  const snap = event.data;
  if (!snap) {
    return;
  }

  const data = snap.data() || {};
  const recipientPeerId = (data.recipientPeerId || '').toString().trim();
  const senderPeerId = (data.senderPeerId || '').toString().trim();
  const messageId = (data.messageId || '').toString().trim();

  const peer = /^[0-9a-f]{64}$/;
  if (!peer.test(recipientPeerId) || !peer.test(senderPeerId) ||
      recipientPeerId === senderPeerId ||
      !/^(msg_[0-9]{13}_)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(messageId)) {
    logger.warn('sendWakeupPush: invalid wakeup payload');
    await snap.ref.delete().catch(() => {});
    return;
  }

  const tokenDoc = await admin.firestore().collection('device_tokens').doc(recipientPeerId).get();
  const token = (tokenDoc.data()?.token || '').toString().trim();
  if (!token) {
    logger.info('sendWakeupPush: recipient has no token', { recipientPeerId });
    await snap.ref.delete().catch(() => {});
    return;
  }

  try {
    await admin.messaging().send({
      token,
      data: {
        type: 'direct_message',
        senderId: senderPeerId,
        messageId,
      },
      android: {
        priority: 'high',
      },
      apns: {
        headers: {
          'apns-priority': '5',
          'apns-push-type': 'background',
        },
        payload: {
          aps: {
            contentAvailable: true,
          },
        },
      },
    });
  } catch (error) {
    logger.error('sendWakeupPush: FCM send failed', error);
  } finally {
    await snap.ref.delete().catch(() => {});
  }
});
