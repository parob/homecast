// A minimal HomeKit *controller*, for checking the virtual camera's accessory
// server by hand.
//
// Test tooling, never shipped. It plays the part an iPhone plays: pairs with
// the setup code, opens an encrypted session, reads the accessory database and
// asks for a camera picture. Its cryptography comes from the libraries
// Homebridge is built on (fast-srp-hap, tweetnacl, hap-nodejs), so a server
// that passes has been checked against an implementation that is not ours.
//
// Those libraries are not dependencies of this repository. Install Homebridge
// globally (`npm install -g homebridge`), or point HAP_MODULES at a
// node_modules folder that has hap-nodejs in it.
//
//   node controller.js <host> <port> <setup-code> [--state file] [--out dir] [--dump]
const net = require('net');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const HB = process.env.HAP_MODULES
  || path.join(require('child_process').execSync('npm root -g').toString().trim(), 'homebridge', 'node_modules');
const { SRP, SrpClient } = require(HB + '/fast-srp-hap');
const nacl = require(HB + '/tweetnacl');
const hapCrypto = require(HB + '/hap-nodejs/dist/lib/util/hapCrypto');
const tlv = require(HB + '/hap-nodejs/dist/lib/util/tlv');

const [host, portArg, pin, ...rest] = process.argv.slice(2);
const flag = (name, fallback) => { const i = rest.indexOf(name); return i >= 0 ? rest[i + 1] : fallback; };
const statePath = flag('--state', path.join(__dirname, 'controller-state.json'));
const outDir = flag('--out', __dirname);
const dump = rest.includes('--dump');
const T = { METHOD: 0, IDENTIFIER: 1, SALT: 2, PUBLIC_KEY: 3, PROOF: 4, ENCRYPTED: 5, STATE: 6, ERROR: 7, SIGNATURE: 10, PERMISSIONS: 11 };

const ok = (label, extra = '') => console.log(`  ok   ${label}${extra ? ' — ' + extra : ''}`);
const fail = (label, why) => { console.log(`  FAIL ${label} — ${why}`); process.exit(1); };

class Connection {
  constructor() { this.buffer = Buffer.alloc(0); this.waiters = []; this.enc = null; this.events = []; }
  open() {
    return new Promise((resolve, reject) => {
      this.socket = net.connect({ host, port: Number(portArg) }, resolve);
      this.socket.on('error', reject);
      this.socket.on('data', (chunk) => this.onData(chunk));
      this.socket.on('close', () => { this.closed = true; this.pump(); });
    });
  }
  onData(chunk) {
    if (this.enc) {
      chunk = hapCrypto.layerDecrypt(chunk, this.enc);
    }
    this.buffer = Buffer.concat([this.buffer, chunk]);
    this.pump();
  }
  // Pull whole HTTP messages (responses and EVENT/1.0 notifications) off the buffer.
  pump() {
    for (;;) {
      const headEnd = this.buffer.indexOf('\r\n\r\n');
      if (headEnd < 0) break;
      const head = this.buffer.slice(0, headEnd).toString('latin1');
      const lines = head.split('\r\n');
      const headers = {};
      for (const line of lines.slice(1)) { const i = line.indexOf(':'); headers[line.slice(0, i).trim().toLowerCase()] = line.slice(i + 1).trim(); }
      let body; let total;
      if ((headers['transfer-encoding'] || '').toLowerCase() === 'chunked') {
        let at = headEnd + 4; const parts = []; let complete = false;
        for (;;) {
          const lineEnd = this.buffer.indexOf('\r\n', at);
          if (lineEnd < 0) break;
          const size = parseInt(this.buffer.slice(at, lineEnd).toString('latin1'), 16);
          if (this.buffer.length < lineEnd + 2 + size + 2) break;
          if (size === 0) { complete = true; at = lineEnd + 4; break; }
          parts.push(this.buffer.slice(lineEnd + 2, lineEnd + 2 + size)); at = lineEnd + 2 + size + 2;
        }
        if (!complete) break;
        body = Buffer.concat(parts); total = at;
      } else {
        const length = Number(headers['content-length'] || 0);
        if (this.buffer.length < headEnd + 4 + length) break;
        body = this.buffer.slice(headEnd + 4, headEnd + 4 + length); total = headEnd + 4 + length;
      }
      this.buffer = this.buffer.slice(total);
      const [proto, status] = lines[0].split(' ');
      const message = { proto, status: Number(status), headers, body };
      if (proto.startsWith('EVENT')) this.events.push(message);
      else { const waiter = this.waiters.shift(); if (waiter) waiter.resolve(message); }
    }
    if (this.closed) for (const waiter of this.waiters.splice(0)) waiter.reject(new Error('connection closed'));
  }
  request(method, target, contentType, body) {
    let head = `${method} ${target} HTTP/1.1\r\nHost: ${host}\r\n`;
    if (body) head += `Content-Type: ${contentType}\r\nContent-Length: ${body.length}\r\n`;
    let data = Buffer.concat([Buffer.from(head + '\r\n', 'latin1'), body || Buffer.alloc(0)]);
    if (this.enc) data = encryptToAccessory(data, this.enc);
    return new Promise((resolve, reject) => {
      this.waiters.push({ resolve, reject });
      this.socket.write(data);
      setTimeout(() => reject(new Error(`timeout waiting for ${method} ${target}`)), 20000);
    });
  }
  close() { this.socket.destroy(); }
}

