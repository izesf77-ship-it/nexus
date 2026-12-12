// NEXUS two-client call harness (real API + real PostgreSQL + real LiveKit SFU +
// two independent real browser clients).
//
// Run through scripts/calls/e2e-calls.ps1 (Windows) or the CI wrapper; this file
// expects the services to be up and the environment below to be set. It does
// NOT stub media: browser clients run the official livekit-client SDK in
// Chromium/Edge, publish real WebRTC audio/video into a real LiveKit server and
// decode what the peer sent. E2EE keys are derived by the real nexus-crypto MLS
// exporter (scripts/calls/keygen).
//
// Environment:
//   API_URL                 e.g. http://127.0.0.1:18080
//   API_URL_NO_LIVEKIT      optional control API instance with LiveKit env unset
//   LIVEKIT_URL/KEY/SECRET  the real SFU endpoint + the key pair the API signs with
//   MAIL_DIR                NEXUS_EMAIL_FILE_DIR of the API (file mail provider)
//   REPORT_DIR              where logs/report are written
//   NPM_DIR                 directory containing node_modules (playwright-core)
//   WEB_DIR                 browser client assets (default: ./web next to this file)
//   KEYGEN_BIN              nexus-call-keygen binary (optional; E2EE phases need it)
//   PSQL_BIN / PG_DUMP_BIN / PG_DSN   for the no-leak database scan (optional)
//   API_LOG / API_LOG_NO_LIVEKIT / LIVEKIT_LOG   log files for the no-leak scan
//   SKIP_BROWSER=1 / SKIP_LIVEKIT=1 / SKIP_KEYGEN=1   explicit, reported skips
//   BROWSER_PATH            Chromium/Edge executable override
//
// Exit code: 0 = every executed step passed, 1 = at least one failure. Skipped
// phases are reported with their exact blocker and never counted as passes.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import {
  DeliverySocket,
  httpJson,
  loginDevice,
  registerAccount,
  verifyLiveKitJwt,
  hexToBase64Url,
  ulid,
} from './lib/api.mjs';
import {
  launchBrowser,
  newClientPage,
  pageCall,
  sampleMedia,
  snapshot,
  startStaticServer,
  waitForDecodedMedia,
  waitForRemoteTracks,
  waitUntil,
} from './lib/browser.mjs';
import { HarnessReport, SkipPhase, check } from './lib/report.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = process.env.REPO_ROOT || path.resolve(__dirname, '..', '..');
const API_URL = process.env.API_URL || 'http://127.0.0.1:18080';
const API_URL_NO_LIVEKIT = process.env.API_URL_NO_LIVEKIT || '';
const LIVEKIT_URL = process.env.LIVEKIT_URL || 'ws://127.0.0.1:7880';
const LIVEKIT_KEY = process.env.LIVEKIT_KEY || '';
const LIVEKIT_SECRET = process.env.LIVEKIT_SECRET || '';
const MAIL_DIR = process.env.MAIL_DIR || path.join(REPO_ROOT, '.tools', 'call-harness', 'mail');
const REPORT_DIR = process.env.REPORT_DIR || path.join(REPO_ROOT, '.tools', 'call-harness', 'logs');
const WEB_DIR = process.env.WEB_DIR || path.join(__dirname, 'web');
const NPM_DIR = process.env.NPM_DIR || path.join(REPO_ROOT, '.tools', 'call-harness', 'npm');
const KEYGEN_BIN = process.env.KEYGEN_BIN || '';
const PSQL_BIN = process.env.PSQL_BIN || '';
const PG_DUMP_BIN = process.env.PG_DUMP_BIN || '';
const PG_DSN = process.env.PG_DSN || '';
const API_LOG = process.env.API_LOG || '';
const API_LOG_NO_LIVEKIT = process.env.API_LOG_NO_LIVEKIT || '';
const LIVEKIT_LOG = process.env.LIVEKIT_LOG || '';
const SKIP_BROWSER = process.env.SKIP_BROWSER === '1';
const SKIP_LIVEKIT = process.env.SKIP_LIVEKIT === '1';
const SKIP_KEYGEN = process.env.SKIP_KEYGEN === '1';
const RUN_ID = process.env.RUN_ID || crypto.randomBytes(4).toString('hex');
const RING_TIMEOUT_MS = 30000;

const report = new HarnessReport({ logDir: REPORT_DIR, name: 'two-client-calls' });
// The report/log artifacts must never persist credentials or media keys.
if (LIVEKIT_SECRET) report.addRedactionSecret(LIVEKIT_SECRET);
const ctx = {
  report,
  runId: RUN_ID,
  createdCalls: [],
  accounts: {},
  devices: {},
  chatAB: null,
  chatCB: null,
  calls: {},
  secrets: { livekitSecret: LIVEKIT_SECRET, keys: [] },
  media: { server: null, origin: null, browser: null, pages: {}, launchError: null },
};

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

function assertOrThrow(name, condition, details) {
  if (!check(report, name, condition, details)) {
    throw new Error(`assertion failed: ${name}`);
  }
}

async function pageDebug(label) {
  const p = ctx.media.pages[label];
  if (!p) return null;
  try {
    const snap = await snapshot(p.page);
    return {
      summary: snap.summary,
      audioKeys: Object.keys(snap.metrics.audio),
      videoKeys: Object.keys(snap.metrics.video),
      e2ee: snap.e2ee,
      events: snap.events.slice(-25).map((e) => `${e.ev}${e.identity ? ':' + e.identity : ''}${e.enabled !== undefined ? ':' + e.enabled : ''}`),
      consoleTail: p.consoleLog.slice(-25),
    };
  } catch (e) {
    return { error: String(e && e.message ? e.message : e) };
  }
}

async function api(method, urlPath, opts = {}) {
  const res = await httpJson(API_URL, method, urlPath, opts);
  return res;
}

async function createCall(dev, chatId, { kind = 'video', clientCallId = crypto.randomUUID() } = {}) {
  const res = await api('POST', `/v1/chats/${chatId}/calls`, {
    token: dev.token,
    deviceId: dev.deviceId,
    body: { kind, client_call_id: clientCallId },
  });
  if (res.status === 201 && res.json && res.json.call_id) ctx.createdCalls.push(res.json.call_id);
  return res;
}

// Best-effort terminal cleanup so one failed phase cannot leave a live call that
// makes the next phase fail with 409 busy.
async function cleanupLiveCalls() {
  const ids = ctx.createdCalls || [];
  ctx.createdCalls = [];
  for (const callId of ids) {
    try {
      const read = await getCall(ctx.devices.a1, callId);
      if (read.status === 200 && (read.json.status === 'ringing' || read.json.status === 'active')) {
        const ended = await callAction(ctx.devices.a1, callId, 'end');
        if (ended.status !== 200) {
          await callAction(ctx.devices.a1, callId, 'cancel');
        }
        report.step('cleanup: terminated a live call left over from a failed phase', { callId });
      }
    } catch {
      /* best effort */
    }
  }
}

async function acceptCall(dev, callId) {
  return api('POST', `/v1/calls/${callId}/accept`, { token: dev.token, deviceId: dev.deviceId });
}

async function callAction(dev, callId, action, body) {
  return api('POST', `/v1/calls/${callId}/${action}`, { token: dev.token, deviceId: dev.deviceId, body });
}

async function getCall(dev, callId) {
  return api('GET', `/v1/calls/${callId}`, { token: dev.token, deviceId: dev.deviceId });
}

async function history(dev) {
  return api('GET', '/v1/calls/history', { token: dev.token, deviceId: dev.deviceId });
}

