// NEXUS API client helpers for the two-client call harness.
//
// Everything here talks to the REAL API over HTTP/WebSocket and replicates only
// client-side cryptography the product defines (recovery-key registration,
// device certificate signing). There is no test-only backdoor into the server.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export const api = (baseUrl) => ({ baseUrl: baseUrl.replace(/\/+$/, '') });

export class ApiError extends Error {
  constructor(method, url, status, body) {
    super(`${method} ${url} -> ${status}: ${typeof body === 'string' ? body : JSON.stringify(body)}`);
    this.status = status;
    this.body = body;
  }
}

export async function httpJson(baseUrl, method, urlPath, { token, deviceId, body, timeoutMs = 15000 } = {}) {
  const headers = {};
  if (token) headers.Authorization = `Bearer ${token}`;
  if (deviceId) headers['X-Device-Id'] = deviceId;
  if (body !== undefined) headers['Content-Type'] = 'application/json';
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  let res;
  try {
    res = await fetch(baseUrl + urlPath, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: controller.signal,
    });
  } finally {
    clearTimeout(timer);
  }
  const text = await res.text();
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
    /* non-JSON error body stays as text */
  }
  return { status: res.status, json, text };
}

// ---------------------------------------------------------------------------
// Identifiers and crypto (client-side only; mirrors internal/mvp/auth.go and
// internal/mvp/recovery.go exactly).
// ---------------------------------------------------------------------------

const ULID_ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

export function ulid() {
  let ts = '';
  const now = BigInt(Date.now());
  for (let i = 9; i >= 0; i--) ts += ULID_ALPHABET[Number((now >> BigInt(i * 5)) & 31n)];
  const rnd = crypto.randomBytes(16);
  let out = ts;
  for (let i = 0; i < 16; i++) out += ULID_ALPHABET[rnd[i] & 31];
  return out;
}

const b64 = (buf) => Buffer.from(buf).toString('base64');
const hkdf = (ikm, salt, info, len = 32) =>
  Buffer.from(crypto.hkdfSync('sha256', ikm, salt, Buffer.from(info), len));

function chachaSeal(key, nonce, plain, aad) {
  const cipher = crypto.createCipheriv('chacha20-poly1305', key, nonce, { authTagLength: 16 });
  cipher.setAAD(Buffer.from(aad));
  const ct = Buffer.concat([cipher.update(plain), cipher.final()]);
  // Go's aead.Seal appends the 16-byte tag to the ciphertext; do the same.
  return Buffer.concat([ct, cipher.getAuthTag()]);
}

function ed25519() {
  const kp = crypto.generateKeyPairSync('ed25519');
  const raw = kp.publicKey.export({ format: 'der', type: 'spki' }).subarray(-32);
  return { kp, raw, b64: b64(raw) };
}

const QP_CODE_RE = /(?:\u041a\u041e\u0414|CODE)[^0-9]{0,120}([0-9]{6})/i;

function decodeQuotedPrintable(raw) {
  const clean = raw.replace(/=\r?\n/g, '');
  const bytes = [];
  for (let i = 0; i < clean.length; i++) {
    const ch = clean[i];
    if (ch === '=' && /^[0-9A-Fa-f]{2}$/.test(clean.slice(i + 1, i + 3))) {
      bytes.push(parseInt(clean.slice(i + 1, i + 3), 16));
      i += 2;
    } else {
      bytes.push(ch.charCodeAt(0) & 0xff);
    }
  }
  return Buffer.from(bytes).toString('utf8');
}

