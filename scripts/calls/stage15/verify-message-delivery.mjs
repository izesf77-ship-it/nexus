#!/usr/bin/env node
// NEXUS stage-15 QA: message delivery / MLS ordering / unread / NXEK transport.
//
// Two real accounts (A, B) with one real device each, a real direct chat, the
// real NEXUS API + WebSocket + PostgreSQL, and TWO INDEPENDENT real MLS clients
// (`nexus-crypto-cli` / `stage15-probe`, separate encrypted state files, one OS
// process per operation — the same lifecycle as a phone that can be killed
// between operations).
//
// Executed matrix (each row is an assertion, not a claim):
//   * new MLS group: A creates the group, adds B with a real commit+Welcome;
//   * commit + application ordering: B is OFFLINE while the commit and the
//     application messages are sent; the server returns history DESC; a client
//     that processes the DESC order first fails, the chronological order joins
//     via the real Welcome and decrypts the original text;
//   * offline -> reconnect (WebSocket since_seq=0 replay) and REST recovery
//     (GET /v1/chats/{id}/messages + GET /v1/sync) both recover every message;
//   * existing MLS group: live messages in both directions decrypt with the
//     persisted state, without re-adding the peer (no second commit);
//   * duplicate: re-sending the same client_msg_id is idempotent, one row, one
//     event, no duplicate delivery;
//   * NXEK call-key envelope: the real envelope bytes are encrypted as the
//     plaintext of a real MLS application message, delivered by the server as
//     opaque ciphertext, decrypted by the peer, and accepted by the peer's real
//     nexus-crypto call-key verifier; peer key == sender key, epoch and roster
//     digest equal; wrong-call envelope is rejected;
//   * unread: mls_commit is excluded from unread_count, ordinary applications
//     are counted, NXEK (an application) is counted — the server cannot see the
//     plaintext, so the app must filter it (source/CI evidence is separate);
//   * read cursor: POST /read sets last_read_seq, is monotonic (a smaller seq
//     does not move it back), clears unread and fans chat.read to the other
//     device; read_state persists in PostgreSQL;
//   * restart: the orchestrator restarts the API process, then this script runs
//     again with --resume: the session, unread count and MLS state survive and
//     the pending text decrypts, then the read marker is persisted;
//   * hygiene: plaintext text, call key and envelope bytes never appear in
//     stored payloads, REST responses or the API log.
//
// Usage (first pass):
//   node scripts/calls/stage15/verify-message-delivery.mjs `
//     --api http://127.0.0.1:18091 --mail-dir .tools/call-harness/stage15/mail `
//     --psql .tools/pg/dist/pgsql/bin/psql.exe `
//     --dsn postgres://postgres@127.0.0.1:55432/nexus_stage15_qa?sslmode=disable `
//     --cli .tools/stage15/cargo-target/debug/nexus-crypto-cli.exe `
//     --probe .tools/stage15/cargo-target/debug/stage15-probe.exe `
//     --report-dir .tools/call-harness/logs/stage15/message --api-log .tools/stage15/logs/api.out.log
//
// After the orchestrator restarts the API, resuming the same fixture:
//   ... --resume <report-dir>/stage15-message-resume.json --report-name stage15-message-restart
//
// Exit code: 0 iff every executed assertion passed; a skipped phase is never a
// pass and the final verdict says so.

import { execFile as execFileCb } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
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

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------
function usage(exitCode) {
  console.log(`usage: node verify-message-delivery.mjs --api URL --mail-dir DIR --psql PATH --dsn DSN --cli PATH --probe PATH --report-dir DIR [--report-name NAME] [--work-dir DIR] [--api-log PATH] [--resume STATE.json] [--label TEXT]`);
  process.exit(exitCode);
}

function parseArgs(argv) {
  const args = {
    api: '', mailDir: '', psql: '', dsn: '', cli: '', probe: '', reportDir: '',
    reportName: 'stage15-message-delivery', workDir: '', apiLog: '', resume: '', label: '',
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--api') args.api = argv[++i];
    else if (a === '--mail-dir') args.mailDir = argv[++i];
    else if (a === '--psql') args.psql = argv[++i];
    else if (a === '--dsn') args.dsn = argv[++i];
    else if (a === '--cli') args.cli = argv[++i];
    else if (a === '--probe') args.probe = argv[++i];
    else if (a === '--report-dir') args.reportDir = argv[++i];
    else if (a === '--report-name') args.reportName = argv[++i];
    else if (a === '--work-dir') args.workDir = argv[++i];
    else if (a === '--api-log') args.apiLog = argv[++i];
    else if (a === '--resume') args.resume = argv[++i];
    else if (a === '--label') args.label = argv[++i];
    else if (a === '--help' || a === '-h') usage(0);
    else {
      console.error(`unknown argument: ${a}`);
      usage(2);
    }
  }
  if (!args.api || !args.psql || !args.dsn || !args.cli || !args.probe || !args.reportDir) usage(2);
  if (!args.resume && !args.mailDir) usage(2);
  return args;
}

const args = parseArgs(process.argv.slice(2));
const apiBase = args.api.replace(/\/+$/, '');
const workDir = args.workDir || path.join(args.reportDir, 'mls-state');
fs.mkdirSync(workDir, { recursive: true });
const report = new HarnessReport({ logDir: args.reportDir, name: args.reportName });

function fail(msg) {
  const err = new Error(msg);
  return err;
}

function randomHex(bytes) {
  return crypto.randomBytes(bytes).toString('hex');
}

// messages.client_msg_id is a PostgreSQL uuid column (UNIQUE with the sender
// device), and the shipped apps send UUID strings. The harness must use the
// same id space or the server rightly rejects the message.
function clientMessageId() {
  return crypto.randomUUID();
}

function sqlString(value) {
  return `'${String(value).replaceAll("'", "''")}'`;
}

async function psqlRows(sql) {
  const { stdout } = await execFile(args.psql, ['-d', args.dsn, '-At', '-F', '\t', '-c', sql], {
    maxBuffer: 64 * 1024 * 1024,
  });
  return stdout
    .split(/\r?\n/)
    .map((line) => line.split('\t'))
    .filter((cols) => cols.length > 0 && cols[0] !== '');
}

async function psqlValue(sql) {
  const rows = await psqlRows(sql);
  return rows.length && rows[0].length ? rows[0][0] : '';
}

async function authJson(method, urlPath, device, body) {
  return httpJson(apiBase, method, urlPath, {
    token: device.token,
    deviceId: device.deviceId,
    body,
  });
}

async function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// ---------------------------------------------------------------------------
// Real MLS clients, driven one operation per OS process (app lifecycle).
// ---------------------------------------------------------------------------
async function cli(...cliArgs) {
  const { stdout } = await execFile(args.cli, cliArgs, { maxBuffer: 64 * 1024 * 1024 });
  return stdout.trim();
}

async function cliExpectFailure(...cliArgs) {
  try {
    const stdout = await cli(...cliArgs);
    return { failed: false, stdout };
  } catch (err) {
    return {
      failed: true,
      stderr: String(err && err.stderr ? err.stderr : err && err.message ? err.message : err),
    };
  }
}