// Verify a LiveKit access token returned by the API with the real API secret.
// Returns the decoded claims so callers can assert on room/identity/TTL.
function assertLiveKitToken(label, lk, { device, callId }) {
  assertOrThrow(`${label}: livekit object present`, !!(lk && lk.url && lk.token && lk.room && lk.identity), {
    url: lk && lk.url,
    room: lk && lk.room,
    identity: lk && lk.identity,
    tokenPresent: !!(lk && lk.token),
  });
  assertOrThrow(`${label}: url is the harness SFU`, lk.url === LIVEKIT_URL, { got: lk.url, want: LIVEKIT_URL });
  assertOrThrow(`${label}: room is the call id`, lk.room === callId, { got: lk.room, want: callId });
  assertOrThrow(`${label}: identity is the requesting device`, lk.identity === device.deviceId, {
    got: lk.identity,
    want: device.deviceId,
  });
  const decoded = verifyLiveKitJwt(lk.token, LIVEKIT_SECRET);
  assertOrThrow(`${label}: JWT signature verifies with the API secret`, decoded.signatureValid === true, {
    error: decoded.error,
    headerAlg: decoded.header && decoded.header.alg,
  });
  const claims = decoded.claims || {};
  const grants = claims.video || {};
  assertOrThrow(
    `${label}: claims iss/sub/room/grants/ttl`,
    claims.iss === LIVEKIT_KEY &&
      claims.sub === device.deviceId &&
      grants.room === callId &&
      grants.roomJoin === true &&
      grants.canPublish === true &&
      grants.canSubscribe === true &&
      claims.exp - claims.iat === 600,
    {
      issMatchesKey: claims.iss === LIVEKIT_KEY,
      subMatchesDevice: claims.sub === device.deviceId,
      room: grants.room,
      grants,
      ttlSeconds: claims.exp - claims.iat,
    },
  );
  const nowSec = Date.now() / 1000;
  assertOrThrow(
    `${label}: token is currently valid (iat/nbf/exp)`,
    claims.iat <= nowSec + 5 && claims.nbf <= nowSec + 1 && claims.exp > nowSec,
    { iat: claims.iat, nbf: claims.nbf, exp: claims.exp, now: Math.floor(nowSec) },
  );
  const adminGrants = ['roomAdmin', 'roomCreate', 'roomList', 'roomRecord'].filter((g) => grants[g]);
  assertOrThrow(`${label}: no admin grants in token`, adminGrants.length === 0, { adminGrants });
  const wrongSecret = verifyLiveKitJwt(lk.token, LIVEKIT_SECRET + '-wrong');
  assertOrThrow(`${label}: token is rejected with a wrong secret`, wrongSecret.signatureValid === false);
  assertOrThrow(`${label}: API secret is not inside the token`, !lk.token.includes(LIVEKIT_SECRET));
  const expiresAtMs = Date.parse(lk.expires_at);
  assertOrThrow(`${label}: expires_at matches the JWT exp`, Math.abs(expiresAtMs / 1000 - claims.exp) < 1, {
    expiresAt: lk.expires_at,
    exp: claims.exp,
  });
  return { decoded, claims };
}

function assertCallPayload(label, payload) {
  const text = JSON.stringify(payload || {});
  assertOrThrow(`${label}: event carries no LiveKit credentials`, !('livekit' in (payload || {})) && !text.includes('eyJ'), {
    keys: Object.keys(payload || {}),
  });
  assertOrThrow(`${label}: event carries no LiveKit API secret`, !LIVEKIT_SECRET || !text.includes(LIVEKIT_SECRET));
}

async function startMediaEnv() {
  if (SKIP_BROWSER) {
    throw new SkipPhase(
      'browser media phases skipped: SKIP_BROWSER=1 (CI/device runner must provide Chromium/Edge; set BROWSER_PATH or install playwright-core)',
    );
  }
  if (ctx.media.launchError) throw new SkipPhase(`browser unavailable: ${ctx.media.launchError}`);
  if (!ctx.media.server) {
    ctx.media.server = await startStaticServer(WEB_DIR);
    ctx.media.origin = ctx.media.server.origin;
    report.step('static browser-client server started', { origin: ctx.media.origin, webDir: WEB_DIR });
  }
  if (!ctx.media.browser) {
    try {
      const launched = await launchBrowser();
      ctx.media.browser = launched.browser;
      report.step('real headless browser launched', {
        executable: launched.executablePath,
        engine: 'Chromium (playwright-core)',
        fakeMediaDevices: '--use-fake-device-for-media-stream',
      });
    } catch (e) {
      ctx.media.launchError = String(e && e.message ? e.message : e);
      throw new SkipPhase(`browser unavailable: ${ctx.media.launchError}`);
    }
  }
}

async function ensurePage(label) {
  if (!ctx.media.pages[label]) {
    ctx.media.pages[label] = await newClientPage(ctx.media.browser, ctx.media.origin, label);
  }
  return ctx.media.pages[label];
}

async function disconnectPage(label) {
  const p = ctx.media.pages[label];
  if (!p) return;
  try {
    await pageCall(p.page, 'disconnect');
  } catch {
    /* already disconnected */
  }
}

function runKeygen(groupId, callId, wrongCallId) {
  if (SKIP_KEYGEN) throw new SkipPhase('MLS-derived E2EE key skipped: SKIP_KEYGEN=1');
  if (!KEYGEN_BIN || !fs.existsSync(KEYGEN_BIN)) {
    throw new SkipPhase(
      `MLS-derived E2EE key unavailable: KEYGEN_BIN not found (${KEYGEN_BIN || '<unset>'}); ` +
        'build scripts/calls/keygen with a Rust toolchain to run the E2EE phases',
    );
  }
  return new Promise((resolve, reject) => {
    execFile(KEYGEN_BIN, [groupId, callId, wrongCallId], { timeout: 60000 }, (err, stdout, stderr) => {
      if (err) {
        reject(new Error(`nexus-call-keygen failed: ${err.message} ${stderr || ''}`));
        return;
      }
      const line = stdout.trim().split(/\r?\n/).filter(Boolean).pop();
      let parsed;
      try {
        parsed = JSON.parse(line);
      } catch (e) {
        reject(new Error(`nexus-call-keygen output is not JSON: ${stdout.slice(0, 400)}`));
        return;
      }
      resolve(parsed);
    });
  });
}

function keygenEvidence(kg) {
  report.step('MLS call key derived by the real crypto core', {
    epoch: kg.epoch,
    rosterDigest: kg.roster_digest,
    keysEqual: kg.keys_equal,
    envelopeBytes: kg.envelope_bytes,
    envelopeAccepted: kg.envelope_accepted,
    keysDistinctForOtherCall: kg.keys_distinct,
    // Deliberately only key *lengths*/identity of material, never the bytes.
    keyLengthBytes: kg.key_a.length / 2,
  });
  ctx.secrets.keys.push(kg.key_a, kg.key_b, kg.wrong_key);
  for (const k of [kg.key_a, kg.key_b, kg.wrong_key]) {
    report.addRedactionSecret(k);
    report.addRedactionSecret(hexToBase64Url(k));
  }
}

// ---------------------------------------------------------------------------
// Phase 1: environment
// ---------------------------------------------------------------------------

async function phaseEnvironment() {
  const health = await api('GET', '/healthz');
  assertOrThrow('API /healthz answers 200', health.status === 200, { status: health.status, body: health.json });
  const livekitReachable = !SKIP_LIVEKIT;
  report.step('target services', {
    api: API_URL,
    apiNoLivekit: API_URL_NO_LIVEKIT || null,
    livekitUrl: LIVEKIT_URL,
    livekitApiKeyPresent: !!LIVEKIT_KEY,
    livekitApiSecretPresent: !!LIVEKIT_SECRET,
    mailDir: MAIL_DIR,
    reportDir: REPORT_DIR,
    repoGitSha: process.env.GIT_SHA || 'unknown',
    node: process.version,
    executedAt: new Date().toISOString(),
  });
  if (SKIP_LIVEKIT) {
    report.blocker('SKIP_LIVEKIT=1: no LiveKit server; media/token-enforcement phases will be skipped (token issuance is still tested)');
  } else {
    report.step('LiveKit rollout assumption', { reachable: livekitReachable, url: LIVEKIT_URL });
  }
  if (SKIP_BROWSER) report.blocker('SKIP_BROWSER=1: real two-client media phases will be skipped (browser runner missing)');
}

// ---------------------------------------------------------------------------
// Phase 2: accounts, devices, direct chats
// ---------------------------------------------------------------------------