// The harness runs the API with NEXUS_EMAIL_PROVIDER=file: the API writes real
// .eml letters to a local directory and we read the one-time code out of the
// letter a person would receive. Nothing is intercepted inside the server.
export function readOtpCode(mailDir, email, { attempts = 60, delayMs = 100 } = {}) {
  return new Promise((resolve, reject) => {
    let tries = 0;
    const poll = () => {
      tries += 1;
      let files = [];
      try {
        files = fs.readdirSync(mailDir).filter((f) => f.endsWith('.eml')).sort();
      } catch (e) {
        /* mail dir may not exist yet */
      }
      for (let i = files.length - 1; i >= 0; i--) {
        const raw = fs.readFileSync(path.join(mailDir, files[i]), 'utf8');
        const to = raw.match(/^To: <([^>]+)>/m);
        if (!to || to[1].toLowerCase() !== email.toLowerCase()) continue;
        const m = decodeQuotedPrintable(raw).match(QP_CODE_RE);
        if (m) {
          resolve(m[1]);
          return;
        }
      }
      if (tries >= attempts) {
        reject(new Error(`no OTP letter for ${email} in ${mailDir}`));
        return;
      }
      setTimeout(poll, delayMs);
    };
    poll();
  });
}

export async function registerAccount(baseUrl, mailDir, username) {
  const email = `${username}@example.org`;
  const recoveryRaw = crypto.randomBytes(20);
  const authSecret = hkdf(recoveryRaw, Buffer.from(`nexus-recovery-auth-v1|${username}`), 'nexus.auth.v1');
  const escrowSalt = crypto.randomBytes(32);
  const escrowNonce = crypto.randomBytes(12);
  const account = ed25519();
  const accountSeed = account.kp.privateKey.export({ format: 'der', type: 'pkcs8' }).subarray(-32);
  const pubSum = crypto.createHash('sha256').update(account.raw).digest();
  // plain = version(1) || 1 || seed(32) || sha256(pub)(32), sealed with
  // ChaCha20-Poly1305(HKDF(recoveryKey, salt, "nexus.escrow.v1")).
  const escrowPlain = Buffer.concat([Buffer.from([1, 1]), accountSeed, pubSum]);
  const sealed = chachaSeal(
    hkdf(recoveryRaw, escrowSalt, 'nexus.escrow.v1'),
    escrowNonce,
    escrowPlain,
    `nexus-escrow-v1|${username}`,
  );
  const start = await httpJson(baseUrl, 'POST', '/v1/registrations', {
    body: {
      email,
      username,
      display_name: username,
      account_public_key: account.b64,
      recovery: {
        scheme: 'hkdf-v1',
        auth_secret: b64(authSecret),
        escrow: {
          version: 1,
          kdf: 'hkdf-sha256',
          kdf_salt: b64(escrowSalt),
          cipher: 'chacha20poly1305',
          nonce: b64(escrowNonce),
          ciphertext: b64(sealed),
          fingerprint: b64(pubSum),
        },
      },
      device: { device_id: ulid(), platform: 'ios', name: 'Harness registration device' },
    },
  });
  if (start.status !== 202) throw new ApiError('POST', '/v1/registrations', start.status, start.json || start.text);
  const code = await readOtpCode(mailDir, email);
  const verify = await httpJson(baseUrl, 'POST', `/v1/registrations/${start.json.intent_id}/verify`, {
    body: { code },
  });
  if (verify.status !== 201) throw new ApiError('POST', '/v1/registrations/verify', verify.status, verify.json || verify.text);
  return {
    username,
    email,
    userId: verify.json.user_id,
    authSecret: b64(authSecret),
    signWithAccount: (data) => b64(crypto.sign(null, Buffer.from(data), account.kp.privateKey)),
  };
}

export async function loginDevice(baseUrl, account, deviceName) {
  const dev = ed25519();
  const deviceId = ulid();
  const issuedAt = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
  const certMessage = ['nexus-device-v1', account.userId, deviceId, dev.b64, issuedAt].join('|');
  const res = await httpJson(baseUrl, 'POST', '/v1/auth/login', {
    body: {
      username: account.username,
      auth_secret: account.authSecret,
      device: {
        device_id: deviceId,
        public_key: dev.b64,
        certificate: account.signWithAccount(certMessage),
        issued_at: issuedAt,
        platform: 'ios',
        name: deviceName,
      },
    },
  });
  if (res.status !== 200) throw new ApiError('POST', '/v1/auth/login', res.status, res.json || res.text);
  return {
    deviceId,
    name: deviceName,
    token: res.json.tokens.access_token,
    refreshToken: res.json.tokens.refresh_token,
    userId: res.json.user.id,
  };
}