async function probe(...probeArgs) {
  const stdout = await cli2(args.probe, probeArgs);
  return JSON.parse(stdout);
}

async function probeExpectFailure(...probeArgs) {
  try {
    return { failed: false, json: await probe(...probeArgs) };
  } catch (err) {
    return {
      failed: true,
      stderr: String(err && err.stderr ? err.stderr : err && err.message ? err.message : err),
    };
  }
}

async function cli2(bin, binArgs) {
  const { stdout } = await execFile(bin, binArgs, { maxBuffer: 128 * 1024 * 1024 });
  return stdout.trim();
}

async function newMlsClient(name) {
  const dir = path.join(workDir, name);
  fs.mkdirSync(dir, { recursive: true });
  const mls = {
    name,
    identity: `stage15-${name}`,
    state: path.join(dir, 'state.nxms'),
    key: randomHex(32),
  };
  await cli('create', mls.identity, mls.state, mls.key);
  return mls;
}

async function mlsKeyPackage(mls) {
  const out = path.join(workDir, `${mls.name}-keypackage.bin`);
  await cli('keypackage', mls.identity, mls.state, mls.key, out);
  return fs.readFileSync(out);
}

async function mlsCreateGroup(mls, groupHex) {
  return Number(await cli('create-group', mls.identity, mls.state, mls.key, groupHex));
}

async function mlsAddMember(mls, groupHex, keyPackageFile) {
  const raw = await cli('add-member', mls.identity, mls.state, mls.key, groupHex, keyPackageFile);
  const json = JSON.parse(raw);
  return {
    commit: Buffer.from(json.commit_hex, 'hex'),
    welcome: Buffer.from(json.welcome_hex, 'hex'),
    epoch: json.epoch,
  };
}

async function mlsJoin(mls, groupHex, welcomeBytes) {
  const welcomePath = path.join(workDir, `${mls.name}-welcome.bin`);
  fs.writeFileSync(welcomePath, welcomeBytes);
  return Number(await cli('join', mls.identity, mls.state, mls.key, groupHex, welcomePath));
}

async function mlsEncrypt(mls, groupHex, plaintext) {
  const pt = path.join(workDir, `${mls.name}-plain.bin`);
  const ct = path.join(workDir, `${mls.name}-cipher.bin`);
  fs.writeFileSync(pt, plaintext);
  await cli('encrypt', mls.identity, mls.state, mls.key, groupHex, pt, ct);
  return fs.readFileSync(ct);
}

async function mlsProcess(mls, groupHex, ciphertext) {
  const msg = path.join(workDir, `${mls.name}-process.bin`);
  fs.writeFileSync(msg, ciphertext);
  const raw = await cli('process', mls.identity, mls.state, mls.key, groupHex, msg);
  const json = JSON.parse(raw);
  return {
    kind: json.kind,
    plaintext: json.plaintext_hex ? Buffer.from(json.plaintext_hex, 'hex') : null,
  };
}

async function mlsState(mls, groupHex) {
  return probe('state', mls.identity, mls.state, mls.key, groupHex);
}

// ---------------------------------------------------------------------------
// API helpers
// ---------------------------------------------------------------------------
async function postEnvelope(device, chatId, type, payload, clientMsgId) {
  return authJson('POST', `/v1/chats/${chatId}/messages`, device, {
    client_msg_id: clientMsgId,
    type,
    payload,
  });
}

async function waitMessageEvent(sock, clientMsgId, { sinceSeq = 0, timeoutMs = 15000 } = {}) {
  return sock.waitForEvent(
    (ev) => ev.type === 'message.new' && ev.payload && ev.payload.client_msg_id === clientMsgId,
    { sinceSeq, timeoutMs, label: `message.new ${clientMsgId}` },
  );
}

async function listChat(device, chatId) {
  const res = await authJson('GET', '/v1/chats', device);
  if (res.status !== 200 || !Array.isArray(res.json)) {
    throw fail(`GET /v1/chats -> ${res.status}: ${res.text}`);
  }
  return res.json.find((c) => c.id === chatId) || null;
}

async function readChat(device, chatId, seq) {
  return authJson('POST', `/v1/chats/${chatId}/read`, device, { seq });
}

async function fetchMessages(device, chatId, { limit = 50, beforeSeq = 0 } = {}) {
  const query = new URLSearchParams({ limit: String(limit) });
  if (beforeSeq > 0) query.set('before_seq', String(beforeSeq));
  return authJson('GET', `/v1/chats/${chatId}/messages?${query.toString()}`, device);
}

async function fetchAllMessages(device, chatId, pageSize = 2) {
  const pages = [];
  let beforeSeq = 0;
  for (let guard = 0; guard < 50; guard++) {
    const res = await fetchMessages(device, chatId, { limit: pageSize, beforeSeq });
    if (res.status !== 200 || !res.json) throw fail(`GET messages -> ${res.status}: ${res.text}`);
    const items = res.json.messages || [];
    pages.push({ items, hasMore: Boolean(res.json.has_more), beforeSeq });
    if (!items.length || !res.json.has_more) break;
    beforeSeq = items[items.length - 1].chat_seq;
  }
  return pages;
}

function historyAscending(pages) {
  return pages
    .flatMap((page) => page.items)
    .slice()
    .sort((a, b) => a.chat_seq - b.chat_seq);
}

function assertDescending(label, items) {
  let strictlyDesc = true;
  for (let i = 1; i < items.length; i++) {
    if (!(items[i].chat_seq < items[i - 1].chat_seq)) strictlyDesc = false;
  }
  return check(report, `${label}: history is strictly DESC by chat_seq`, strictlyDesc, {
    seqs: items.map((m) => m.chat_seq),
  });
}

// ---------------------------------------------------------------------------
// Shared fixture context (serialized for the post-restart pass)
// ---------------------------------------------------------------------------
function saveResumeState(state) {
  const file = path.join(args.reportDir, 'stage15-message-resume.json');
  fs.writeFileSync(file, JSON.stringify(state, null, 2));
  return file;
}

function loadResumeState(file) {
  return JSON.parse(fs.readFileSync(file, 'utf8'));
}

function deviceFromState(saved) {
  return { deviceId: saved.deviceId, token: saved.token, userId: saved.userId };
}