async function phaseAccounts() {
  // Usernames must match ^[a-z][a-z0-9_]{4,31}$: a short random suffix keeps
  // repeated runs on a reused database from colliding.
  const suffix = crypto.randomBytes(5).toString('hex');
  ctx.accountSuffix = suffix;
  ctx.accounts.a = await registerAccount(API_URL, MAIL_DIR, `qaalice${suffix}`);
  ctx.accounts.b = await registerAccount(API_URL, MAIL_DIR, `qabob${suffix}`);
  ctx.accounts.c = await registerAccount(API_URL, MAIL_DIR, `qacarol${suffix}`);
  report.step('three accounts registered through the real email-verified API flow', {
    a: ctx.accounts.a.userId,
    b: ctx.accounts.b.userId,
    c: ctx.accounts.c.userId,
  });
  ctx.devices.a1 = await loginDevice(API_URL, ctx.accounts.a, 'Alice iPhone (harness)');
  ctx.devices.b1 = await loginDevice(API_URL, ctx.accounts.b, 'Bob Android (harness)');
  ctx.devices.c1 = await loginDevice(API_URL, ctx.accounts.c, 'Carol iPhone (harness)');
  assertOrThrow('device sessions issued for three independent devices', ctx.devices.a1.token && ctx.devices.b1.token && ctx.devices.c1.token);
  const chat = await api('POST', '/v1/chats/direct', {
    token: ctx.devices.a1.token,
    deviceId: ctx.devices.a1.deviceId,
    body: { peer_id: ctx.accounts.b.userId },
  });
  assertOrThrow('direct chat A<->B created', chat.status === 200 && chat.json && chat.json.type === 'direct', {
    status: chat.status,
    chatId: chat.json && chat.json.id,
  });
  ctx.chatAB = chat.json.id;
  const chatCB = await api('POST', '/v1/chats/direct', {
    token: ctx.devices.c1.token,
    deviceId: ctx.devices.c1.deviceId,
    body: { peer_id: ctx.accounts.b.userId },
  });
  assertOrThrow('direct chat C<->B created (for busy/authorization negatives)', chatCB.status === 200, { status: chatCB.status });
  ctx.chatCB = chatCB.json.id;
  report.step('direct chats ready', { ab: ctx.chatAB, cb: ctx.chatCB });
}

// ---------------------------------------------------------------------------
// Phase 3: calls fail closed without LiveKit configuration
// ---------------------------------------------------------------------------

// The orchestrator runs scripts/calls/no-livekit-check.mjs against a SECOND API
// process whose livekit env is unset (own database, so no shared dispatcher).
// Here we fold its JSON result into the main report.
async function phaseNoLiveKit() {
  const resultFile = process.env.NOLK_RESULT || '';
  if (!resultFile || !fs.existsSync(resultFile)) {
    throw new SkipPhase(
      'no no-livekit control run was provided (NOLK_RESULT missing): the 503 livekit_unavailable path ' +
        'is covered by internal/mvp/calls_test.go but not by this harness run',
    );
  }
  const result = JSON.parse(fs.readFileSync(resultFile, 'utf8'));
  for (const s of result.steps || []) {
    assertOrThrow(s.name, s.ok === true, s.details || {});
  }
  assertOrThrow('the no-LiveKit API process refused to create the call end to end', result.ok === true, {
    api: result.api,
    error: result.error,
  });
}

// ---------------------------------------------------------------------------
// Phase 4: signalling lifecycle, token claims, authorization, idempotency
// ---------------------------------------------------------------------------

async function phaseSignalling() {
  const wsA = await DeliverySocket.open(API_URL, ctx.devices.a1);
  const wsB = await DeliverySocket.open(API_URL, ctx.devices.b1);
  ctx.ws = { a: wsA, b: wsB };
  report.step('delivery WebSockets ready for both devices', { deviceA: ctx.devices.a1.deviceId, deviceB: ctx.devices.b1.deviceId });

  const clientCallId = crypto.randomUUID();
  const created = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'video', clientCallId });
  assertOrThrow('call create returns 201', created.status === 201, { status: created.status, body: created.text.slice(0, 400) });
  const call1 = created.json;
  ctx.calls.call1 = call1.call_id;
  assertOrThrow('call is ringing and bound to the direct chat', call1.status === 'ringing' && call1.chat_id === ctx.chatAB, {
    status: call1.status,
    chatId: call1.chat_id,
  });
  assertOrThrow('call initiator/kind/participants are correct', call1.initiator_id === ctx.accounts.a.userId && call1.kind === 'video' && call1.peer && call1.peer.id === ctx.accounts.b.userId, {
    initiator: call1.initiator_id,
    kind: call1.kind,
    peer: call1.peer && call1.peer.id,
  });
  assertOrThrow('ringing call exposes ring_expires_at', !!call1.ring_expires_at, { ringExpiresAt: call1.ring_expires_at });
  const createToken = assertLiveKitToken('create', call1.livekit, { device: ctx.devices.a1, callId: ctx.calls.call1 });
  report.step('caller token claims verified (HS256 with the real API secret)', {
    sub: createToken.claims.sub,
    room: createToken.claims.video.room,
    ttlSeconds: createToken.claims.exp - createToken.claims.iat,
  });

  // The callee device learns about the call over the real delivery socket.
  const invite = await wsB.waitForCallEvent('call.invite', { timeoutMs: 15000 });
  assertOrThrow('callee receives call.invite over the real WebSocket', true, { seq: invite.seq });
  assertOrThrow('invite payload matches the created call', invite.payload.call_id === ctx.calls.call1 && invite.payload.status === 'ringing' && invite.payload.actor_id === ctx.accounts.a.userId, {
    callId: invite.payload.call_id,
    status: invite.payload.status,
    actorId: invite.payload.actor_id,
  });
  assertCallPayload('invite', invite.payload);

  // Idempotency: replaying the same client_call_id must not ring a second time.
  const replay = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'video', clientCallId });
  assertOrThrow('idempotent replay returns 200 duplicate of the same call', replay.status === 200 && replay.json && replay.json.duplicate === true && replay.json.call_id === ctx.calls.call1, {
    status: replay.status,
    duplicate: replay.json && replay.json.duplicate,
    callId: replay.json && replay.json.call_id,
  });
  assertOrThrow('replay still returns fresh caller credentials', !!(replay.json && replay.json.livekit));
  await new Promise((r) => setTimeout(r, 600));
  const invites = wsB.callEvents().filter((e) => e.type === 'call.invite' && e.payload.call_id === ctx.calls.call1);
  assertOrThrow('replay did not queue a second invite', invites.length === 1, { invites: invites.length });

  // Busy: caller already live, and callee already ringing.
  const busyCaller = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'audio' });
  assertOrThrow('second call by the same caller -> 409 busy', busyCaller.status === 409 && busyCaller.json && busyCaller.json.code === 'busy', {
    status: busyCaller.status,
    code: busyCaller.json && busyCaller.json.code,
  });
  const busyCallee = await createCall(ctx.devices.c1, ctx.chatCB, { kind: 'audio' });
  assertOrThrow('call to an already-ringing account -> 409 busy', busyCallee.status === 409 && busyCallee.json && busyCallee.json.code === 'busy', {
    status: busyCallee.status,
    code: busyCallee.json && busyCallee.json.code,
  });
  const cHistory = await history(ctx.devices.c1);
  assertOrThrow('busy attempt is recorded in the caller history as metadata only', cHistory.status === 200 && (cHistory.json.calls || []).some((c) => c.status === 'busy'), {
    statuses: (cHistory.json && cHistory.json.calls ? cHistory.json.calls : []).map((c) => c.status),
  });

  // Only the invited callee may accept.
  const acceptByInitiator = await acceptCall(ctx.devices.a1, ctx.calls.call1);
  assertOrThrow('initiator cannot accept its own call (403)', acceptByInitiator.status === 403, { status: acceptByInitiator.status });
  // Observed behaviour (internal/mvp/calls.go AcceptCall): a non-participant is
  // answered 404 not_found, not 403, so call existence is not leaked. That is
  // stricter than the example table in docs/calls/ARCHITECTURE.md В§4.
  const acceptByThirdParty = await acceptCall(ctx.devices.c1, ctx.calls.call1);
  assertOrThrow('third party cannot accept the call (404, no existence leak)', acceptByThirdParty.status === 404, {
    status: acceptByThirdParty.status,
    code: acceptByThirdParty.json && acceptByThirdParty.json.code,
    docNote: 'docs/calls/ARCHITECTURE.md says 403 here; implementation returns 404 (privacy-preserving), recorded by the harness',
  });

  const accepted = await acceptCall(ctx.devices.b1, ctx.calls.call1);
  assertOrThrow('callee accept returns 200 active', accepted.status === 200 && accepted.json.status === 'active' && !!accepted.json.answered_at, {
    status: accepted.status,
    callStatus: accepted.json && accepted.json.status,
  });
  const acceptToken = assertLiveKitToken('accept', accepted.json.livekit, { device: ctx.devices.b1, callId: ctx.calls.call1 });
  report.step('callee token claims verified', {
    sub: acceptToken.claims.sub,
    room: acceptToken.claims.video.room,
    ttlSeconds: acceptToken.claims.exp - acceptToken.claims.iat,
  });
  const acceptEvent = await wsA.waitForCallEvent('call.accept', { timeoutMs: 15000 });
  assertOrThrow('caller receives call.accept over the real WebSocket', acceptEvent.payload.call_id === ctx.calls.call1 && acceptEvent.payload.actor_id === ctx.accounts.b.userId, {
    callId: acceptEvent.payload.call_id,
    actorId: acceptEvent.payload.actor_id,
  });
  assertCallPayload('accept', acceptEvent.payload);

  const acceptReplay = await acceptCall(ctx.devices.b1, ctx.calls.call1);
  assertOrThrow('accept replay is idempotent (200 active)', acceptReplay.status === 200 && acceptReplay.json.status === 'active', {
    status: acceptReplay.status,
  });

  const callRead = await getCall(ctx.devices.a1, ctx.calls.call1);
  assertOrThrow('participant GET returns the live call', callRead.status === 200 && callRead.json.call_id === ctx.calls.call1, {
    status: callRead.status,
  });
  // Wait a second so a freshly minted token has a distinguishable iat.
  await new Promise((r) => setTimeout(r, 1100));
  const refreshed = await getCall(ctx.devices.a1, ctx.calls.call1);
  assertOrThrow('GET /v1/calls/{id} mints a fresh rejoin token for the caller', refreshed.status === 200 && refreshed.json.livekit && refreshed.json.livekit.identity === ctx.devices.a1.deviceId, {
    status: refreshed.status,
    identity: refreshed.json && refreshed.json.livekit && refreshed.json.livekit.identity,
  });
  const refreshedToken = assertLiveKitToken('rejoin', refreshed.json.livekit, { device: ctx.devices.a1, callId: ctx.calls.call1 });
  assertOrThrow('rejoin token is a new token (fresh iat)', refreshedToken.decoded.claims.iat > createToken.claims.iat, {
    createIat: createToken.claims.iat,
    rejoinIat: refreshedToken.decoded.claims.iat,
  });
  const callReadThird = await getCall(ctx.devices.c1, ctx.calls.call1);
  assertOrThrow('non-participant cannot read the call (404, no existence leak)', callReadThird.status === 404, {
    status: callReadThird.status,
    code: callReadThird.json && callReadThird.json.code,
  });
  const aHistory = await history(ctx.devices.a1);
  const historyEntry = (aHistory.json.calls || []).find((c) => c.call_id === ctx.calls.call1);
  assertOrThrow('history contains the call without LiveKit credentials', aHistory.status === 200 && !!historyEntry && !('livekit' in historyEntry), {
    found: !!historyEntry,
    historyStatus: historyEntry && historyEntry.status,
  });

  // End: either participant may hang up; signal both sides; replay is idempotent.
  const ended = await callAction(ctx.devices.a1, ctx.calls.call1, 'end');
  assertOrThrow('end returns 200 ended/hangup', ended.status === 200 && ended.json.status === 'ended' && ended.json.end_reason === 'hangup', {
    status: ended.status,
    callStatus: ended.json && ended.json.status,
    endReason: ended.json && ended.json.end_reason,
  });
  // call.end goes to every device except the one that ended the call: only the
  // callee's socket must receive it here (the caller ended it from its own device).
  const endForB = await wsB.waitForCallEvent('call.end', { timeoutMs: 15000 });
  assertOrThrow('callee receives call.end over the real WebSocket', endForB.type === 'call.end', { seq: endForB.seq });
  assertCallPayload('end', endForB.payload);
  const endReplay = await callAction(ctx.devices.b1, ctx.calls.call1, 'end');
  assertOrThrow('end replay is idempotent (200 ended)', endReplay.status === 200 && endReplay.json.status === 'ended');
  const afterEnd = await getCall(ctx.devices.a1, ctx.calls.call1);
  assertOrThrow('ended call no longer mints join credentials', afterEnd.status === 200 && !('livekit' in afterEnd.json), {
    hasLivekit: 'livekit' in (afterEnd.json || {}),
  });
  const aHistoryEnded = await history(ctx.devices.a1);
  const endedEntry = (aHistoryEnded.json.calls || []).find((c) => c.call_id === ctx.calls.call1);
  assertOrThrow('history shows the ended call (metadata only)', !!endedEntry && endedEntry.status === 'ended' && endedEntry.end_reason === 'hangup');

  wsA.close();
  wsB.close();
  ctx.ws = null;
}