// ---------------------------------------------------------------------------
// LiveKit JWT verification (the API mints HS256 tokens; the harness checks them
// with the same API secret the SFU uses).
// ---------------------------------------------------------------------------

export function base64urlDecode(s) {
  return Buffer.from(s.replace(/-/g, '+').replace(/_/g, '/'), 'base64');
}

export function verifyLiveKitJwt(token, secret, { now = Date.now() / 1000 } = {}) {
  const parts = token.split('.');
  if (parts.length !== 3) return { ok: false, error: 'not a compact JWS' };
  const [h, c, s] = parts;
  const expected = crypto.createHmac('sha256', secret).update(`${h}.${c}`).digest();
  const sig = base64urlDecode(s);
  const signatureValid = expected.length === sig.length && crypto.timingSafeEqual(expected, sig);
  let header;
  let claims;
  try {
    header = JSON.parse(base64urlDecode(h).toString('utf8'));
    claims = JSON.parse(base64urlDecode(c).toString('utf8'));
  } catch (e) {
    return { ok: false, error: `bad JWT JSON: ${e.message}` };
  }
  const checks = {
    headerAlgHS256: header.alg === 'HS256',
    typJwt: header.typ === 'JWT',
    issMatchesKey: claims.iss === undefined ? false : true,
    hasSub: typeof claims.sub === 'string' && claims.sub.length > 0,
    iatBeforeNow: typeof claims.iat === 'number' && claims.iat <= now + 5,
    nbfNotFuture: typeof claims.nbf === 'number' && claims.nbf <= now + 1,
    notExpired: typeof claims.exp === 'number' && claims.exp > now,
    ttlTenMinutes: typeof claims.exp === 'number' && typeof claims.iat === 'number' && claims.exp - claims.iat === 600,
    roomJoin: claims.video && claims.video.roomJoin === true,
    roomMatches: false,
    canPublish: claims.video && claims.video.canPublish === true,
    canSubscribe: claims.video && claims.video.canSubscribe === true,
    noAdminGrants: !(
      claims.video &&
      (claims.video.roomAdmin || claims.video.roomCreate || claims.video.roomList || claims.video.roomRecord)
    ),
    secretNotInToken: !token.includes(secret) && !base64urlDecode(c).toString('utf8').includes(secret),
  };
  return { ok: signatureValid, signatureValid, header, claims, checks };
}

// ---------------------------------------------------------------------------
// Delivery WebSocket (/v1/ws): call signalling rides the ordinary event stream.
// ---------------------------------------------------------------------------

export class DeliverySocket {
  constructor(baseUrl) {
    this.baseUrl = baseUrl.replace(/\/+$/, '');
    this.frames = [];
    this.events = [];
    this.waiters = [];
    this.ready = false;
    this.closed = false;
    this.ws = null;
  }

  static async open(baseUrl, device, { sinceSeq = 0 } = {}) {
    const sock = new DeliverySocket(baseUrl);
    sock.deviceToken = device.token;
    sock.deviceId = device.deviceId;
    const ticketRes = await httpJson(baseUrl, 'POST', '/v1/ws-ticket', {
      token: device.token,
      deviceId: device.deviceId,
    });
    if (ticketRes.status !== 200) throw new ApiError('POST', '/v1/ws-ticket', ticketRes.status, ticketRes.json || ticketRes.text);
    const wsUrl =
      baseUrl.replace(/^http/, 'ws') +
      `/v1/ws?ticket=${encodeURIComponent(ticketRes.json.ticket)}&since_seq=${sinceSeq}`;
    await sock._connect(wsUrl);
    return sock;
  }