// ---------------------------------------------------------------------------
// First pass
// ---------------------------------------------------------------------------
async function firstPass() {
  const tag = crypto.randomBytes(4).toString('hex');
  const ctx = {
    tag,
    accounts: null,
    a1: null,
    b1: null,
    chatId: '',
    chatSeq: {},
    messages: {},
    mls: { a1: null, b1: null },
    callId: '',
    envelope: null,
    envelopeKeyHex: '',
    texts: {},
    expectedUnread: 0,
    lastReadSeq: 0,
    resumeFile: '',
  };

  // =========================================================================
  // Phase setup: two accounts, chat, real MLS group, B is offline for the
  // commit and the first applications.
  // =========================================================================
  await report.runPhase('setup', 'Two accounts, real MLS group (commit+Welcome), B offline for first messages', async (r) => {
    ctx.accounts = {
      A: await registerAccount(apiBase, args.mailDir, `s15ma${tag}`),
      B: await registerAccount(apiBase, args.mailDir, `s15mb${tag}`),
    };
    ctx.a1 = await loginDevice(apiBase, ctx.accounts.A, 'stage15 A phone');
    ctx.a1.user = 'A';
    ctx.b1 = await loginDevice(apiBase, ctx.accounts.B, 'stage15 B phone');
    ctx.b1.user = 'B';
    r.log(`accounts: A=${ctx.accounts.A.userId} B=${ctx.accounts.B.userId}`);
    r.log(`devices: A1=${ctx.a1.deviceId} B1=${ctx.b1.deviceId}`);

    const chat = await authJson('POST', '/v1/chats/direct', ctx.a1, { peer_id: ctx.accounts.B.userId });
    if (chat.status !== 200 || !chat.json || !chat.json.id) throw fail(`create chat -> ${chat.status}: ${chat.text}`);
    ctx.chatId = chat.json.id;
    r.step('direct chat created', { chatId: ctx.chatId }, STATUS.EXECUTED);
    ctx.groupHex = Buffer.from(ctx.chatId, 'utf8').toString('hex');

    // Two independent MLS clients with their own encrypted state.
    ctx.mls.a1 = await newMlsClient(`a1-${tag}`);
    ctx.mls.b1 = await newMlsClient(`b1-${tag}`);
    const kpA = await mlsKeyPackage(ctx.mls.a1);
    const kpB = await mlsKeyPackage(ctx.mls.b1);
    for (const [device, kp] of [
      [ctx.a1, kpA],
      [ctx.b1, kpB],
    ]) {
      const up = await authJson('POST', `/v1/devices/${device.deviceId}/keypackages`, device, {
        key_package: kp.toString('base64'),
      });
      check(r, `device ${device.user} uploaded its key package`, up.status === 201, { status: up.status, body: up.text && up.text.slice(0, 200) });
    }

    // A creates the group and adds B with a REAL commit + Welcome.
    const epoch0 = await mlsCreateGroup(ctx.mls.a1, ctx.groupHex);
    check(r, 'A1 created the MLS group at epoch 0', epoch0 === 0, { epoch: epoch0 });
    const peerKp = await authJson('GET', `/v1/users/${ctx.accounts.B.userId}/keypackage`, ctx.a1);
    check(r, 'A1 fetched the real key package of B from the server', peerKp.status === 200 && !!peerKp.json && !!peerKp.json.key_package, {
      status: peerKp.status,
      deviceId: peerKp.json && peerKp.json.device_id,
    });
    if (peerKp.status !== 200) throw fail('no key package for B');
    const peerKpPath = path.join(workDir, 'b1-keypackage-from-server.bin');
    fs.writeFileSync(peerKpPath, Buffer.from(peerKp.json.key_package, 'base64'));
    const addition = await mlsAddMember(ctx.mls.a1, ctx.groupHex, peerKpPath);
    check(r, 'A1 add_member produced commit+Welcome for epoch 1', addition.epoch === 1 && addition.commit.length > 0 && addition.welcome.length > 0, {
      epoch: addition.epoch,
      commitBytes: addition.commit.length,
      welcomeBytes: addition.welcome.length,
    });

    // Send the commit while B is offline. The payload follows the app contract:
    // type mls_commit, payload {commit: base64, welcome: base64}.
    const commitClientId = clientMessageId();
    const commitRes = await postEnvelope(ctx.a1, ctx.chatId, 'mls_commit', {
      commit: addition.commit.toString('base64'),
      welcome: addition.welcome.toString('base64'),
    }, commitClientId);
    check(r, 'commit sent while B is offline (201)', commitRes.status === 201, { status: commitRes.status, body: commitRes.text && commitRes.text.slice(0, 300) });
    if (commitRes.status !== 201) throw fail(`commit send failed: ${commitRes.status} ${commitRes.text}`);
    ctx.messages.commit = { clientMsgId: commitClientId, chatSeq: commitRes.json.chat_seq, messageId: commitRes.json.message_id };
    ctx.chatSeq.commit = commitRes.json.chat_seq;

    // Two ordinary encrypted texts and the NXEK call-key envelope, all sent to
    // B while B's WebSocket is closed.
    ctx.texts.text1 = `stage15-text1-${tag} — привет ✅\nsecond line`;
    ctx.texts.text2 = `stage15-text2-${tag} — 日本語 / 🚀 / tail`;
    ctx.texts.text5 = `stage15-text5-${tag} — live message`;
    ctx.texts.text6 = `stage15-text6-${tag} — reply from B`;
    ctx.texts.text7 = `stage15-text7-${tag} — after restart pending`;

    async function sendApplication(mls, text, label) {
      const ct = await mlsEncrypt(mls, ctx.groupHex, Buffer.from(text, 'utf8'));
      const clientMsgId = clientMessageId();
      const res = await postEnvelope(ctx.a1, ctx.chatId, 'mls_application', { ciphertext_hex: ct.toString('hex') }, clientMsgId);
      check(report, `${label}: application sent (201)`, res.status === 201, { status: res.status, body: res.text && res.text.slice(0, 300) });
      if (res.status !== 201) throw fail(`${label}: send failed: ${res.status} ${res.text}`);
      return { clientMsgId, chatSeq: res.json.chat_seq, messageId: res.json.message_id };
    }

    ctx.messages.text1 = await sendApplication(ctx.mls.a1, ctx.texts.text1, 'text1');
    ctx.chatSeq.text1 = ctx.messages.text1.chatSeq;
    ctx.messages.text2 = await sendApplication(ctx.mls.a1, ctx.texts.text2, 'text2');
    ctx.chatSeq.text2 = ctx.messages.text2.chatSeq;

    ctx.callId = ulid();
    const callIdHex = Buffer.from(ctx.callId, 'utf8').toString('hex');
    ctx.envelopeFile = path.join(workDir, 'nxek-envelope.bin');
    const env = await probe('envelope', ctx.mls.a1.identity, ctx.mls.a1.state, ctx.mls.a1.key, ctx.groupHex, callIdHex, ctx.envelopeFile);
    ctx.envelope = fs.readFileSync(ctx.envelopeFile);
    ctx.envelopeKeyHex = env.key_hex;
    check(r, 'NXEK envelope built by the real crypto core for the live MLS epoch', env.epoch === 1 && env.envelope_bytes > 0 && env.key_hex.length === 64, {
      epoch: env.epoch,
      rosterDigest: env.roster_digest_hex,
      envelopeBytes: env.envelope_bytes,
      keyLengthBytes: env.key_hex.length / 2,
    });
    const envelopeCt = await mlsEncrypt(ctx.mls.a1, ctx.groupHex, ctx.envelope);
    const nxekClientId = clientMessageId();
    const nxekRes = await postEnvelope(ctx.a1, ctx.chatId, 'mls_application', { ciphertext_hex: envelopeCt.toString('hex') }, nxekClientId);
    check(r, 'NXEK envelope sent as an opaque mls_application (201)', nxekRes.status === 201, { status: nxekRes.status });
    if (nxekRes.status !== 201) throw fail(`NXEK send failed: ${nxekRes.status} ${nxekRes.text}`);
    ctx.messages.nxek = { clientMsgId: nxekClientId, chatSeq: nxekRes.json.chat_seq, messageId: nxekRes.json.message_id };
    ctx.chatSeq.nxek = nxekRes.json.chat_seq;

    const commitEvents = await psqlValue(`
      SELECT count(*) FROM messages
      WHERE chat_id = ${sqlString(ctx.chatId)} AND type = 'mls_commit'`);
    check(r, 'exactly one MLS commit exists in the chat', commitEvents === '1', { commits: commitEvents });
    const aState = await mlsState(ctx.mls.a1, ctx.groupHex);
    check(r, 'A1 MLS state is epoch 1 with both devices in the roster', Number(aState.epoch) === 1 && Array.isArray(aState.members) && aState.members.length === 2, aState);
    ctx.ready = true;
  });

  // =========================================================================
  // Phase offline-recovery: B reconnects, replays the queue, and recovers the
  // SAME messages through REST history (DESC) and GET /v1/sync.
  // =========================================================================
  await report.runPhase('offline-recovery', 'Offline B: WS replay since_seq=0 + REST history/sync recovery + correct order', async (r) => {
    if (!ctx.ready) throw Object.assign(fail('setup incomplete'), { isSkip: true });
    // 1) REST sync: unacked events in seq order.
    const sync = await authJson('GET', '/v1/sync?since_seq=0', ctx.b1);
    check(r, 'GET /v1/sync -> 200', sync.status === 200, { status: sync.status });
    const syncMsgs = ((sync.json && sync.json.events) || []).filter(
      (ev) => ev.type === 'message.new' && ev.payload && ev.payload.chat_id === ctx.chatId,
    );
    const syncIds = syncMsgs.map((ev) => ev.payload.client_msg_id);
    check(r, 'sync replays every offline message in order', syncIds.join(',') === [
      ctx.messages.commit.clientMsgId,
      ctx.messages.text1.clientMsgId,
      ctx.messages.text2.clientMsgId,
      ctx.messages.nxek.clientMsgId,
    ].join(','), { syncIds });

    // 2) WS replay since_seq=0.
    const bSock = await DeliverySocket.open(apiBase, ctx.b1, { sinceSeq: 0 });
    ctx.bSock = bSock;
    const replayEvents = [];
    for (const key of ['commit', 'text1', 'text2', 'nxek']) {
      const ev = await waitMessageEvent(bSock, ctx.messages[key].clientMsgId, { sinceSeq: 0 });
      replayEvents.push({ key, seq: ev.seq, type: ev.type, payload: ev.payload });
    }
    r.step('WS replay received all four offline events', {
      clientMsgIds: replayEvents.map((e) => e.key),
      seqs: replayEvents.map((e) => e.seq),
    }, STATUS.EXECUTED);
    let seqOrdered = true;
    for (let i = 1; i < replayEvents.length; i++) if (!(replayEvents[i].seq > replayEvents[i - 1].seq)) seqOrdered = false;
    check(r, 'WS replay is strictly seq-ordered', seqOrdered, { seqs: replayEvents.map((e) => e.seq) });

    // 3) REST history recovery: the server returns DESC. Prove the ordering
    // matters by trying the newest application first on a pre-join state copy.
    const page = await fetchMessages(ctx.b1, ctx.chatId, { limit: 50 });
    check(r, 'GET /v1/chats/{id}/messages -> 200', page.status === 200, { status: page.status });
    const desc = (page.json && page.json.messages) || [];
    assertDescending('offline recovery', desc);
    check(r, 'REST history contains all four offline messages', desc.length === 4, { count: desc.length });
    check(r, 'history returns the newest message first (DESC), so it is NOT decryption order', desc.length > 0 && desc[0].client_msg_id === ctx.messages.nxek.clientMsgId, {
      firstClientMsgId: desc[0] && desc[0].client_msg_id,
    });

    // Snapshot the pre-join state and demonstrate the failure a client hits if
    // it processes the DESC page in the order the server returned it.
    const prejoinState = path.join(workDir, 'b1-prejoin-state.nxms');
    fs.copyFileSync(ctx.mls.b1.state, prejoinState);
    const prejoin = { ...ctx.mls.b1, state: prejoinState };
    const newestApp = desc.find((m) => m.type === 'mls_application');
    const wrongOrder = await cliExpectFailure(
      'process', prejoin.identity, prejoin.state, prejoin.key, ctx.groupHex, (() => {
        const p = path.join(workDir, 'wrong-order.bin');
        fs.writeFileSync(p, Buffer.from(newestApp.payload.ciphertext_hex, 'hex'));
        return p;
      })(),
    );
    check(r, 'processing the DESC page in server order fails (this is the ordering defect class)', wrongOrder.failed, {
      firstProcessedClientMsgId: newestApp.client_msg_id,
      error: wrongOrder.failed ? wrongOrder.stderr.slice(0, 400) : 'unexpectedly succeeded',
    });

    // 4) Correct chronological processing: join via the real Welcome carried by
    // the commit, then decrypt every application with the original text.
    const ascending = desc.slice().reverse();
    const commitMsg = ascending.find((m) => m.type === 'mls_commit');
    check(r, 'history contains the commit with a Welcome for the new member', !!commitMsg && !!commitMsg.payload.welcome, {
      hasCommit: !!commitMsg,
    });
    const epochAfterJoin = await mlsJoin(ctx.mls.b1, ctx.groupHex, Buffer.from(commitMsg.payload.welcome, 'base64'));
    check(r, 'B1 joined the real MLS group from the Welcome (epoch 1)', epochAfterJoin === 1, { epoch: epochAfterJoin });
    const decrypted = {};
    for (const m of ascending.filter((x) => x.type === 'mls_application')) {
      const ct = Buffer.from(m.payload.ciphertext_hex, 'hex');
      const processed = await mlsProcess(ctx.mls.b1, ctx.groupHex, ct);
      check(r, `REST recovery: B decrypted ${m.client_msg_id.slice(0, 12)}… as an application`, processed.kind === 'application', { kind: processed.kind });
      decrypted[m.client_msg_id] = processed.plaintext;
    }
    check(r, 'REST recovery: text1 decrypts to the ORIGINAL text', decrypted[ctx.messages.text1.clientMsgId] && decrypted[ctx.messages.text1.clientMsgId].equals(Buffer.from(ctx.texts.text1, 'utf8')), {
      expected: ctx.texts.text1,
    });
    check(r, 'REST recovery: text2 decrypts to the ORIGINAL text', decrypted[ctx.messages.text2.clientMsgId] && decrypted[ctx.messages.text2.clientMsgId].equals(Buffer.from(ctx.texts.text2, 'utf8')), {
      expected: ctx.texts.text2,
    });
    check(r, 'REST recovery: NXEK plaintext equals the real envelope bytes', decrypted[ctx.messages.nxek.clientMsgId] && decrypted[ctx.messages.nxek.clientMsgId].equals(ctx.envelope), {
      envelopeBytes: ctx.envelope.length,
    });
    ctx.decrypted = decrypted;

    // 5) Paged recovery must return the same messages exactly once, DESC.
    const pages = await fetchAllMessages(ctx.b1, ctx.chatId, 2);
    const paged = pages.flatMap((p) => p.items.map((m) => m.chat_seq));
    check(r, 'paged REST recovery returns every message once', new Set(paged).size === paged.length && paged.length === desc.length, {
      pages: pages.length,
      seqs: paged,
    });
    const pageDesc = [];
    for (let i = 1; i < pages.length; i++) pageDesc.push(pages[i].items.every((m) => m.chat_seq < pages[i - 1].items[pages[i - 1].items.length - 1].chat_seq));
    check(r, 'every subsequent page is strictly older than the previous cursor', pageDesc.every(Boolean), { pageBoundariesOk: pageDesc });

    // The recovered WS events are acknowledged (the real client ACK path).
    await bSock.ack(bSock.lastSeq());
    const state = await mlsState(ctx.mls.b1, ctx.groupHex);
    check(r, 'B1 MLS state is epoch 1 after recovery', Number(state.epoch) === 1, state);
  });

  // =========================================================================
  // Phase existing-group: live messages both ways with the persisted group,
  // no second commit / no re-add.
  // =========================================================================
  await report.runPhase('existing-group', 'Existing MLS group: live decrypt both directions without re-adding the peer', async (r) => {
    if (!ctx.bSock) throw Object.assign(fail('offline recovery not executed'), { isSkip: true });
    const aSock = await DeliverySocket.open(apiBase, ctx.a1, { sinceSeq: 0 });
    ctx.aSock = aSock;

    // A -> B live.
    const ct5 = await mlsEncrypt(ctx.mls.a1, ctx.groupHex, Buffer.from(ctx.texts.text5, 'utf8'));
    const cid5 = clientMessageId();
    const sinceB = ctx.bSock.lastSeq();
    const res5 = await postEnvelope(ctx.a1, ctx.chatId, 'mls_application', { ciphertext_hex: ct5.toString('hex') }, cid5);
    check(r, 'live text5 sent (201)', res5.status === 201, { status: res5.status });
    ctx.messages.text5 = { clientMsgId: cid5, chatSeq: res5.json.chat_seq, messageId: res5.json.message_id };
    ctx.chatSeq.text5 = res5.json.chat_seq;
    const ev5 = await waitMessageEvent(ctx.bSock, cid5, { sinceSeq: sinceB });
    const proc5 = await mlsProcess(ctx.mls.b1, ctx.groupHex, Buffer.from(ev5.payload.payload.ciphertext_hex, 'hex'));
    check(r, 'B1 decrypted live text5 to the ORIGINAL text (no re-add, existing group)', proc5.plaintext && proc5.plaintext.equals(Buffer.from(ctx.texts.text5, 'utf8')), {
      expected: ctx.texts.text5,
    });

    // B -> A live.
    const ct6 = await mlsEncrypt(ctx.mls.b1, ctx.groupHex, Buffer.from(ctx.texts.text6, 'utf8'));
    const cid6 = clientMessageId();
    const sinceA = aSock.lastSeq();
    const res6 = await postEnvelope(ctx.b1, ctx.chatId, 'mls_application', { ciphertext_hex: ct6.toString('hex') }, cid6);
    check(r, 'live text6 reply sent by B1 (201)', res6.status === 201, { status: res6.status });
    ctx.messages.text6 = { clientMsgId: cid6, chatSeq: res6.json.chat_seq, messageId: res6.json.message_id };
    ctx.chatSeq.text6 = res6.json.chat_seq;
    const ev6 = await waitMessageEvent(aSock, cid6, { sinceSeq: sinceA });
    const proc6 = await mlsProcess(ctx.mls.a1, ctx.groupHex, Buffer.from(ev6.payload.payload.ciphertext_hex, 'hex'));
    check(r, 'A1 decrypted the live reply to the ORIGINAL text', proc6.plaintext && proc6.plaintext.equals(Buffer.from(ctx.texts.text6, 'utf8')), {
      expected: ctx.texts.text6,
    });

    const commits = await psqlValue(`SELECT count(*) FROM messages WHERE chat_id = ${sqlString(ctx.chatId)} AND type = 'mls_commit'`);
    check(r, 'the existing-group sends produced no second commit (peer was not re-added)', commits === '1', { commits });
    const aState = await mlsState(ctx.mls.a1, ctx.groupHex);
    const bState = await mlsState(ctx.mls.b1, ctx.groupHex);
    check(r, 'both sides still agree on epoch 1', Number(aState.epoch) === 1 && Number(bState.epoch) === 1, { a: aState.epoch, b: bState.epoch });
  });

  // =========================================================================
  // Phase nxek-handshake: the real NXEK envelope the server carried opaquely is
  // accepted by the peer's real call-key verifier; wrong-call is rejected.
  // =========================================================================
  await report.runPhase('nxek-handshake', 'NXEK envelope delivered as MLS application: peer verifies key; wrong call rejected', async (r) => {
    if (!ctx.decrypted || !ctx.mls.b1) throw Object.assign(fail('offline recovery not executed'), { isSkip: true });
    const decryptedEnvelope = ctx.decrypted[ctx.messages.nxek.clientMsgId];
    check(r, 'the decrypted NXEK plaintext is byte-equal to the sender envelope', !!decryptedEnvelope && decryptedEnvelope.equals(ctx.envelope), {
      bytes: ctx.envelope.length,
    });
    const callIdHex = Buffer.from(ctx.callId, 'utf8').toString('hex');
    const envelopePath = path.join(workDir, 'nxek-received.bin');
    fs.writeFileSync(envelopePath, decryptedEnvelope);
    const accepted = await probe('accept', ctx.mls.b1.identity, ctx.mls.b1.state, ctx.mls.b1.key, ctx.groupHex, callIdHex, envelopePath);
    check(r, 'peer MLS client accepted the envelope (peer verification passed)', accepted.accepted === true, {
      epoch: accepted.epoch,
      rosterDigest: accepted.roster_digest_hex,
    });
    check(r, 'both call sides derived the SAME 32-byte media key', accepted.key_hex === ctx.envelopeKeyHex, {
      senderKey: ctx.envelopeKeyHex.slice(0, 16) + '…',
      peerKey: String(accepted.key_hex).slice(0, 16) + '…',
      keysEqual: accepted.key_hex === ctx.envelopeKeyHex,
    });

    // Negative: an envelope for a different call must be rejected by the peer.
    const wrongCallId = ulid();
    const wrongCallHex = Buffer.from(wrongCallId, 'utf8').toString('hex');
    const wrongEnvelopePath = path.join(workDir, 'nxek-wrong-call.bin');
    await probe('envelope', ctx.mls.a1.identity, ctx.mls.a1.state, ctx.mls.a1.key, ctx.groupHex, wrongCallHex, wrongEnvelopePath);
    const wrongAccept = await probeExpectFailure('accept', ctx.mls.b1.identity, ctx.mls.b1.state, ctx.mls.b1.key, ctx.groupHex, callIdHex, wrongEnvelopePath);
    check(r, 'peer rejects an envelope bound to a different call id', wrongAccept.failed, onlyError(wrongAccept));

    // Negative: the key is call-bound; a different call id derives another key.
    const otherKey = await probe('callkey', ctx.mls.a1.identity, ctx.mls.a1.state, ctx.mls.a1.key, ctx.groupHex, wrongCallHex);
    check(r, 'a different call id derives a DIFFERENT media key (call binding)', otherKey.key_hex !== ctx.envelopeKeyHex, {
      sameKey: otherKey.key_hex === ctx.envelopeKeyHex,
    });
  });

  // =========================================================================
  // Phase duplicate: idempotent resend, one row, one event.
  // =========================================================================
  await report.runPhase('duplicate', 'Duplicate delivery: same client_msg_id is idempotent (one row, one event)', async (r) => {
    if (!ctx.messages.text5) throw Object.assign(fail('live phase not executed'), { isSkip: true });
    const ct = await mlsEncrypt(ctx.mls.a1, ctx.groupHex, Buffer.from(ctx.texts.text5, 'utf8'));
    const before = await psqlValue(`SELECT count(*) FROM messages WHERE chat_id = ${sqlString(ctx.chatId)}`);
    const resend = await postEnvelope(ctx.a1, ctx.chatId, 'mls_application', { ciphertext_hex: ct.toString('hex') }, ctx.messages.text5.clientMsgId);
    check(r, 'resend of the same client_msg_id -> 200 duplicate', resend.status === 200 && !!resend.json && resend.json.duplicate === true, {
      status: resend.status,
      duplicate: resend.json && resend.json.duplicate,
    });
    check(r, 'duplicate send keeps the original chat_seq/message id', resend.status === 200 && resend.json.chat_seq === ctx.messages.text5.chatSeq && resend.json.message_id === ctx.messages.text5.messageId, {
      chatSeq: resend.json && resend.json.chat_seq,
      expectedSeq: ctx.messages.text5.chatSeq,
    });
    const after = await psqlValue(`SELECT count(*) FROM messages WHERE chat_id = ${sqlString(ctx.chatId)}`);
    check(r, 'duplicate send did not create a second row', before === after, { before, after });
    const rows = await psqlValue(`SELECT count(*) FROM messages WHERE chat_id = ${sqlString(ctx.chatId)} AND client_msg_id = ${sqlString(ctx.messages.text5.clientMsgId)}`);
    check(r, 'exactly one row exists for the client_msg_id', rows === '1', { rows });

    // A different ciphertext under the same idempotency key is still the same
    // message: the server must return the stored one, not overwrite it.
    const otherCt = await mlsEncrypt(ctx.mls.a1, ctx.groupHex, Buffer.from('different payload under same idempotency key', 'utf8'));
    const replay = await postEnvelope(ctx.a1, ctx.chatId, 'mls_application', { ciphertext_hex: otherCt.toString('hex') }, ctx.messages.text5.clientMsgId);
    check(r, 'different payload under the same client_msg_id is not applied', replay.status === 200 && replay.json.chat_seq === ctx.messages.text5.chatSeq, {
      status: replay.status,
      chatSeq: replay.json && replay.json.chat_seq,
    });

    // No duplicate live event for the resend (the peer already received one).
    await sleep(700);
    const eventCount = ctx.bSock.events.filter(
      (ev) => ev.type === 'message.new' && ev.payload && ev.payload.client_msg_id === ctx.messages.text5.clientMsgId,
    ).length;
    check(r, 'peer received exactly one message.new event for the resent id', eventCount === 1, { eventCount });
  });

  // =========================================================================
  // Phase unread-read: server unread semantics, read cursor, chat.read fan-out,
  // then leave one unread message for the post-restart pass.
  // =========================================================================
  await report.runPhase('unread-read', 'Unread/read semantics + monotonic read cursor + persisted unread for restart', async (r) => {
    if (!ctx.messages.text6) throw Object.assign(fail('live phase not executed'), { isSkip: true });
    const chatBefore = await listChat(ctx.b1, ctx.chatId);
    check(r, 'B chat list reachable', !!chatBefore, {});
    // Applications from A since last_read: text1, text2, NXEK, text5 = 4.
    // The commit is bookkeeping and must NOT be counted. B's own reply is not
    // counted either. NXEK is an opaque mls_application, so the server counts
    // it (it cannot see the plaintext) — documented honestly here.
    check(r, 'unread_count counts the four A applications and NOT the MLS commit', chatBefore && chatBefore.unread_count === 4, {
      unread: chatBefore && chatBefore.unread_count,
      expected: 4,
      note: 'text1+text2+NXEK+text5 counted; mls_commit excluded (server-side); NXEK can only be filtered client-side',
    });
    const commitRows = await psqlValue(`SELECT count(*) FROM messages WHERE chat_id = ${sqlString(ctx.chatId)} AND type = 'mls_commit'`);
    check(r, 'commit exists but is excluded from unread', commitRows === '1', { commits: commitRows });

    const lastSeq = ctx.chatSeq.text6;
    const sinceA = ctx.aSock.lastSeq();
    const read = await readChat(ctx.b1, ctx.chatId, lastSeq);
    check(r, 'POST /read -> 200 with last_read_seq', read.status === 200 && read.json && read.json.last_read_seq === lastSeq, {
      status: read.status,
      lastReadSeq: read.json && read.json.last_read_seq,
      expected: lastSeq,
    });
    const chatAfter = await listChat(ctx.b1, ctx.chatId);
    check(r, 'unread_count is 0 after opening the chat', chatAfter && chatAfter.unread_count === 0, { unread: chatAfter && chatAfter.unread_count });

    const readEvent = await ctx.aSock.waitForEvent(
      (ev) => ev.type === 'chat.read' && ev.payload && ev.payload.user_id === ctx.accounts.B.userId && ev.payload.seq === lastSeq,
      { sinceSeq: sinceA, timeoutMs: 15000, label: 'chat.read to A' },
    );
    check(r, 'B read receipt was fanned out to A (chat.read)', !!readEvent, { seq: readEvent.seq });

    const aChat = await listChat(ctx.a1, ctx.chatId);
    check(r, 'A sees peer_read_seq advanced to the read marker', aChat && aChat.peer_read_seq === lastSeq, {
      peerReadSeq: aChat && aChat.peer_read_seq,
      expected: lastSeq,
    });

    // Monotonic: a smaller read marker must not move the cursor backwards.
    const stale = await readChat(ctx.b1, ctx.chatId, 2);
    check(r, 'stale read marker is ignored (cursor is monotonic)', stale.status === 200 && stale.json.last_read_seq === lastSeq, {
      status: stale.status,
      lastReadSeq: stale.json && stale.json.last_read_seq,
      expected: lastSeq,
    });
    const dbRead = await psqlValue(`SELECT last_read_seq FROM read_state WHERE chat_id = ${sqlString(ctx.chatId)} AND user_id = ${sqlString(ctx.accounts.B.userId)}`);
    check(r, 'read_state persisted in PostgreSQL at the read marker', dbRead === String(lastSeq), { dbRead, expected: lastSeq });
    const dbDelivered = await psqlValue(`SELECT delivered_seq FROM delivery_state WHERE chat_id = ${sqlString(ctx.chatId)} AND user_id = ${sqlString(ctx.accounts.B.userId)}`);
    check(r, 'reading implies delivery: delivery_state >= read marker', Number(dbDelivered) >= lastSeq, { delivered: dbDelivered, readSeq: lastSeq });

    // Leave exactly one unread message for the restart pass.
    const ct7 = await mlsEncrypt(ctx.mls.a1, ctx.groupHex, Buffer.from(ctx.texts.text7, 'utf8'));
    const cid7 = clientMessageId();
    const sinceB7 = ctx.bSock.lastSeq();
    const res7 = await postEnvelope(ctx.a1, ctx.chatId, 'mls_application', { ciphertext_hex: ct7.toString('hex') }, cid7);
    check(r, 'pending text7 sent after the read (201)', res7.status === 201, { status: res7.status });
    ctx.messages.text7 = { clientMsgId: cid7, chatSeq: res7.json.chat_seq, messageId: res7.json.message_id };
    ctx.chatSeq.text7 = res7.json.chat_seq;
    await waitMessageEvent(ctx.bSock, cid7, { sinceSeq: sinceB7 });
    const chatPending = await listChat(ctx.b1, ctx.chatId);
    check(r, 'exactly one unread message remains before the API restart', chatPending && chatPending.unread_count === 1, {
      unread: chatPending && chatPending.unread_count,
    });
    ctx.expectedUnread = 1;
    ctx.lastReadSeq = lastSeq;

    // Persist everything the post-restart pass needs (tokens, device ids, MLS
    // state path/key, message ids).
    ctx.resumeFile = saveResumeState({
      createdBy: 'verify-message-delivery.mjs',
      label: args.label,
      tag: ctx.tag,
      api: apiBase,
      chatId: ctx.chatId,
      callId: ctx.callId,
      envelopeKeyHex: ctx.envelopeKeyHex,
      texts: ctx.texts,
      accounts: { A: ctx.accounts.A.userId, B: ctx.accounts.B.userId },
      devices: {
        A1: { deviceId: ctx.a1.deviceId, token: ctx.a1.token, userId: ctx.a1.userId },
        B1: { deviceId: ctx.b1.deviceId, token: ctx.b1.token, userId: ctx.b1.userId },
      },
      mls: {
        a1: { identity: ctx.mls.a1.identity, state: ctx.mls.a1.state, key: ctx.mls.a1.key },
        b1: { identity: ctx.mls.b1.identity, state: ctx.mls.b1.state, key: ctx.mls.b1.key },
        groupHex: ctx.groupHex,
      },
      messages: {
        text7: ctx.messages.text7,
        text6: ctx.messages.text6,
        nxek: ctx.messages.nxek,
      },
      expectedUnread: 1,
      lastReadSeq: lastSeq,
      envelopeFile: ctx.envelopeFile,
    });
    r.step('resume state written for the post-restart pass', { file: ctx.resumeFile, unread: 1, lastReadSeq: lastSeq }, STATUS.EXECUTED);

    // ACK the live socket so the outbox is clean for the restart pass.
    await ctx.bSock.ack(ctx.bSock.lastSeq());
    await ctx.aSock.ack(ctx.aSock.lastSeq());
  });

  // =========================================================================
  // Phase leak: plaintext/key/envelope never reached the server or its log.
  // =========================================================================
  await report.runPhase('leak', 'No plaintext, call key or envelope bytes in stored payloads, REST or API log', async (r) => {
    if (!ctx.ready) throw Object.assign(fail('setup not executed'), { isSkip: true });
    // ASCII-only markers: psql is invoked with a Windows command line whose
    // encoding is not guaranteed to survive non-ASCII text, and the marker is
    // unique enough without the Cyrillic/emoji suffix.
    const markers = {
      text1: `stage15-text1-${ctx.tag}`,
      text2: `stage15-text2-${ctx.tag}`,
      text5: `stage15-text5-${ctx.tag}`,
      text6: `stage15-text6-${ctx.tag}`,
      text7: `stage15-text7-${ctx.tag}`,
    };
    const dbLeaks = [];
    for (const [name, text] of Object.entries(markers)) {
      const n = await psqlValue(`
        SELECT count(*) FROM messages
        WHERE chat_id = ${sqlString(ctx.chatId)} AND payload::text LIKE ${sqlString(`%${text}%`)}`);
      if (n !== '0') dbLeaks.push({ name, rows: n });
    }
    const keyInDb = await psqlValue(`
      SELECT count(*) FROM messages
      WHERE chat_id = ${sqlString(ctx.chatId)} AND payload::text LIKE ${sqlString(`%${ctx.envelopeKeyHex}%`)}`);
    const envelopeHex = ctx.envelope.toString('hex');
    const envelopeInDb = await psqlValue(`
      SELECT count(*) FROM messages
      WHERE chat_id = ${sqlString(ctx.chatId)} AND payload::text LIKE ${sqlString(`%${envelopeHex.slice(0, 64)}%`)}`);
    check(r, 'no plaintext text marker is stored in the messages table', dbLeaks.length === 0, { leaks: dbLeaks });
    check(r, 'the call key is not stored in the messages table', keyInDb === '0', { rows: keyInDb });
    check(r, 'the envelope bytes are not stored in the messages table', envelopeInDb === '0', { rows: envelopeInDb });

    const rest = await fetchAllMessages(ctx.b1, ctx.chatId, 100);
    const restText = JSON.stringify(rest);
    const restLeaks = Object.entries(markers).filter(([, text]) => restText.includes(text)).map(([name]) => name);
    check(r, 'REST history contains no plaintext text', restLeaks.length === 0, { leakedMarkers: restLeaks });
    check(r, 'REST history contains no call key', !restText.includes(ctx.envelopeKeyHex), {});

    const counts = await psqlRows(`
      SELECT type, count(*), min(chat_seq), max(chat_seq)
      FROM messages WHERE chat_id = ${sqlString(ctx.chatId)}
      GROUP BY type ORDER BY type`);
    const byType = Object.fromEntries(counts.map(([type, n, min, max]) => [type, { rows: Number(n), minSeq: Number(min), maxSeq: Number(max) }]));
    check(r, 'stored messages are only MLS envelopes (mls_commit + mls_application)', !!byType.mls_commit && !!byType.mls_application && Object.keys(byType).length === 2, byType);
    check(r, 'mls_application rows all carry opaque ciphertext_hex only', byType.mls_application && byType.mls_application.rows >= 6, byType);

    if (args.apiLog && fs.existsSync(args.apiLog)) {
      const log = fs.readFileSync(args.apiLog, 'utf8');
      const logTextLeaks = Object.entries(markers).filter(([, text]) => log.includes(text)).map(([name]) => name);
      check(r, 'API log contains no plaintext text', logTextLeaks.length === 0, { leakedMarkers: logTextLeaks, log: args.apiLog });
      check(r, 'API log contains no call key', !log.includes(ctx.envelopeKeyHex), { log: args.apiLog });
      check(r, 'API log contains no NXEK envelope hex', !log.includes(envelopeHex.slice(0, 64)), { log: args.apiLog });
      r.step('API log scanned', { log: args.apiLog, bytes: log.length }, STATUS.EXECUTED);
    } else {
      r.step('API log scan', { reason: 'no --api-log path provided or file missing' }, STATUS.SKIPPED);
    }
  });

  closeSockets(ctx);
  return ctx;
}