// ---------------------------------------------------------------------------
// Phase 5: two real clients, real media publish/subscribe (no E2EE yet)
// ---------------------------------------------------------------------------

async function phaseMediaPlain() {
  if (SKIP_LIVEKIT) throw new SkipPhase('media skipped: SKIP_LIVEKIT=1 (no real LiveKit SFU in this run)');
  await startMediaEnv();
  const created = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'video' });
  assertOrThrow('media call created', created.status === 201, { status: created.status });
  const callId = created.json.call_id;
  ctx.calls.callMediaPlain = callId;
  const tokenA = assertLiveKitToken('media call caller', created.json.livekit, { device: ctx.devices.a1, callId }).decoded.claims;
  const accepted = await acceptCall(ctx.devices.b1, callId);
  assertOrThrow('media call accepted', accepted.status === 200, { status: accepted.status });
  const tokenB = assertLiveKitToken('media call callee', accepted.json.livekit, { device: ctx.devices.b1, callId }).decoded.claims;

  const pageA = await ensurePage('mediaA');
  const pageB = await ensurePage('mediaB');
  const sumA = await pageCall(pageA.page, 'joinPlain', { url: LIVEKIT_URL, token: created.json.livekit.token });
  const sumB = await pageCall(pageB.page, 'joinPlain', { url: LIVEKIT_URL, token: accepted.json.livekit.token });
  assertOrThrow('two independent clients are connected to the LiveKit room', sumA.state === 'connected' && sumB.state === 'connected', {
    a: sumA.state,
    b: sumB.state,
  });
  assertOrThrow('clients are distinct LiveKit participants (per-device identity)', sumA.localIdentity === ctx.devices.a1.deviceId && sumB.localIdentity === ctx.devices.b1.deviceId, {
    a: sumA.localIdentity,
    b: sumB.localIdentity,
  });
  const publishedA = await pageCall(pageA.page, 'publish', { audio: true, video: true });
  const publishedB = await pageCall(pageB.page, 'publish', { audio: true, video: true });
  report.step('both clients published real audio+video tracks', { a: publishedA, b: publishedB });
  await new Promise((r) => setTimeout(r, 1000));
  try {
    await waitForRemoteTracks(pageA.page);
    await waitForRemoteTracks(pageB.page);
    await waitForDecodedMedia(pageA.page);
    await waitForDecodedMedia(pageB.page);
  } catch (e) {
    report.step('media wait failed: page diagnostics', { a: await pageDebug('mediaA'), b: await pageDebug('mediaB') });
    throw e;
  }
  const media = { a: await sampleMedia(pageA.page, { durationMs: 3000 }), b: await sampleMedia(pageB.page, { durationMs: 3000 }) };
  ctx.media.plain = media;
  const remoteA = sumB.localIdentity; // A's remote is B
  const remoteB = sumA.localIdentity;
  const aAudio = media.a.audio[remoteA] || {};
  const aVideo = media.a.video[remoteA] || {};
  const bAudio = media.b.audio[remoteB] || {};
  const bVideo = media.b.video[remoteB] || {};
  assertOrThrow('client A decodes the peer audio track (non-silent RMS)', (aAudio.maxMeanRms || 0) > 0.01, { audio: aAudio });
  assertOrThrow('client B decodes the peer audio track (non-silent RMS)', (bAudio.maxMeanRms || 0) > 0.01, { audio: bAudio });
  assertOrThrow('client A decodes the peer video track (non-black frames)', (aVideo.nonBlackFrames || 0) > 5 && (aVideo.frames || 0) > 5, { video: aVideo });
  assertOrThrow('client B decodes the peer video track (non-black frames)', (bVideo.nonBlackFrames || 0) > 5 && (bVideo.frames || 0) > 5, { video: bVideo });
  const snapA = await snapshot(pageA.page);
  const snapB = await snapshot(pageB.page);
  const pA = (snapA.summary.participants || []).find((p) => p.identity === remoteA) || { tracks: [] };
  const pB = (snapB.summary.participants || []).find((p) => p.identity === remoteB) || { tracks: [] };
  const kindsA = pA.tracks.map((t) => `${t.kind}:${t.subscribed}`).sort();
  const kindsB = pB.tracks.map((t) => `${t.kind}:${t.subscribed}`).sort();
  assertOrThrow('each side subscribes to exactly one audio and one video track', kindsA.join(',') === 'audio:true,video:true' && kindsB.join(',') === 'audio:true,video:true', {
    tracksA: kindsA,
    tracksB: kindsB,
  });
  assertOrThrow(
    'plain media run has E2EE disabled on both clients (control for the E2EE phase)',
    snapA.e2ee.localE2EE === false && snapB.e2ee.localE2EE === false,
    { a: snapA.e2ee, b: snapB.e2ee },
  );
  report.step('media measurements (plain WebRTC, decoded output)', {
    a: { audio: aAudio, video: aVideo },
    b: { audio: bAudio, video: bVideo },
    browserConsole: [...pageA.consoleLog.slice(-5), ...pageB.consoleLog.slice(-5)],
  });

  await callAction(ctx.devices.a1, callId, 'end');
  await disconnectPage('mediaA');
  await disconnectPage('mediaB');
}