// hap-nodejs only ships the accessory's half of the framing; this is the mirror image.
function encryptToAccessory(data, enc) {
  const out = [];
  for (let offset = 0; offset < data.length;) {
    const length = Math.min(data.length - offset, 0x400);
    const le = Buffer.alloc(2); le.writeUInt16LE(length, 0);
    const nonce = Buffer.alloc(8); nonce.writeBigUInt64LE(BigInt(enc.sendCount++), 0);
    const sealed = hapCrypto.chacha20_poly1305_encryptAndSeal(enc.controllerToAccessoryKey, nonce, le, data.slice(offset, offset + length));
    out.push(le, sealed.ciphertext, sealed.authTag); offset += length;
  }
  return Buffer.concat(out);
}

const pairTlv = (c, target, ...fields) => c.request('POST', target, 'application/pairing+tlv8', tlv.encode(...fields)).then((r) => {
  if (r.status !== 200) throw new Error(`${target} answered HTTP ${r.status}`);
  return tlv.decode(r.body);
});

async function pairSetup(state) {
  console.log('pair-setup');
  const c = new Connection(); await c.open();
  const m2 = await pairTlv(c, '/pair-setup', T.STATE, 1, T.METHOD, 0);
  if (m2[T.ERROR]) fail('M2', `accessory error ${m2[T.ERROR][0]}`);
  if (m2[T.PUBLIC_KEY].length !== 384 || m2[T.SALT].length !== 16) fail('M2', `B is ${m2[T.PUBLIC_KEY].length} bytes, salt ${m2[T.SALT].length}`);
  ok('M2', 'B 384 bytes, salt 16 bytes');
  const srp = new SrpClient(SRP.params.hap, m2[T.SALT], Buffer.from('Pair-Setup'), Buffer.from(pin), crypto.randomBytes(32));
  srp.setB(m2[T.PUBLIC_KEY]);
  const m4 = await pairTlv(c, '/pair-setup', T.STATE, 3, T.PUBLIC_KEY, srp.computeA(), T.PROOF, srp.computeM1());
  if (m4[T.ERROR]) fail('M4', `accessory rejected our proof (error ${m4[T.ERROR][0]})`);
  try { srp.checkM2(m4[T.PROOF]); } catch (e) { fail('M4', 'accessory proof M2 is wrong: ' + e.message); }
  ok('M4', 'both SRP proofs agree');
  const K = srp.computeK();
  const encKey = hapCrypto.HKDF('sha512', Buffer.from('Pair-Setup-Encrypt-Salt'), K, Buffer.from('Pair-Setup-Encrypt-Info'), 32);
  const keys = nacl.sign.keyPair();
  const pairingId = Buffer.from(state.pairingId);
  const controllerX = hapCrypto.HKDF('sha512', Buffer.from('Pair-Setup-Controller-Sign-Salt'), K, Buffer.from('Pair-Setup-Controller-Sign-Info'), 32);
  const signature = Buffer.from(nacl.sign.detached(Buffer.concat([controllerX, pairingId, Buffer.from(keys.publicKey)]), keys.secretKey));
  const sub = tlv.encode(T.IDENTIFIER, pairingId, T.PUBLIC_KEY, Buffer.from(keys.publicKey), T.SIGNATURE, signature);
  const sealed = hapCrypto.chacha20_poly1305_encryptAndSeal(encKey, Buffer.from('PS-Msg05'), null, sub);
  const m6 = await pairTlv(c, '/pair-setup', T.STATE, 5, T.ENCRYPTED, Buffer.concat([sealed.ciphertext, sealed.authTag]));
  if (m6[T.ERROR]) fail('M6', `accessory error ${m6[T.ERROR][0]}`);
  const data = m6[T.ENCRYPTED];
  let plain;
  try { plain = hapCrypto.chacha20_poly1305_decryptAndVerify(encKey, Buffer.from('PS-Msg06'), null, data.slice(0, -16), data.slice(-16)); } catch (e) { fail('M6', 'cannot decrypt: ' + e.message); }
  const inner = tlv.decode(plain);
  const accessoryX = hapCrypto.HKDF('sha512', Buffer.from('Pair-Setup-Accessory-Sign-Salt'), K, Buffer.from('Pair-Setup-Accessory-Sign-Info'), 32);
  const material = Buffer.concat([accessoryX, inner[T.IDENTIFIER], inner[T.PUBLIC_KEY]]);
  if (!nacl.sign.detached.verify(material, inner[T.SIGNATURE], inner[T.PUBLIC_KEY])) fail('M6', 'accessory signature does not verify');
  ok('M6', `accessory ${inner[T.IDENTIFIER].toString()} signed its long-term key`);
  Object.assign(state, {
    secretKey: Buffer.from(keys.secretKey).toString('hex'), publicKey: Buffer.from(keys.publicKey).toString('hex'),
    accessoryId: inner[T.IDENTIFIER].toString(), accessoryLTPK: inner[T.PUBLIC_KEY].toString('hex'),
  });
  fs.writeFileSync(statePath, JSON.stringify(state, null, 2));
  c.close();
}