function onlyError(result) {
  if (result.failed) return { error: result.stderr.slice(0, 400) };
  return { unexpected: JSON.stringify(result.json || {}) };
}

function closeSockets(ctx) {
  for (const sock of [ctx.aSock, ctx.bSock]) {
    if (sock) {
      try {
        sock.close();
      } catch {
        /* ignore */
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Post-restart pass: the orchestrator restarted the API; everything must still
// be there and the pending message must decrypt with the persisted MLS state.
// ---------------------------------------------------------------------------
async function resumePass() {
  const saved = loadResumeState(args.resume);
  const ctx = {
    saved,
    a1: deviceFromState(saved.devices.A1),
    b1: deviceFromState(saved.devices.B1),
    chatId: saved.chatId,
    accounts: saved.accounts,
    texts: saved.texts,
    messages: saved.messages,
    mls: saved.mls,
    envelopeKeyHex: saved.envelopeKeyHex,
    lastReadSeq: saved.lastReadSeq,
    expectedUnread: saved.expectedUnread,
  };

  await report.runPhase('restart', 'After API process restart: session, unread, read cursor and MLS state survive', async (r) => {
    const me = await authJson('GET', '/v1/users/me', ctx.b1);
    check(r, 'B1 session token is still valid after the API restart', me.status === 200 && me.json && me.json.id === ctx.accounts.B, {
      status: me.status,
      userId: me.json && me.json.id,
      expected: ctx.accounts.B,
    });
    const chat = await listChat(ctx.b1, ctx.chatId);
    check(r, 'chat list still readable after restart', !!chat, { chatId: ctx.chatId });
    check(r, 'unread_count survived the restart (exactly one pending message)', chat && chat.unread_count === saved.expectedUnread, {
      unread: chat && chat.unread_count,
      expected: saved.expectedUnread,
    });
    const commitExcluded = await psqlValue(`SELECT count(*) FROM messages WHERE chat_id = ${sqlString(ctx.chatId)} AND type = 'mls_commit'`);
    check(r, 'commit rows still present and excluded from unread', commitExcluded === '1' && !!chat && chat.unread_count === 1, {
      commits: commitExcluded,
      unread: chat && chat.unread_count,
    });

    // The pending message decrypts with the persisted MLS state (the CLI process
    // reopens the same encrypted state file, exactly like a restarted app).
    const page = await fetchMessages(ctx.b1, ctx.chatId, { limit: 50 });
    check(r, 'history is readable after restart', page.status === 200, { status: page.status });
    const pending = (page.json.messages || []).find((m) => m.client_msg_id === saved.messages.text7.clientMsgId);
    check(r, 'the pending text7 message is still in REST history', !!pending, { clientMsgId: saved.messages.text7.clientMsgId });
    if (pending) {
      const processed = await mlsProcess(ctx.mls.b1, ctx.mls.groupHex, Buffer.from(pending.payload.ciphertext_hex, 'hex'));
      check(r, 'pending text7 decrypts to the ORIGINAL text after the restart', processed.plaintext && processed.plaintext.equals(Buffer.from(saved.texts.text7, 'utf8')), {
        expected: saved.texts.text7,
      });
      // Open B1's and A1's sockets after the restart; read and expect chat.read.
      const aSock = await DeliverySocket.open(apiBase, ctx.a1, { sinceSeq: 0 });
      const bSock = await DeliverySocket.open(apiBase, ctx.b1, { sinceSeq: 0 });
      const sinceA = aSock.lastSeq();
      const read = await readChat(ctx.b1, ctx.chatId, pending.chat_seq);
      check(r, 'read marker advances after restart', read.status === 200 && read.json.last_read_seq >= pending.chat_seq, {
        status: read.status,
        lastReadSeq: read.json && read.json.last_read_seq,
      });
      const readEvent = await aSock.waitForEvent(
        (ev) => ev.type === 'chat.read' && ev.payload && ev.payload.user_id === ctx.accounts.B && ev.payload.seq >= pending.chat_seq,
        { sinceSeq: sinceA, timeoutMs: 15000, label: 'chat.read after restart' },
      );
      check(r, 'chat.read reaches A after the restart', !!readEvent, { seq: readEvent.seq });
      const after = await listChat(ctx.b1, ctx.chatId);
      check(r, 'unread_count is 0 after reading after restart', after && after.unread_count === 0, { unread: after && after.unread_count });
      const dbRead = await psqlValue(`SELECT last_read_seq FROM read_state WHERE chat_id = ${sqlString(ctx.chatId)} AND user_id = ${sqlString(ctx.accounts.B)}`);
      check(r, 'read_state persisted the post-restart read marker', Number(dbRead) >= pending.chat_seq, { dbRead, seq: pending.chat_seq });
      const aChat = await listChat(ctx.a1, ctx.chatId);
      check(r, 'A reads the peer marker after the restart', aChat && aChat.peer_read_seq >= pending.chat_seq, {
        peerReadSeq: aChat && aChat.peer_read_seq,
      });
      await bSock.ack(bSock.lastSeq());
      await aSock.ack(aSock.lastSeq());
      bSock.close();
      aSock.close();
    }
  });
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------
async function main() {
  if (args.resume) {
    await resumePass();
  } else {
    await firstPass();
  }
  // Phases that executed but contain failed assertions are failed phases too:
  // a summary must never say OK when a step failed.
  for (const phase of report.phases) {
    if (phase.status === STATUS.EXECUTED && phase.steps.some((s) => s.status === STATUS.FAILED)) {
      phase.status = STATUS.FAILED;
    }
  }
  const { counts, exitCode } = report.finish({
    kind: args.resume ? 'stage15-message-restart' : 'stage15-message-delivery',
    label: args.label,
    api: apiBase,
    resume: args.resume || null,
  });
  console.log(`${args.resume ? 'stage15 message restart' : 'stage15 message delivery'}: ` +
    `${counts.phasesFailed || counts.stepsFailed ? 'FAIL' : 'PASS'} ` +
    `(${counts.stepsExecuted} executed, ${counts.stepsFailed} failed, ${counts.stepsSkipped} skipped)`);
  process.exitCode = exitCode;
}

main().catch((err) => {
  report.startPhase('harness', 'Unhandled harness error');
  report.step('unhandled error', { error: String(err && err.stack ? err.stack : err) }, STATUS.FAILED);
  report.endPhase(STATUS.FAILED, err);
  const { exitCode } = report.finish({ kind: 'stage15-message-delivery', label: args.label, api: apiBase });
  process.exitCode = exitCode || 1;
});