// ---------------------------------------------------------------------------
// Phase 6: E2EE with two independently MLS-derived (equal) call keys
// ---------------------------------------------------------------------------

async function phaseE2EE() {
  if (SKIP_LIVEKIT) throw new SkipPhase('E2EE media skipped: SKIP_LIVEKIT=1 (no real LiveKit SFU in this run)');
  await startMediaEnv();
  const created = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'video' });
  assertOrThrow('E2EE call created', created.status === 201, { status: created.status });
  const callId = created.json.call_id;
  ctx.calls.callE2EE = callId;
  const accepted = await acceptCall(ctx.devices.b1, callId);
  assertOrThrow('E2EE call accepted', accepted.status === 200);
  assertLiveKitToken('e2ee call caller', created.json.livekit, { device: ctx.devices.a1, callId });
  assertLiveKitToken('e2ee call callee', accepted.json.livekit, { device: ctx.devices.b1, callId });

  const kg = await runKeygen(ctx.chatAB, callId, `${callId}-wrong`);
  keygenEvidence(kg);
  assertOrThrow('both MLS clients derive the same 32-byte call key', kg.keys_equal === true && kg.key_a === kg.key_b, {
    keysEqual: kg.keys_equal,
    epoch: kg.epoch,
  });
  assertOrThrow('peer accepts the MLS call-key confirmation envelope', kg.envelope_accepted === true);
  const keyA = hexToBase64Url(kg.key_a); // Base64URL(no padding), docs/calls/E2EE.md Р’В§7.2
  const keyB = hexToBase64Url(kg.key_b);
  ctx.secrets.e2ee = { keyA, keyB, wrong: hexToBase64Url(kg.wrong_key), hexA: kg.key_a, hexB: kg.key_b };
  assertOrThrow('each participant gets the key its own MLS state derived (byte-equal)', keyA === keyB);

  const pageA = await ensurePage('e2eeA');
  const pageB = await ensurePage('e2eeB');
  await pageCall(pageA.page, 'join', { url: LIVEKIT_URL, token: created.json.livekit.token, keyB64: keyA, e2ee: true });
  await pageCall(pageB.page, 'join', { url: LIVEKIT_URL, token: accepted.json.livekit.token, keyB64: keyB, e2ee: true });
  await pageCall(pageA.page, 'publish', { audio: true, video: true });
  await pageCall(pageB.page, 'publish', { audio: true, video: true });
  try {
    await waitForRemoteTracks(pageA.page);
    await waitForRemoteTracks(pageB.page);
    await waitForE2EEActive(pageA.page, ctx.devices.b1.deviceId);
    await waitForE2EEActive(pageB.page, ctx.devices.a1.deviceId);
    await waitForDecodedMedia(pageA.page);
    await waitForDecodedMedia(pageB.page);
  } catch (e) {
    report.step('E2EE wait failed: page diagnostics', { a: await pageDebug('e2eeA'), b: await pageDebug('e2eeB') });
    throw e;
  }
  const media = { a: await sampleMedia(pageA.page, { durationMs: 3000 }), b: await sampleMedia(pageB.page, { durationMs: 3000 }) };
  ctx.media.e2ee = media;
  const remoteA = ctx.devices.b1.deviceId;
  const remoteB = ctx.devices.a1.deviceId;
  const aAudio = media.a.audio[remoteA] || {};
  const aVideo = media.a.video[remoteA] || {};
  const bAudio = media.b.audio[remoteB] || {};
  const bVideo = media.b.video[remoteB] || {};
  assertOrThrow('E2EE: A decrypts B audio (same MLS key both sides)', (aAudio.maxMeanRms || 0) > 0.01, { audio: aAudio });
  assertOrThrow('E2EE: B decrypts A audio (same MLS key both sides)', (bAudio.maxMeanRms || 0) > 0.01, { audio: bAudio });
  assertOrThrow('E2EE: A decrypts B video', (aVideo.nonBlackFrames || 0) > 5 && (aVideo.frames || 0) > 5, { video: aVideo });
  assertOrThrow('E2EE: B decrypts A video', (bVideo.nonBlackFrames || 0) > 5 && (bVideo.frames || 0) > 5, { video: bVideo });
  const snapA = await snapshot(pageA.page);
  const snapB = await snapshot(pageB.page);
  assertOrThrow('both clients report E2EE enabled', snapA.e2ee.localE2EE === true && snapB.e2ee.localE2EE === true, {
    a: snapA.e2ee,
    b: snapB.e2ee,
  });
  const encErrors = [...snapA.events, ...snapB.events].filter((e) => e.ev === 'EncryptionError');
  assertOrThrow('no encryption error is reported with equal keys', encErrors.length === 0, { encryptionErrors: encErrors });
  const keyLeaks = findKeyOnWire(pageA, pageB, ctx.secrets.e2ee);
  assertOrThrow('the E2EE key never appears in any HTTP request body/URL (server cannot see it)', keyLeaks.length === 0, {
    networkRequests: pageA.requests.length + pageB.requests.length,
    leaks: keyLeaks,
  });
  report.step('E2EE media measurements (insertable-streams frame cryptor active)', {
    epoch: kg.epoch,
    rosterDigest: kg.roster_digest,
    a: { audio: aAudio, video: aVideo },
    b: { audio: bAudio, video: bVideo },
    e2eeStates: { a: snapA.e2ee, b: snapB.e2ee },
  });

  await callAction(ctx.devices.a1, callId, 'end');
  await disconnectPage('e2eeA');
  await disconnectPage('e2eeB');
}

function findKeyOnWire(pageA, pageB, material) {
  const needles = [material.keyA, material.keyB, material.hexA, material.hexB];
  const leaks = [];
  for (const [label, client] of [['A', pageA], ['B', pageB]]) {
    for (const req of client.requests) {
      const haystack = `${req.url}\n${req.postData || ''}`;
      for (const needle of needles) {
        if (needle && haystack.includes(needle)) leaks.push({ page: label, method: req.method, url: req.url.slice(0, 160) });
      }
    }
  }
  return leaks;
}

// LiveKit reports the remote participant's encryption flag once that participant
// publishes encrypted tracks, so this wait runs *after* publish.
async function waitForE2EEActive(page, remoteIdentity, { timeoutMs = 20000 } = {}) {
  await waitUntil(
    page,
    (remote) => {
      const s = window.__h.e2eeStatus();
      const summary = window.__h.summary();
      const remoteParticipant = summary.participants.find((p) => p.identity === remote);
      return (
        s.localE2EE === true &&
        (s.participants[remote] === true || (remoteParticipant && remoteParticipant.isEncrypted === true))
      );
    },
    { timeoutMs, arg: remoteIdentity },
  );
}

// ---------------------------------------------------------------------------
// Phase 7: wrong key fails closed, then a reconnect with the right key recovers
// ---------------------------------------------------------------------------

