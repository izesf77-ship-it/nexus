#!/usr/bin/env node
// NEXUS stage-15 QA: call identity is per recipient, not per call.
//
// Two real accounts (A and B), two real devices each (A1/A2, B1/B2), a real
// direct chat, the real NEXUS API, real WebSockets and the real PostgreSQL
// database. The test asserts, for EVERY call event (invite/accept/reject/
// cancel/end):
//
//   * every device of A must see `peer == B` (username, display name, avatar,
//     verified flag must match B's actual profile);
//   * every device of B must see `peer == A` and never itself (the callee must
//     not be told it is calling itself);
//   * the actor id and the state on the event are correct;
//   * the REST responses (create/get/history/replay/accept/reject/cancel/end)
//     expose the same viewer-relative peer;
//   * the PostgreSQL outbox row that backs each WebSocket event stores the
//     per-recipient payload (a single shared payload is the defect this test
//     exists to catch).
//
// It talks to a real local stack started by scripts/calls/stage15/e2e-stage15.ps1
// (fresh database, migrations, cmd/nexus-mvp with LiveKit configuration, file
// email provider). Nothing is stubbed.
//
// Usage:
//   node scripts/calls/stage15/verify-call-identity.mjs `
//     --api http://127.0.0.1:18090 --mail-dir .tools/call-harness/mail `
//     --psql .tools/pg/dist/pgsql/bin/psql.exe `
//     --dsn postgres://postgres@127.0.0.1:55432/nexus_stage15_identity?sslmode=disable `
//     --report-dir .tools/call-harness/logs/stage15
//
// Exit code: 0 iff every executed assertion passed and no phase failed.

import { execFile as execFileCb } from 'node:child_process';
import crypto from 'node:crypto';
import path from 'node:path';
import { promisify } from 'node:util';

import {
  httpJson,
  registerAccount,
  loginDevice,
  DeliverySocket,
  ulid,
} from '../lib/api.mjs';
import { HarnessReport, STATUS, check } from '../lib/report.mjs';

const execFile = promisify(execFileCb);

function usage(exitCode) {
  console.log(`usage: node verify-call-identity.mjs --api URL --mail-dir DIR --psql PATH --dsn DSN --report-dir DIR [--label TEXT]`);
  process.exit(exitCode);
}

function parseArgs(argv) {
  const args = { api: '', mailDir: '', psql: '', dsn: '', reportDir: '', label: '' };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--api') args.api = argv[++i];
    else if (a === '--mail-dir') args.mailDir = argv[++i];
    else if (a === '--psql') args.psql = argv[++i];
    else if (a === '--dsn') args.dsn = argv[++i];
    else if (a === '--report-dir') args.reportDir = argv[++i];
    else if (a === '--label') args.label = argv[++i];
    else if (a === '--help' || a === '-h') usage(0);
    else {
      console.error(`unknown argument: ${a}`);
      usage(2);
    }
  }
  if (!args.api || !args.mailDir || !args.psql || !args.dsn || !args.reportDir) usage(2);
  return args;
}

const args = parseArgs(process.argv.slice(2));
const report = new HarnessReport({ logDir: args.reportDir, name: 'stage15-call-identity' });
const apiBase = args.api.replace(/\/+$/, '');

// ---------------------------------------------------------------------------
// Fixture data: two clearly different profiles. PNGs are real 1x1 images so the
// avatar endpoint's image sniffing/decoding accepts them. The verified flag is
// set with a direct SQL update on one account only (the product grants it via
// cmd/nexus-verify; the QA harness needs a deterministic fixture).
// ---------------------------------------------------------------------------
const AVATAR_A_PNG = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  'base64',
);
const AVATAR_B_PNG = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  'base64',
);

function suffix() {
  return crypto.randomBytes(4).toString('hex');
}

async function psqlRows(sql) {
  const { stdout } = await execFile(args.psql, ['-d', args.dsn, '-At', '-F', '\t', '-c', sql], {
    maxBuffer: 32 * 1024 * 1024,
  });
  return stdout
    .split(/\r?\n/)
    .map((line) => line.split('\t'))
    .filter((cols) => cols.length > 0 && cols[0] !== '');
}