async function pairVerify(state) {
  console.log('pair-verify');
  const c = new Connection(); await c.open();
  const eph = nacl.box.keyPair();
  const m2 = await pairTlv(c, '/pair-verify', T.STATE, 1, T.PUBLIC_KEY, Buffer.from(eph.publicKey));
  if (m2[T.ERROR]) fail('M2', `accessory error ${m2[T.ERROR][0]}`);
  const accessoryPub = m2[T.PUBLIC_KEY];
  const shared = Buffer.from(nacl.scalarMult(eph.secretKey, accessoryPub));
  const key = hapCrypto.HKDF('sha512', Buffer.from('Pair-Verify-Encrypt-Salt'), shared, Buffer.from('Pair-Verify-Encrypt-Info'), 32);
  const data = m2[T.ENCRYPTED];
  let plain;
  try { plain = hapCrypto.chacha20_poly1305_decryptAndVerify(key, Buffer.from('PV-Msg02'), null, data.slice(0, -16), data.slice(-16)); } catch (e) { fail('M2', 'cannot decrypt: ' + e.message); }
  const inner = tlv.decode(plain);
  const material = Buffer.concat([accessoryPub, inner[T.IDENTIFIER], Buffer.from(eph.publicKey)]);
  if (!nacl.sign.detached.verify(material, inner[T.SIGNATURE], Buffer.from(state.accessoryLTPK, 'hex'))) fail('M2', 'accessory signature does not match the key it gave at pairing');
  ok('M2', 'accessory proved it holds its long-term key');
  const pairingId = Buffer.from(state.pairingId);
  const signature = Buffer.from(nacl.sign.detached(Buffer.concat([Buffer.from(eph.publicKey), pairingId, accessoryPub]), Buffer.from(state.secretKey, 'hex')));
  const sealed = hapCrypto.chacha20_poly1305_encryptAndSeal(key, Buffer.from('PV-Msg03'), null, tlv.encode(T.IDENTIFIER, pairingId, T.SIGNATURE, signature));
  const m4 = await pairTlv(c, '/pair-verify', T.STATE, 3, T.ENCRYPTED, Buffer.concat([sealed.ciphertext, sealed.authTag]));
  if (m4[T.ERROR]) fail('M4', `accessory rejected us (error ${m4[T.ERROR][0]})`);
  ok('M4', 'session accepted');
  c.enc = {
    accessoryToControllerKey: hapCrypto.HKDF('sha512', Buffer.from('Control-Salt'), shared, Buffer.from('Control-Read-Encryption-Key'), 32),
    controllerToAccessoryKey: hapCrypto.HKDF('sha512', Buffer.from('Control-Salt'), shared, Buffer.from('Control-Write-Encryption-Key'), 32),
    accessoryToControllerCount: 0, controllerToAccessoryCount: 0, sendCount: 0,
  };
  // layerDecrypt was written for the accessory's side; point its "incoming" key and counter at what the accessory sends us.
  c.enc = new Proxy(c.enc, {
    get: (t, p) => (p === 'controllerToAccessoryKey' && t.reading ? t.accessoryToControllerKey : t[p]),
    set: (t, p, v) => { t[p] = v; return true; },
  });
  const original = c.onData.bind(c);
  c.onData = (chunk) => { c.enc.reading = true; try { original(chunk); } finally { c.enc.reading = false; } };
  return c;
}