async function phaseWrongKeyAndReconnect() {
  if (SKIP_LIVEKIT) throw new SkipPhase('wrong-key/reconnect media skipped: SKIP_LIVEKIT=1');
  await startMediaEnv();
  const created = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'video' });
  assertOrThrow('wrong-key call created', created.status === 201);
  const callId = created.json.call_id;
  ctx.calls.callWrongKey = callId;
  const accepted = await acceptCall(ctx.devices.b1, callId);
  assertOrThrow('wrong-key call accepted', accepted.status === 200);
  assertLiveKitToken('wrong-key call caller', created.json.livekit, { device: ctx.devices.a1, callId });
  assertLiveKitToken('wrong-key call callee', accepted.json.livekit, { device: ctx.devices.b1, callId });

  const kg = await runKeygen(ctx.chatAB, callId, `${callId}-other`);
  keygenEvidence(kg);
  assertOrThrow('real MLS key derived for the wrong-key test call', kg.keys_equal === true && kg.key_a === kg.key_b);
  const correctKeyA = hexToBase64Url(kg.key_a);
  const wrongKey = hexToBase64Url(kg.wrong_key);
  ctx.secrets.wrongKeyTest = { correct: correctKeyA, wrong: wrongKey, hexWrong: kg.wrong_key };
  assertOrThrow('the wrong-call key is byte-different from the correct call key', kg.wrong_key !== kg.key_a);

  const pageA = await ensurePage('wrongA');
  const pageB = await ensurePage('wrongB');
  // A uses its correct key, B uses a legitimately derived key for ANOTHER call:
  // both clients have E2EE enabled, but the keys differ.
  await pageCall(pageA.page, 'join', { url: LIVEKIT_URL, token: created.json.livekit.token, keyB64: correctKeyA, e2ee: true });
  await pageCall(pageB.page, 'join', { url: LIVEKIT_URL, token: accepted.json.livekit.token, keyB64: wrongKey, e2ee: true });
  await pageCall(pageA.page, 'publish', { audio: true, video: true });
  await pageCall(pageB.page, 'publish', { audio: true, video: true });
  try {
    await waitForRemoteTracks(pageA.page);
    await waitForRemoteTracks(pageB.page);
    await waitForE2EEActive(pageA.page, ctx.devices.b1.deviceId);
    await waitForE2EEActive(pageB.page, ctx.devices.a1.deviceId);
  } catch (e) {
    report.step('E2EE wait failed: page diagnostics', { a: await pageDebug('e2eeA'), b: await pageDebug('e2eeB') });
    throw e;
  }
  const failed = { a: await sampleMedia(pageA.page, { durationMs: 3500 }), b: await sampleMedia(pageB.page, { durationMs: 3500 }) };
  ctx.media.wrongKey = failed;
  const failAAudio = failed.a.audio[ctx.devices.b1.deviceId] || {};
  const failAVideo = failed.a.video[ctx.devices.b1.deviceId] || {};
  const failBAudio = failed.b.audio[ctx.devices.a1.deviceId] || {};
  const failBVideo = failed.b.video[ctx.devices.a1.deviceId] || {};
  const snapA = await snapshot(pageA.page);
  const snapB = await snapshot(pageB.page);
  assertOrThrow('wrong-key: both clients still have E2EE active (failure is decryption, not disabled E2EE)', snapA.e2ee.localE2EE === true && snapB.e2ee.localE2EE === true, {
    a: snapA.e2ee,
    b: snapB.e2ee,
  });
  assertOrThrow('wrong-key: A does not decode B audio', (failAAudio.maxMeanRms || 0) < 0.01, { audio: failAAudio });
  assertOrThrow('wrong-key: B does not decode A audio', (failBAudio.maxMeanRms || 0) < 0.01, { audio: failBAudio });
  assertOrThrow('wrong-key: A does not decode B video', (failAVideo.nonBlackFrames || 0) === 0, { video: failAVideo });
  assertOrThrow('wrong-key: B does not decode A video', (failBVideo.nonBlackFrames || 0) === 0, { video: failBVideo });
  const encErrors = [...snapA.events, ...snapB.events].filter((e) => e.ev === 'EncryptionError');
  report.step('wrong-key media measurements (expected: undecodable frames)', {
    a: { audio: failAAudio, video: failAVideo },
    b: { audio: failBAudio, video: failBVideo },
    encryptionErrors: encErrors.slice(0, 5),
  });

  // Reconnect: B drops its media connection, fetches a FRESH token from
  // GET /v1/calls/{id}, rejoins with the key its own MLS state derives, and
  // media must recover on both sides. This is the docs/calls/E2EE.md Р’В§5.6 path.
  const acceptedToken = accepted.json.livekit.token;
  await disconnectPage('wrongB');
  await new Promise((r) => setTimeout(r, 1100));
  const rejoin = await getCall(ctx.devices.b1, callId);
  assertOrThrow('reconnect: GET /v1/calls/{id} returns a fresh token for the rejoining device', rejoin.status === 200 && rejoin.json.livekit && rejoin.json.livekit.identity === ctx.devices.b1.deviceId, {
    status: rejoin.status,
  });
  const freshToken = assertLiveKitToken('reconnect', rejoin.json.livekit, { device: ctx.devices.b1, callId }).decoded.claims;
  assertOrThrow('reconnect: fresh token differs from the accept token (new iat)', rejoin.json.livekit.token !== acceptedToken && freshToken.iat >= (accepted.json.livekit && Date.parse(accepted.json.livekit.expires_at) / 1000 - 600));
  await pageCall(pageB.page, 'join', { url: LIVEKIT_URL, token: rejoin.json.livekit.token, keyB64: correctKeyA, e2ee: true });
  await pageCall(pageB.page, 'publish', { audio: true, video: true });
  await waitForRemoteTracks(pageA.page, { timeoutMs: 45000 });
  await waitForRemoteTracks(pageB.page, { timeoutMs: 45000 });
  await waitForE2EEActive(pageA.page, ctx.devices.b1.deviceId);
  await waitForDecodedMedia(pageA.page, { timeoutMs: 45000 });
  await waitForDecodedMedia(pageB.page, { timeoutMs: 45000 });
  const recovered = { a: await sampleMedia(pageA.page, { durationMs: 3000 }), b: await sampleMedia(pageB.page, { durationMs: 3000 }) };
  ctx.media.reconnected = recovered;
  const recAAudio = recovered.a.audio[ctx.devices.b1.deviceId] || {};
  const recAVideo = recovered.a.video[ctx.devices.b1.deviceId] || {};
  const recBAudio = recovered.b.audio[ctx.devices.a1.deviceId] || {};
  const recBVideo = recovered.b.video[ctx.devices.a1.deviceId] || {};
  assertOrThrow('reconnect: A decodes the peer audio again after rejoin with the right key', (recAAudio.maxMeanRms || 0) > 0.01, { audio: recAAudio });
  assertOrThrow('reconnect: B decodes the peer audio again after rejoin', (recBAudio.maxMeanRms || 0) > 0.01, { audio: recBAudio });
  assertOrThrow('reconnect: A decodes the peer video again', (recAVideo.nonBlackFrames || 0) > 5 && (recAVideo.frames || 0) > 5, { video: recAVideo });
  assertOrThrow('reconnect: B decodes the peer video again', (recBVideo.nonBlackFrames || 0) > 5 && (recBVideo.frames || 0) > 5, { video: recBVideo });
  const eventsB = (await snapshot(pageB.page)).events.filter((e) => e.ev === 'Joined');
  assertOrThrow('reconnect: client reports a second successful room join', eventsB.length >= 2, { joins: eventsB.length });
  report.step('reconnect measurements (fresh token + re-derived key, media recovered)', {
    freshTokenIat: freshToken.iat,
    a: { audio: recAAudio, video: recAVideo },
    b: { audio: recBAudio, video: recBVideo },
  });

  await callAction(ctx.devices.a1, callId, 'end');
  await disconnectPage('wrongA');
  await disconnectPage('wrongB');
}

// ---------------------------------------------------------------------------
// Phase 8: the SFU enforces the access token (tampered/expired/forged/grants)
// ---------------------------------------------------------------------------

function mintLiveKitJwt({ room, identity, secret = LIVEKIT_SECRET, canPublish = true, canSubscribe = true, ttl = 300, expired = false }) {
  const now = Math.floor(Date.now() / 1000);
  const header = Buffer.from(JSON.stringify({ alg: 'HS256', typ: 'JWT' })).toString('base64url');
  const claims = {
    iss: LIVEKIT_KEY,
    sub: identity,
    iat: now,
    nbf: now - 5,
    exp: expired ? now - 60 : now + ttl,
    video: { roomJoin: true, room, canPublish, canSubscribe },
  };
  const payload = Buffer.from(JSON.stringify(claims)).toString('base64url');
  const sig = crypto.createHmac('sha256', secret).update(`${header}.${payload}`).digest('base64url');
  return `${header}.${payload}.${sig}`;
}