function sqlString(value) {
  return `'${String(value).replaceAll("'", "''")}'`;
}

async function updateVerified(userId, verified) {
  // users.verified is guarded by nexus_guard_verification(): the flag must be
  // backed by an active verification_grants row (the operator path). The QA
  // fixture writes the same grant the operator would, then flips the flag.
  if (verified) {
    await psqlRows(`
      INSERT INTO verification_grants (user_id, granted_by, note)
      SELECT ${sqlString(userId)}, 'stage15-qa', 'stage-15 call identity QA fixture'
      WHERE NOT EXISTS (
        SELECT 1 FROM verification_grants
        WHERE user_id = ${sqlString(userId)} AND revoked_at IS NULL)`);
    await psqlRows(`UPDATE users SET verified = true WHERE id = ${sqlString(userId)}`);
  } else {
    await psqlRows(`
      UPDATE verification_grants SET revoked_at = now(), revoked_by = 'stage15-qa'
      WHERE user_id = ${sqlString(userId)} AND revoked_at IS NULL`);
    await psqlRows(`UPDATE users SET verified = false WHERE id = ${sqlString(userId)}`);
  }
}

function parseTimestamp(value) {
  const t = Date.parse(value || '');
  return Number.isFinite(t) ? t : 0;
}

async function uploadAvatar(device, bytes) {
  const form = new FormData();
  form.append('file', new Blob([bytes], { type: 'image/png' }), 'avatar.png');
  const res = await fetch(`${apiBase}/v1/users/me/avatar`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${device.token}`,
      'X-Device-Id': device.deviceId,
    },
    body: form,
  });
  const text = await res.text();
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
    /* keep text */
  }
  return { status: res.status, json, text };
}

async function authJson(method, urlPath, device, body) {
  return httpJson(apiBase, method, urlPath, {
    token: device.token,
    deviceId: device.deviceId,
    body,
  });
}

async function fetchUser(device, userId) {
  const res = await authJson('GET', `/v1/users/${userId}`, device);
  if (res.status !== 200 || !res.json) {
    throw new Error(`GET /v1/users/${userId} -> ${res.status}: ${res.text}`);
  }
  return {
    id: res.json.id,
    username: res.json.username,
    display_name: res.json.display_name,
    avatar_url: res.json.avatar_url || '',
    verified: Boolean(res.json.verified),
  };
}

function peerFields(profile) {
  return {
    id: profile.id,
    username: profile.username,
    display_name: profile.display_name,
    avatar_url: profile.avatar_url || '',
    verified: profile.verified,
  };
}

function comparePeer(viewer, peer, profiles) {
  const expected = viewer === 'A' ? profiles.B : profiles.A;
  const actual = peer
    ? {
        id: peer.id,
        username: peer.username,
        display_name: peer.display_name,
        avatar_url: peer.avatar_url || '',
        verified: Boolean(peer.verified),
      }
    : null;
  return {
    expected,
    actual,
    matches:
      !!actual &&
      actual.id === expected.id &&
      actual.username === expected.username &&
      actual.display_name === expected.display_name &&
      actual.avatar_url === expected.avatar_url &&
      actual.verified === expected.verified,
    notSelf: !!actual && actual.id !== (viewer === 'A' ? profiles.A.id : profiles.B.id),
  };
}

function requireSetup(r, profiles, chatId) {
  if (!profiles || !chatId) {
    const err = new Error('setup phase did not complete; dependent phases were not executed');
    err.isSkip = true;
    throw err;
  }
}

// Every assertion goes through this helper so a failure records evidence and
// the run continues (one wrong field must not hide the other event types).
function assertPeer(label, viewer, peer, profiles, extra = {}) {
  const cmp = comparePeer(viewer, peer, profiles);
  const ok = check(report, `${label}: peer is ${viewer === 'A' ? 'B' : 'A'} (viewer-relative)`, cmp.matches, {
    viewer,
    expected: cmp.expected,
    actual: cmp.actual,
    ...extra,
  });
  check(report, `${label}: peer is never the viewer/self`, cmp.notSelf, {
    viewer,
    actualPeerId: cmp.actual ? cmp.actual.id : null,
    ...extra,
  });
  return ok;
}

async function main() {
  const tag = suffix();
  const devices = {
    A1: null,
    A2: null,
    B1: null,
    B2: null,
  };
  let accounts = null;
  let profiles = null;
  let chatId = '';
  let aProfile = null;
  let bProfile = null;

  // -------------------------------------------------------------------------
  // Phase setup: two accounts, two devices each, distinct profile fixtures.
  // -------------------------------------------------------------------------
  await report.runPhase('setup', 'Two accounts / two devices / distinct profiles / direct chat', async (r) => {
    const aUsername = `s15a${tag}`;
    const bUsername = `s15b${tag}`;
    accounts = {
      A: await registerAccount(apiBase, args.mailDir, aUsername),
      B: await registerAccount(apiBase, args.mailDir, bUsername),
    };
    devices.A1 = await loginDevice(apiBase, accounts.A, 'stage15 A phone');
    devices.A2 = await loginDevice(apiBase, accounts.A, 'stage15 A tablet');
    devices.B1 = await loginDevice(apiBase, accounts.B, 'stage15 B phone');
    devices.B2 = await loginDevice(apiBase, accounts.B, 'stage15 B tablet');
    for (const [key, dev] of Object.entries(devices)) {
      dev.key = key;
      dev.user = key[0];
      r.log(`device ${key}: device_id=${dev.deviceId} user=${dev.userId}`);
    }
    check(r, 'four independent device sessions on two accounts', new Set(Object.values(devices).map((d) => d.deviceId)).size === 4, {});

    // Distinct display names (usernames are already distinct by registration).
    const aDisplay = `Alice QA ${tag}`;
    const bDisplay = `Bob QA ${tag}`;
    const aPatch = await authJson('PATCH', '/v1/users/me', devices.A1, { display_name: aDisplay });
    const bPatch = await authJson('PATCH', '/v1/users/me', devices.B1, { display_name: bDisplay });
    check(r, 'display name set for A', aPatch.status === 200, { status: aPatch.status, display: aDisplay });
    check(r, 'display name set for B', bPatch.status === 200, { status: bPatch.status, display: bDisplay });

    const aAvatar = await uploadAvatar(devices.A1, AVATAR_A_PNG);
    const bAvatar = await uploadAvatar(devices.B1, AVATAR_B_PNG);
    check(r, 'avatar uploaded for A', aAvatar.status === 200 && !!(aAvatar.json && aAvatar.json.avatar_url), {
      status: aAvatar.status,
      body: aAvatar.json || aAvatar.text,
    });
    check(r, 'avatar uploaded for B', bAvatar.status === 200 && !!(bAvatar.json && bAvatar.json.avatar_url), {
      status: bAvatar.status,
      body: bAvatar.json || bAvatar.text,
    });

    await updateVerified(accounts.A.userId, true);
    await updateVerified(accounts.B.userId, false);

    aProfile = await fetchUser(devices.A1, accounts.A.userId);
    bProfile = await fetchUser(devices.A1, accounts.B.userId);
    const bViewOfA = await fetchUser(devices.B1, accounts.A.userId);
    check(r, 'A profile: verified, avatar, display are set', aProfile.verified === true && !!aProfile.avatar_url && aProfile.display_name === aDisplay, aProfile);
    check(r, 'B profile: NOT verified, avatar, display are set', bProfile.verified === false && !!bProfile.avatar_url && bProfile.display_name === bDisplay, bProfile);
    check(r, 'usernames are distinct', aProfile.username !== bProfile.username, { a: aProfile.username, b: bProfile.username });
    check(r, 'display names are distinct', aProfile.display_name !== bProfile.display_name, { a: aProfile.display_name, b: bProfile.display_name });
    check(r, 'avatar URLs are distinct', aProfile.avatar_url !== bProfile.avatar_url && !!aProfile.avatar_url && !!bProfile.avatar_url, { a: aProfile.avatar_url, b: bProfile.avatar_url });
    check(r, 'verified flags are distinct', aProfile.verified !== bProfile.verified, { a: aProfile.verified, b: bProfile.verified });
    check(r, 'B reads A profile identically from the other account', JSON.stringify(bViewOfA) === JSON.stringify(aProfile), { bViewOfA, aProfile });
    profiles = { A: aProfile, B: bProfile };

    const chat = await authJson('POST', '/v1/chats/direct', devices.A1, { peer_id: accounts.B.userId });
    if (chat.status !== 200 || !chat.json || !chat.json.id) {
      r.step('create direct chat', { status: chat.status, body: chat.text }, STATUS.FAILED);
      throw new Error(`could not create the direct chat: ${chat.status} ${chat.text}`);
    }
    chatId = chat.json.id;
    r.step('direct chat created', { chatId, peerInCreateResponse: chat.json.peer && chat.json.peer.id }, STATUS.EXECUTED);
    // The chat list peer is viewer-relative too (same helper as the call peer),
    // but that is not what this harness is about; one sanity check is enough.
    const bChats = await authJson('GET', '/v1/chats', devices.B1);
    const bDirect = Array.isArray(bChats.json) ? bChats.json.find((c) => c.id === chatId) : null;
    check(r, 'B lists the chat with A as peer', !!bDirect && !!bDirect.peer && bDirect.peer.id === accounts.A.userId, { peer: bDirect && bDirect.peer && bDirect.peer.id });

    // Open all four delivery sockets before the first call so every device can
    // observe the fan-out. The actor's other device is expected to receive it.
    for (const dev of Object.values(devices)) {
      dev.sock = await DeliverySocket.open(apiBase, dev);
    }
    check(r, 'four delivery WebSockets ready', Object.values(devices).every((d) => d.sock.ready), {});
  });

  // -------------------------------------------------------------------------
  // Event capture helpers. `captureSeqs` snapshots each socket before an action
  // so a waiter cannot match an event from an earlier call.
  // -------------------------------------------------------------------------
  const allDevices = () => Object.values(devices);
  function captureSeqs() {
    return Object.fromEntries(allDevices().map((d) => [d.key, d.sock.lastSeq()]));
  }

  function recipientsOf(actorKey) {
    return allDevices().filter((d) => d.key !== actorKey);
  }

  // Waits for one call event on every recipient device and checks the payload.
  // Returns per-device verdicts; never throws so the rest of the scenario runs.
  async function expectCallEvent({ type, actorKey, callId, expectedState, seqs, label }) {
    const results = [];
    for (const dev of recipientsOf(actorKey)) {
      const deviceLabel = `${label} [${dev.key}]`;
      try {
        const ev = await dev.sock.waitForEvent(
          (e) => e.type === type && e.payload && e.payload.call_id === callId,
          { sinceSeq: seqs[dev.key], timeoutMs: 15000, label: `${type} on ${dev.key}` },
        );
        const payload = ev.payload;
        assertPeer(deviceLabel, dev.user, payload.peer, profiles, { event: type, callId });
        check(report, `${deviceLabel}: ${type} actor_id/state correct`, payload.actor_id === (actorKey[0] === 'A' ? accounts.A.userId : accounts.B.userId) && payload.state === expectedState, {
          event: type,
          actor_id: payload.actor_id,
          expectedActor: actorKey[0] === 'A' ? accounts.A.userId : accounts.B.userId,
          state: payload.state,
          expectedState,
        });
        results.push({ device: dev.key, ok: true, seq: ev.seq });
      } catch (err) {
        check(report, `${deviceLabel}: received ${type}`, false, { error: String(err && err.message ? err.message : err), sinceSeq: seqs[dev.key] });
        results.push({ device: dev.key, ok: false, error: String(err && err.message ? err.message : err) });
      }
    }
    return results;
  }

  function assertCallPeer(label, viewer, call, extra = {}) {
    return assertPeer(label, viewer, call ? call.peer : null, profiles, { callId: call && call.call_id, ...extra });
  }

  async function createCall(device, kind = 'audio', clientCallId = ulid()) {
    const seqs = captureSeqs();
    const res = await authJson('POST', `/v1/chats/${chatId}/calls`, device, {
      kind,
      client_call_id: clientCallId,
    });
    if (res.status !== 201 || !res.json) {
      throw new Error(`create call -> ${res.status}: ${res.text}`);
    }
    clientCallIds[res.json.call_id] = clientCallId;
    return { call: res.json, clientCallId, seqs };
  }

  const scenarios = [];
  const clientCallIds = {};

  // -------------------------------------------------------------------------
  // Phase invite: A1 calls B. A2/B1/B2 must see peer A? no: peer B for A2 and
  // peer A for B1/B2. The callee's devices must NEVER see themselves.
  // -------------------------------------------------------------------------
  let call1 = null;
  await report.runPhase('invite', 'call.invite is recipient-relative on every device', async (r) => {
    requireSetup(r, profiles, chatId);
    const created = await createCall(devices.A1, 'audio');
    call1 = created.call;
    scenarios.push({ callId: call1.call_id, event: 'call.invite', actorKey: 'A1', state: 'ringing', call: call1 });
    check(r, 'A1 create response: peer is B', !!call1.peer && call1.peer.id === accounts.B.userId, { peer: call1.peer });
    assertCallPeer('A1 create response', 'A', call1);
    check(r, 'create response is not a duplicate', call1.duplicate === false || call1.duplicate === undefined, { duplicate: call1.duplicate });
    check(r, 'create response carries a caller LiveKit session', !!call1.livekit && !!call1.livekit.token && call1.livekit.identity === devices.A1.deviceId, {
      hasLiveKit: !!call1.livekit,
      identity: call1.livekit && call1.livekit.identity,
    });

    await expectCallEvent({
      type: 'call.invite',
      actorKey: 'A1',
      callId: call1.call_id,
      expectedState: 'ringing',
      seqs: created.seqs,
      label: 'invite',
    });

    // REST view for both sides while ringing.
    const aView = await authJson('GET', `/v1/calls/${call1.call_id}`, devices.A2);
    const bView = await authJson('GET', `/v1/calls/${call1.call_id}`, devices.B2);
    check(r, 'GET call by A2 -> 200', aView.status === 200, { status: aView.status });
    check(r, 'GET call by B2 -> 200', bView.status === 200, { status: bView.status });
    if (aView.status === 200) assertCallPeer('GET call by A2', 'A', aView.json);
    if (bView.status === 200) assertCallPeer('GET call by B2', 'B', bView.json);
  });

  // -------------------------------------------------------------------------
  // Phase accept: B1 accepts; A1/A2/B2 must see peer B/A/A.
  // -------------------------------------------------------------------------
  await report.runPhase('accept', 'call.accept is recipient-relative on every device', async (r) => {
    requireSetup(r, profiles, chatId);
    const seqs = captureSeqs();
    const res = await authJson('POST', `/v1/calls/${call1.call_id}/accept`, devices.B1);
    check(r, 'B1 accept -> 200', res.status === 200, { status: res.status, body: res.text && res.text.slice(0, 400) });
    if (res.status !== 200) return;
    assertCallPeer('B1 accept response', 'B', res.json);
    check(r, 'accept response carries the callee LiveKit session', !!res.json.livekit && res.json.livekit.identity === devices.B1.deviceId, {
      identity: res.json.livekit && res.json.livekit.identity,
    });
    scenarios.push({ callId: call1.call_id, event: 'call.accept', actorKey: 'B1', state: 'active', call: res.json });
    await expectCallEvent({
      type: 'call.accept',
      actorKey: 'B1',
      callId: call1.call_id,
      expectedState: 'active',
      seqs,
      label: 'accept',
    });
    const aView = await authJson('GET', `/v1/calls/${call1.call_id}`, devices.A1);
    const bView = await authJson('GET', `/v1/calls/${call1.call_id}`, devices.B1);
    check(r, 'GET active call: both sides 200', aView.status === 200 && bView.status === 200, { a: aView.status, b: bView.status });
    if (aView.status === 200) assertCallPeer('GET active call by A1', 'A', aView.json);
    if (bView.status === 200) assertCallPeer('GET active call by B1', 'B', bView.json);
  });

  // -------------------------------------------------------------------------
  // Phase end: A1 ends the active call; A2/B1/B2 must see peer B/A/A.
  // -------------------------------------------------------------------------
  await report.runPhase('end', 'call.end is recipient-relative on every device', async (r) => {
    requireSetup(r, profiles, chatId);
    const seqs = captureSeqs();
    const res = await authJson('POST', `/v1/calls/${call1.call_id}/end`, devices.A1);
    check(r, 'A1 end -> 200', res.status === 200, { status: res.status, body: res.text && res.text.slice(0, 400) });
    if (res.status !== 200) return;
    assertCallPeer('A1 end response', 'A', res.json);
    scenarios.push({ callId: call1.call_id, event: 'call.end', actorKey: 'A1', state: 'ended', call: res.json });
    await expectCallEvent({
      type: 'call.end',
      actorKey: 'A1',
      callId: call1.call_id,
      expectedState: 'ended',
      seqs,
      label: 'end',
    });
    const bView = await authJson('GET', `/v1/calls/${call1.call_id}`, devices.B2);
    if (bView.status === 200) assertCallPeer('GET ended call by B2', 'B', bView.json);
  });

  // -------------------------------------------------------------------------
  // Phase reject: A1 calls, B1 rejects (declined).
  // -------------------------------------------------------------------------
  let call2 = null;
  await report.runPhase('reject', 'call.reject is recipient-relative on every device', async (r) => {
    requireSetup(r, profiles, chatId);
    const created = await createCall(devices.A1, 'video');
    call2 = created.call;
    scenarios.push({ callId: call2.call_id, event: 'call.invite', actorKey: 'A1', state: 'ringing', call: call2 });
    await expectCallEvent({ type: 'call.invite', actorKey: 'A1', callId: call2.call_id, expectedState: 'ringing', seqs: created.seqs, label: 'invite-2' });

    const seqs = captureSeqs();
    const res = await authJson('POST', `/v1/calls/${call2.call_id}/reject`, devices.B1);
    check(r, 'B1 reject -> 200', res.status === 200, { status: res.status, body: res.text && res.text.slice(0, 400) });
    if (res.status !== 200) return;
    assertCallPeer('B1 reject response', 'B', res.json);
    scenarios.push({ callId: call2.call_id, event: 'call.reject', actorKey: 'B1', state: 'declined', call: res.json });
    await expectCallEvent({ type: 'call.reject', actorKey: 'B1', callId: call2.call_id, expectedState: 'declined', seqs, label: 'reject' });
    const aView = await authJson('GET', `/v1/calls/${call2.call_id}`, devices.A1);
    if (aView.status === 200) assertCallPeer('GET declined call by A1', 'A', aView.json);
  });

  // -------------------------------------------------------------------------
  // Phase cancel: A1 calls, A1 cancels before an answer (ending, canceled).
  // -------------------------------------------------------------------------
  let call3 = null;
  await report.runPhase('cancel', 'call.cancel is recipient-relative on every device', async (r) => {
    requireSetup(r, profiles, chatId);
    const created = await createCall(devices.A1, 'audio');
    call3 = created.call;
    scenarios.push({ callId: call3.call_id, event: 'call.invite', actorKey: 'A1', state: 'ringing', call: call3 });
    await expectCallEvent({ type: 'call.invite', actorKey: 'A1', callId: call3.call_id, expectedState: 'ringing', seqs: created.seqs, label: 'invite-3' });

    const seqs = captureSeqs();
    const res = await authJson('POST', `/v1/calls/${call3.call_id}/cancel`, devices.A1);
    check(r, 'A1 cancel -> 200', res.status === 200, { status: res.status, body: res.text && res.text.slice(0, 400) });
    if (res.status !== 200) return;
    assertCallPeer('A1 cancel response', 'A', res.json);
    scenarios.push({ callId: call3.call_id, event: 'call.cancel', actorKey: 'A1', state: 'ended', call: res.json });
    await expectCallEvent({ type: 'call.cancel', actorKey: 'A1', callId: call3.call_id, expectedState: 'ended', seqs, label: 'cancel' });
    const bView = await authJson('GET', `/v1/calls/${call3.call_id}`, devices.B1);
    if (bView.status === 200) assertCallPeer('GET canceled call by B1', 'B', bView.json);
  });

  // -------------------------------------------------------------------------
  // Phase replay: a retried create with the same client_call_id must return the
  // same call and still expose the peer relative to the viewer.
  // -------------------------------------------------------------------------
  await report.runPhase('replay', 'create replay keeps the per-viewer peer', async (r) => {
    requireSetup(r, profiles, chatId);
    const clientCallId = clientCallIds[call1.call_id] || null;
    if (!clientCallId) {
      r.step('replay: no stored client_call_id', {}, STATUS.FAILED);
      return;
    }
    const replay = await authJson('POST', `/v1/chats/${chatId}/calls`, devices.A1, {
      kind: 'audio',
      client_call_id: clientCallId,
    });
    check(r, 'replay -> 200 with duplicate=true', replay.status === 200 && !!replay.json && replay.json.duplicate === true, {
      status: replay.status,
      duplicate: replay.json && replay.json.duplicate,
    });
    if (replay.status === 200 && replay.json) assertCallPeer('replay create response', 'A', replay.json);
    const bView = await authJson('GET', `/v1/calls/${call1.call_id}`, devices.B1);
    if (bView.status === 200) assertCallPeer('GET replayed call by B1', 'B', bView.json);
  });

  // -------------------------------------------------------------------------
  // Phase history: both accounts get a viewer-relative peer on every row.
  // -------------------------------------------------------------------------
  await report.runPhase('history', 'call history is recipient-relative for both accounts', async (r) => {
    requireSetup(r, profiles, chatId);
    const aHistory = await authJson('GET', '/v1/calls/history?limit=50', devices.A1);
    const bHistory = await authJson('GET', '/v1/calls/history?limit=50', devices.B1);
    check(r, 'A history -> 200', aHistory.status === 200, { status: aHistory.status });
    check(r, 'B history -> 200', bHistory.status === 200, { status: bHistory.status });
    const aCalls = (aHistory.json && aHistory.json.calls) || [];
    const bCalls = (bHistory.json && bHistory.json.calls) || [];
    check(r, 'both histories contain every created call', aCalls.length >= 3 && bCalls.length >= 3, { a: aCalls.length, b: bCalls.length });
    for (const call of aCalls) {
      const viewer = 'A';
      assertCallPeer(`history A ${call.call_id}`, viewer, call);
    }
    for (const call of bCalls) {
      assertCallPeer(`history B ${call.call_id}`, 'B', call);
    }
    // Newest first (call ids are ULIDs): a broken ORDER BY would scramble both.
    const aIds = aCalls.map((c) => c.call_id);
    check(r, 'A history is newest-first', [...aIds].sort().reverse().join(',') === aIds.join(','), { ids: aIds });
  });

  // -------------------------------------------------------------------------
  // Phase db: the PostgreSQL outbox row behind each WS frame is per-device.
  // This is the crux: fanOutChatEvent stores ONE payload for every device, so
  // a shared/persisted peer is caught here even if the socket path changed.
  // -------------------------------------------------------------------------
  await report.runPhase('db', 'PostgreSQL outbox payloads are recipient-relative per device', async (r) => {
    requireSetup(r, profiles, chatId);
    const rows = await psqlRows(`
      SELECT o.type,
             d.user_id,
             o.device_id,
             coalesce(o.payload->>'call_id', ''),
             coalesce(o.payload->'peer'->>'id', ''),
             coalesce(o.payload->'peer'->>'username', ''),
             coalesce(o.payload->'peer'->>'display_name', ''),
             coalesce(o.payload->'peer'->>'avatar_url', ''),
             coalesce(o.payload->'peer'->>'verified', 'false'),
             coalesce(o.payload->>'actor_id', ''),
             coalesce(o.payload->>'state', '')
      FROM device_outbox o
      JOIN devices d ON d.id = o.device_id
      WHERE o.chat_id = ${sqlString(chatId)} AND o.type LIKE 'call.%'
      ORDER BY o.seq`);
    const byKey = new Map();
    for (const cols of rows) {
      const [type, userId, deviceId, callId, peerId, peerUsername, peerDisplay, peerAvatar, peerVerified, actorId, state] = cols;
      const key = `${type}|${callId}`;
      if (!byKey.has(key)) byKey.set(key, []);
      byKey.get(key).push({ type, userId, deviceId, callId, peerId, peerUsername, peerDisplay, peerAvatar, peerVerified: peerVerified === 'true', actorId, state });
    }
    for (const scenario of scenarios) {
      const key = `${scenario.event}|${scenario.callId}`;
      const stored = byKey.get(key) || [];
      const expectedRecipients = recipientsOf(scenario.actorKey);
      r.step(`outbox ${scenario.event} ${scenario.callId}: ${stored.length} rows`, {
        expected: expectedRecipients.length,
        devices: stored.map((s) => s.deviceId),
      }, stored.length === expectedRecipients.length ? STATUS.EXECUTED : STATUS.FAILED);
      if (stored.length !== expectedRecipients.length) continue;
      for (const row of stored) {
        const viewer = row.userId === accounts.A.userId ? 'A' : 'B';
        const expected = viewer === 'A' ? profiles.B : profiles.A;
        const matches =
          row.peerId === expected.id &&
          row.peerUsername === expected.username &&
          row.peerDisplay === expected.display_name &&
          row.peerAvatar === expected.avatar_url &&
          row.peerVerified === expected.verified;
        check(r, `outbox ${key}: ${row.deviceId} stores peer ${viewer === 'A' ? 'B' : 'A'}`, matches, {
          expected,
          actual: {
            peerId: row.peerId,
            peerUsername: row.peerUsername,
            peerDisplay: row.peerDisplay,
            peerAvatar: row.peerAvatar,
            peerVerified: row.peerVerified,
          },
        });
        check(r, `outbox ${key}: ${row.deviceId} peer is not the device's user`, row.peerId !== row.userId, {
          peerId: row.peerId,
          deviceUser: row.userId,
        });
        const expectedActor = scenario.actorKey[0] === 'A' ? accounts.A.userId : accounts.B.userId;
        check(r, `outbox ${key}: ${row.deviceId} actor/state`, row.actorId === expectedActor && row.state === scenario.state, {
          actorId: row.actorId,
          expectedActor,
          state: row.state,
          expectedState: scenario.state,
        });
      }
      // No outbox row may be addressed to the actor's own device for its event.
      const actorDeviceId = devices[scenario.actorKey].deviceId;
      check(r, `outbox ${key}: actor device is excluded`, !stored.some((s) => s.deviceId === actorDeviceId), {
        actorDeviceId,
        storedDevices: stored.map((s) => s.deviceId),
      });
    }
  });

  // Close sockets so the process can exit cleanly.
  for (const dev of allDevices()) {
    if (dev.sock) {
      try {
        dev.sock.close();
      } catch {
        /* ignore */
      }
    }
  }

  // A phase that executed but contains failed assertions is reported as a
  // failed phase too: the final verdict line must never say "OK" for a run
  // with failed steps.
  for (const phase of report.phases) {
    if (phase.status === STATUS.EXECUTED && phase.steps.some((s) => s.status === STATUS.FAILED)) {
      phase.status = STATUS.FAILED;
    }
  }
  const { counts, exitCode } = report.finish({
    kind: 'stage15-call-identity',
    label: args.label,
    api: apiBase,
    chatId,
    accounts:
      accounts && aProfile && bProfile
        ? {
            A: { userId: accounts.A.userId, username: aProfile.username },
            B: { userId: accounts.B.userId, username: bProfile.username },
          }
        : null,
    devices: Object.fromEntries(allDevices().map((d) => [d.key, { deviceId: d.deviceId, userId: d.userId }])),
    calls: scenarios.reduce((acc, s) => {
      if (!acc.includes(s.callId)) acc.push(s.callId);
      return acc;
    }, []),
    scenarios,
  });
  console.log(`stage15 call identity: ${counts.phasesFailed || counts.stepsFailed ? 'FAIL' : 'PASS'} ` +
    `(${counts.stepsExecuted} executed, ${counts.stepsFailed} failed, ${counts.phasesSkipped} skipped)`);
  process.exitCode = exitCode;
}

main().catch((err) => {
  report.startPhase('harness', 'Unhandled harness error');
  report.step('unhandled error', { error: String(err && err.stack ? err.stack : err) }, STATUS.FAILED);
  report.endPhase(STATUS.FAILED, err);
  const { exitCode } = report.finish({ kind: 'stage15-call-identity', label: args.label, api: apiBase });
  process.exitCode = exitCode || 1;
});