(async () => {
  let state = fs.existsSync(statePath) ? JSON.parse(fs.readFileSync(statePath, 'utf8')) : null;
  if (!state || !state.accessoryLTPK) {
    state = { pairingId: crypto.randomUUID().toUpperCase() };
    await pairSetup(state);
  } else console.log('already paired (state file); skipping pair-setup');

  const c = await pairVerify(state);
  console.log('encrypted session');
  const acc = await c.request('GET', '/accessories');
  if (acc.status !== 200) fail('GET /accessories', `HTTP ${acc.status}`);
  const db = JSON.parse(acc.body.toString());
  const services = db.accessories.flatMap((a) => a.services.map((s) => `${a.aid}:${s.type}`));
  ok('GET /accessories', `${db.accessories.length} accessory(ies), services ${services.join(' ')}`);
  if (dump) fs.writeFileSync(path.join(outDir, 'accessories.json'), JSON.stringify(db, null, 1));

  const first = db.accessories[0].services[0].characteristics.find((ch) => (ch.perms || []).includes('pr'));
  const read = await c.request('GET', `/characteristics?id=${db.accessories[0].aid}.${first.iid}`);
  if (read.status !== 200) fail('GET /characteristics', `HTTP ${read.status}`);
  ok('GET /characteristics', read.body.toString().slice(0, 90));

  // Behind a bridge the camera is not the first accessory: ask the one that has a stream service.
  const camera = db.accessories.find((a) => a.services.some((s) => s.type === '110'));
  if (!camera) fail('GET /accessories', 'no accessory offers a camera stream service');
  const snap = await c.request('POST', '/resource', 'application/hap+json', Buffer.from(JSON.stringify({ aid: camera.aid, 'resource-type': 'image', 'image-width': 640, 'image-height': 360 })));
  if (snap.status !== 200) fail('POST /resource', `HTTP ${snap.status} ${snap.body.toString().slice(0, 80)}`);
  if (snap.body[0] !== 0xff || snap.body[1] !== 0xd8) fail('POST /resource', 'body is not a JPEG');
  fs.writeFileSync(path.join(outDir, 'snapshot.jpg'), snap.body);
  ok('POST /resource', `JPEG, ${snap.body.length} bytes (${snap.headers['content-type']})`);

  const list = await c.request('POST', '/pairings', 'application/pairing+tlv8', tlv.encode(T.STATE, 1, T.METHOD, 5));
  const listed = tlv.decode(list.body);
  if (list.status !== 200 || listed[T.ERROR]) fail('POST /pairings (list)', `HTTP ${list.status}`);
  ok('POST /pairings (list)', `controller ${listed[T.IDENTIFIER] ? listed[T.IDENTIFIER].toString().slice(0, 8) + '…' : '?'} is listed`);
  c.close();
  console.log('ALL PASSED');
  process.exit(0);
})().catch((e) => { console.log('  FAIL', e.message); process.exit(1); });