async function joinPlainExpectFailure(page, url, token, label) {
  try {
    await pageCall(page.page, 'joinPlain', { url, token });
    assertOrThrow(`${label} is rejected by the SFU`, false, { result: 'connect succeeded' });
    return false;
  } catch (e) {
    assertOrThrow(`${label} is rejected by the SFU`, true, { error: String(e && e.message ? e.message : e).slice(0, 200) });
    return true;
  }
}

async function phaseTokenEnforcement() {
  if (SKIP_LIVEKIT) throw new SkipPhase('SFU token enforcement skipped: SKIP_LIVEKIT=1');
  await startMediaEnv();
  const created = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'audio' });
  assertOrThrow('token-enforcement call created', created.status === 201);
  const callId = created.json.call_id;
  ctx.calls.callTokenEnforcement = callId;
  const accepted = await acceptCall(ctx.devices.b1, callId);
  assertOrThrow('token-enforcement call accepted', accepted.status === 200);
  const page = await ensurePage('token');
  const room = created.json.livekit.room;
  const goodToken = created.json.livekit.token;

  // 1. Tampered signature.
  const parts = goodToken.split('.');
  const tampered = `${parts[0]}.${parts[1]}.${parts[2].slice(0, -2)}${parts[2].slice(-2) === 'AA' ? 'BB' : 'AA'}`;
  await joinPlainExpectFailure(page, LIVEKIT_URL, tampered, 'tampered token');

  // 2. Token signed with the wrong secret.
  await joinPlainExpectFailure(page, LIVEKIT_URL, mintLiveKitJwt({ room, identity: 'forged-wrong-secret', secret: 'not-the-livekit-secret-000000000000' }), 'wrong-secret token');

  // 3. Expired token signed by the real key (we hold the test server's key in this harness only).
  await joinPlainExpectFailure(page, LIVEKIT_URL, mintLiveKitJwt({ room, identity: 'forged-expired', expired: true }), 'expired token');

  // 4. A valid token with canPublish=false may subscribe but must not publish.
  const readOnly = mintLiveKitJwt({ room, identity: 'harness-readonly', canPublish: false, canSubscribe: true });
  try {
    const sum = await pageCall(page.page, 'joinPlain', { url: LIVEKIT_URL, token: readOnly });
    assertOrThrow('valid read-only token can join (canSubscribe=true, canPublish=false)', sum.state === 'connected', { state: sum.state });
    const publish = await page.page.evaluate(() => window.__h.tryPublish({ audio: true, video: false }));
    assertOrThrow('SFU rejects publishing with canPublish=false', publish.ok === false, { publish });
  } finally {
    await disconnectPage('token');
  }
  await callAction(ctx.devices.a1, callId, 'end');
}

// ---------------------------------------------------------------------------
// Phase 9: signalling WebSocket reconnect recovers missed call events
// ---------------------------------------------------------------------------

async function phaseWsReconnect() {
  const wsA = await DeliverySocket.open(API_URL, ctx.devices.a1);
  const wsB = await DeliverySocket.open(API_URL, ctx.devices.b1);
  try {
    // The socket replays the backlog of earlier phases on open. Let it drain,
    // then take the current head as the baseline: only events after it belong to
    // the reconnect scenario.
    await new Promise((r) => setTimeout(r, 400));
    const baseSeq = wsB.lastSeq();
    const clientCallId = crypto.randomUUID();
    const created = await createCall(ctx.devices.a1, ctx.chatAB, { kind: 'audio', clientCallId });
    assertOrThrow('ws-reconnect call created', created.status === 201);
    const callId = created.json.call_id;
    ctx.calls.callWsReconnect = callId;
    const invite = await wsB.waitForCallEvent('call.invite', { timeoutMs: 15000, sinceSeq: baseSeq });
    assertOrThrow('callee receives invite before dropping its socket', invite.payload.call_id === callId, {
      callId: invite.payload.call_id,
      want: callId,
    });
    // The callee goes offline (laptop lid closes); the caller cancels meanwhile,
    // so the cancel is only in the durable outbox when the socket returns.
    wsB.close();
    await new Promise((r) => setTimeout(r, 400));
    const canceled = await callAction(ctx.devices.a1, callId, 'cancel');
    assertOrThrow('caller cancels the ringing call', canceled.status === 200 && canceled.json.status === 'ended' && canceled.json.end_reason === 'canceled', {
      status: canceled.status,
      body: canceled.json && { status: canceled.json.status, end_reason: canceled.json.end_reason },
    });
    const reopened = await DeliverySocket.open(API_URL, ctx.devices.b1, { sinceSeq: 0 });
    // The invite was delivered and ACKed before the drop, so the durable outbox
    // (correctly) does not replay it. The cancel happened while offline and must
    // be recovered by the reconnected socket.
    const replayedCancel = await reopened.waitForCallEvent('call.cancel', { timeoutMs: 8000 });
    assertOrThrow(
      'reconnected socket replays the event missed while offline',
      replayedCancel.payload.call_id === callId && replayedCancel.type === 'call.cancel',
      { replayed: reopened.callEvents().map((e) => e.type) },
    );
    assertOrThrow('replayed cancel targets the same call and is terminal', replayedCancel.payload.call_id === callId && replayedCancel.payload.status === 'ended', {
      callId: replayedCancel.payload.call_id,
      status: replayedCancel.payload.status,
    });
    const seqs = reopened.callEvents().map((e) => e.seq);
    const ordered = seqs.every((s, i) => i === 0 || s > seqs[i - 1]);
    assertOrThrow('replayed events are strictly ordered (no duplicates)', ordered, { seqs });
    await reopened.ack(reopened.lastSeq());
    reopened.close();
  } finally {
    wsA.close();
  }
}

// ---------------------------------------------------------------------------
// Phase 10: no plaintext / no key material in PostgreSQL or logs
// ---------------------------------------------------------------------------

function execFileAsync(file, args, opts = {}) {
  return new Promise((resolve) => {
    execFile(file, args, { timeout: 120000, maxBuffer: 256 * 1024 * 1024, ...opts }, (err, stdout, stderr) =>
      resolve({ err, stdout: stdout || '', stderr: stderr || '' }),
    );
  });
}

const LEAK_PATTERNS = (extraSecrets) => [
  ['livekit_api_secret', (s) => (LIVEKIT_SECRET ? s.includes(LIVEKIT_SECRET) : false)],
  ['call_key_hex', (s) => extraSecrets.some((k) => k && s.includes(k))],
  ['call_key_base64url', (s) => extraSecrets.some((k) => k && s.includes(hexToBase64Url(k)))],
  ['jwt_token', (s) => /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/.test(s)],
  ['call_key_envelope', (s) => s.includes('NXEK')],
];

function allKeyMaterial() {
  const out = [...(ctx.secrets.keys || [])];
  const e2ee = ctx.secrets.e2ee;
  if (e2ee) out.push(e2ee.hexA, e2ee.hexB);
  const wrong = ctx.secrets.wrongKeyTest;
  if (wrong) out.push(wrong.hexWrong);
  return out;
}