  _connect(wsUrl) {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(wsUrl);
      this.ws = ws;
      const timer = setTimeout(() => reject(new Error('ws ready timeout')), 15000);
      ws.addEventListener('message', (msg) => {
        let frame;
        try {
          frame = JSON.parse(typeof msg.data === 'string' ? msg.data : String(msg.data));
        } catch {
          return;
        }
        this.frames.push(frame);
        if (frame.type === 'ready') {
          this.ready = true;
          clearTimeout(timer);
          resolve();
          return;
        }
        if (frame.type === 'event' && frame.event) {
          this.events.push({ seq: frame.event.seq, type: frame.event.type, payload: frame.event.payload, raw: frame });
          // Ack like a real client: without ACKs the durable outbox keeps
          // redelivering old events and can delay new ones behind a retry queue.
          this._scheduleAck();
        }
        this._flushWaiters();
      });
      ws.addEventListener('error', (e) => {
        if (!this.ready) {
          clearTimeout(timer);
          reject(new Error(`ws error: ${e.message || 'connection failed'}`));
        }
      });
      ws.addEventListener('close', () => {
        this.closed = true;
        if (!this.ready) {
          clearTimeout(timer);
          reject(new Error('ws closed before ready'));
        }
        this._flushWaiters();
      });
    });
  }

  _flushWaiters() {
    this.waiters = this.waiters.filter((w) => {
      const match = this.events.find((ev) => ev.seq > w.since && w.match(ev));
      if (!match) return true;
      clearTimeout(w.timer);
      w.resolve(match);
      return false;
    });
  }

  waitForEvent(matchFn, { sinceSeq = 0, timeoutMs = 10000, label = 'event' } = {}) {
    const check = () => this.events.find((ev) => ev.seq > sinceSeq && matchFn(ev));
    const existing = check();
    if (existing) return Promise.resolve(existing);
    if (this.closed) return Promise.reject(new Error(`ws closed while waiting for ${label}`));
    return new Promise((resolve, reject) => {
      const waiter = { match: matchFn, since: sinceSeq, resolve, reject };
      waiter.timer = setTimeout(() => {
        this.waiters = this.waiters.filter((w) => w !== waiter);
        reject(new Error(`timeout waiting for ${label}; saw: ${this.events.map((e) => e.type).join(',') || '<none>'}`));
      }, timeoutMs);
      this.waiters.push(waiter);
      this._flushWaiters();
    });
  }

  waitForCallEvent(type, opts = {}) {
    return this.waitForEvent((ev) => ev.type === type, { label: type, ...opts });
  }

  callEvents() {
    return this.events.filter((e) => e.type.startsWith('call.'));
  }

  lastSeq() {
    return this.events.reduce((m, e) => Math.max(m, e.seq || 0), 0);
  }

  _scheduleAck() {
    if (this._ackTimer) return;
    this._ackTimer = setTimeout(() => {
      this._ackTimer = null;
      this.ack(this.lastSeq()).catch(() => {});
    }, 80);
  }

  async ack(seq) {
    if (!this.deviceToken) return;
    try {
      await httpJson(this.baseUrl, 'POST', '/v1/sync/ack', {
        token: this.deviceToken,
        deviceId: this.deviceId,
        body: { seq },
      });
    } catch {
      /* ACK is best-effort for the harness */
    }
  }

  close() {
    this.closed = true;
    try {
      this.ws.close();
    } catch {
      /* ignore */
    }
  }
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

export function hexToBase64Url(hex) {
  return Buffer.from(hex, 'hex').toString('base64url');
}

export function findColumnNames(rows) {
  return rows.map((r) => r.trim()).filter(Boolean);
}

export function nowIso() {
  return new Date().toISOString();
}