async function phaseNoLeak() {
  const patterns = LEAK_PATTERNS(allKeyMaterial());
  const findings = [];

  // --- database: metadata columns only, no credentials/media in any row -----
  if (PSQL_BIN && PG_DSN) {
    const cols = await execFileAsync(PSQL_BIN, ['-d', PG_DSN, '-At', '-c',
      "SELECT table_name || '.' || column_name FROM information_schema.columns WHERE table_schema='public' AND table_name IN ('calls','call_participants') ORDER BY 1",
    ], {});
    const columnRows = cols.stdout.split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
    const suspicious = columnRows.filter((c) => /media|key|secret|token|sdp|candidate|recording|blob/i.test(c));
    assertOrThrow('calls schema stores metadata only (no media/key/token/recording columns)', columnRows.length > 0 && suspicious.length === 0, {
      columns: columnRows,
      suspicious,
      psqlError: cols.err ? String(cols.err.message).slice(0, 200) : undefined,
    });
    const statuses = await execFileAsync(PSQL_BIN, ['-d', PG_DSN, '-At', '-c', 'SELECT status || \':\' || count(*) FROM calls GROUP BY status ORDER BY 1'], {});
    assertOrThrow('call rows exist with terminal metadata (harness executed real calls)', statuses.stdout.trim().length > 0 && /ended/.test(statuses.stdout), {
      callRowsByStatus: statuses.stdout.trim().split(/\r?\n/).filter(Boolean),
    });
    const dump = await execFileAsync(PG_DUMP_BIN || PSQL_BIN, PG_DUMP_BIN
      ? ['-d', PG_DSN, '--data-only', '--inserts', '-t', 'calls', '-t', 'call_participants', '-t', 'device_outbox', '-t', 'messages']
      : ['-d', PG_DSN, '-At', '-c', 'SELECT coalesce(string_agg(t::text, E\'\\n\'),\'\') FROM (SELECT row_to_json(c)::text AS t FROM calls c) c'],
      {});
    const dbText = dump.stdout;
    const dbFindings = [];
    for (const [name, fn] of patterns) {
      if (fn(dbText)) dbFindings.push(name);
    }
    assertOrThrow('no LiveKit secret / call key / JWT in call tables, outbox or messages', dbFindings.length === 0, {
      patternsMatched: dbFindings,
      scannedBytes: dbText.length,
      dumpError: dump.err ? String(dump.err.message).slice(0, 300) : undefined,
    });
    // The outbox is durable: a livekit credential inside a queued call event
    // would be a real leak. Check it explicitly.
    if (PG_DUMP_BIN) {
      const outbox = await execFileAsync(PSQL_BIN, ['-d', PG_DSN, '-At', '-c',
        "SELECT count(*) FROM device_outbox WHERE type LIKE 'call.%' AND payload::text LIKE '%livekit%'",
      ], {});
      assertOrThrow('durable call events never contain livekit credentials', outbox.stdout.trim() === '0', {
        rows: outbox.stdout.trim(),
        error: outbox.err ? String(outbox.err.message).slice(0, 200) : undefined,
      });
    }
  } else {
    report.step('database leak scan skipped', { reason: 'PSQL_BIN/PG_DSN not provided to the driver' }, 'SKIPPED');
    report.blocker('DB no-leak scan skipped: psql not provided');
  }

  // --- API + SFU logs ------------------------------------------------------
  const logFiles = [
    ['api', API_LOG],
    ['api-no-livekit', API_LOG_NO_LIVEKIT],
    ['livekit', LIVEKIT_LOG],
  ].filter(([, f]) => f && fs.existsSync(f));
  if (logFiles.length === 0) {
    report.step('log leak scan skipped', { reason: 'no API/LiveKit log files were provided' }, 'SKIPPED');
    report.blocker('log no-leak scan skipped: no log files provided');
  } else {
    for (const [label, file] of logFiles) {
      const text = fs.readFileSync(file, 'utf8');
      const matched = [];
      for (const [name, fn] of patterns) {
        if (fn(text)) matched.push(name);
      }
      // LiveKit's own dev logging may redact; also assert our SFU never receives
      // call keys, which it cannot, because they are never sent (see E2EE phase).
      assertOrThrow(`no secret/key/JWT material in ${label} logs`, matched.length === 0, {
        file: path.basename(file),
        bytesScanned: text.length,
        patternsMatched: matched,
      });
      findings.push({ log: label, bytes: text.length, matched });
    }
  }

  // --- browser console logs (client-side redaction) ------------------------
  const pageLabels = Object.keys(ctx.media.pages);
  // The "token" page deliberately connects with tampered/expired/forged tokens:
  // Chromium itself logs the failed WebSocket URL with each of those tokens, so
  // that page is excluded from the token scan. It is the negative-test input,
  // never a server-side leak; the exclusion is recorded explicitly below.
  const negativeTokenPages = new Set(['token']);
  const scannedPages = pageLabels.filter((l) => !negativeTokenPages.has(l));
  const consoleText = scannedPages.map((l) => ctx.media.pages[l].consoleLog.join('\n')).join('\n');
  const excludedText = pageLabels
    .filter((l) => negativeTokenPages.has(l))
    .map((l) => ctx.media.pages[l].consoleLog.join('\n'))
    .join('\n');
  const jwtRe = /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/;
  const excludedTokenLogs = (excludedText.match(jwtRe) || []).length;
  report.step('browser-console scan scope', {
    scannedPages,
    excludedPages: [...negativeTokenPages].filter((l) => pageLabels.includes(l)),
    excludedRawTokenLogs: excludedTokenLogs,
    note: 'excluded page(s) intentionally use invalid tokens; Chromium logs the failed ws URL with the token (negative-test input, not a server leak)',
  });
  if (consoleText.length > 0) {
    const clientFindings = [];
    for (const [name, fn] of patterns) {
      if (fn(consoleText)) clientFindings.push(name);
    }
    const matches = [];
    for (const label of scannedPages) {
      const lines = ctx.media.pages[label].consoleLog;
      for (let i = 0; i < lines.length; i++) {
        const m = lines[i].match(jwtRe);
        if (m) {
          matches.push({
            page: label,
            line: i,
            before: lines[i].slice(Math.max(0, m.index - 50), m.index),
            tokenLength: m[0].length,
            snippetSanitized: lines[i].slice(0, 240).replace(jwtRe, '<JWT>'),
          });
        }
      }
    }
    assertOrThrow('browser/SDK console logs of the real call pages contain no key material or raw token', clientFindings.length === 0, {
      patternsMatched: clientFindings,
      redactedTokenEvidence: (consoleText.match(/access_token=%3Credacted%3E/g) || []).length,
      jwtMatchDetails: matches,
    });
  }
  report.step('leak scan summary', { logScans: findings, keyMaterialPatternsChecked: patterns.map((p) => p[0]) });
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

async function main() {
  report.log(`NEXUS two-client call harness run ${RUN_ID}`);
  const phases = [
    ['environment', 'Environment and target services', phaseEnvironment],
    ['accounts', 'Real accounts, device sessions, direct chats', phaseAccounts],
    ['no-livekit', 'Calls fail closed without LiveKit configuration', phaseNoLiveKit],
    ['signalling', 'Two-device signalling, tokens, authorization, idempotency', phaseSignalling],
    ['media-plain', 'Real two-client audio/video publish-subscribe (LiveKit)', phaseMediaPlain],
    ['e2ee', 'E2EE with MLS-derived keys (same key both sides)', phaseE2EE],
    ['wrong-key', 'E2EE wrong key fails closed; reconnect recovers media', phaseWrongKeyAndReconnect],
    ['token-enforcement', 'SFU token enforcement (tamper/expiry/forgery/grants)', phaseTokenEnforcement],
    ['ws-reconnect', 'Signalling WebSocket reconnect replays missed events', phaseWsReconnect],
    ['no-leak', 'No plaintext/key material in PostgreSQL or logs', phaseNoLeak],
  ];
  const results = {};
  for (const [id, title, fn] of phases) {
    results[id] = await report.runPhase(id, title, fn);
    await cleanupLiveCalls();
  }
  const artifacts = {
    log: report.logPath,
    report: report.jsonPath,
    summary: report.summaryPath,
  };
  // Persist the per-page browser console (SDK + harness events) as evidence.
  try {
    for (const [label, client] of Object.entries(ctx.media.pages)) {
      fs.writeFileSync(path.join(REPORT_DIR, `browser-${label}-console.log`), client.consoleLog.join('\n'));
    }
  } catch {
    /* evidence only */
  }
  // Best-effort cleanup of browser/server/call state.
  try {
    for (const label of Object.keys(ctx.media.pages)) await disconnectPage(label);
  } catch {
    /* ignore */
  }
  try {
    if (ctx.media.browser) await ctx.media.browser.close();
  } catch {
    /* ignore */
  }
  try {
    if (ctx.media.server) ctx.media.server.server.close();
  } catch {
    /* ignore */
  }
  const { exitCode } = report.finish({
    runId: RUN_ID,
    config: {
      apiUrl: API_URL,
      apiUrlNoLivekit: API_URL_NO_LIVEKIT || null,
      livekitUrl: LIVEKIT_URL,
      gitSha: process.env.GIT_SHA || null,
      node: process.version,
      browser: ctx.media.launchError ? null : process.env.BROWSER_PATH || 'auto-detected',
    },
    results,
    artifacts,
  });
  process.exit(exitCode);
}

main().catch((e) => {
  report.log(`FATAL: ${e && e.stack ? e.stack : e}`);
  for (const p of report.phases) if (!p.status) report.endPhase('FAILED', e);
  if (!report.phases.length) report.startPhase('fatal', 'Harness crashed before any phase');
  report.endPhase('FAILED', e);
  report.finish();
  process.exit(1);
});








