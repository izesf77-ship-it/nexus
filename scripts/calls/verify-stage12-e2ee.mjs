#!/usr/bin/env node
/**
 * NEXUS calls: stage-12 independent verification of the NXEK / peer-confirmed
 * E2EE lifecycle wiring.
 *
 * This is NOT a device test and NOT a runtime proof of the shared Swift core:
 * there is no Swift/Kotlin toolchain and no phone on this host, so device
 * execution stays BLOCKED (the Swift unit tests that cover the same behaviours
 * are compiled and run by the iOS CI workflow; see `tests.*` checks and
 * docs/calls/TESTING.md §17).
 *
 * What this script *does* prove, from source, with falsifiable checks:
 *   - NXEK send/receive: the v1 envelope is recognised after MLS decryption
 *     *before* the JSON/UTF-8 chat branch on BOTH platforms' decrypt paths,
 *     routed to the call layer, and never rendered/cached as a chat message;
 *   - the send path is a real MLS application message (type mls_application,
 *     raw envelope bytes encrypted, no group mutation), sent once per epoch;
 *   - peer gate is mandatory: `session.isE2EE` / the active phase require
 *     SDK-confirmed E2EE AND the verified peer envelope for the installed
 *     epoch (a merely installed key is never E2EE), with bounded timeouts that
 *     end the call fail-closed;
 *   - envelope negatives: wrong call/group, stale epoch, duplicate (idempotent),
 *     newer epoch (rotation), early envelope (bounded TTL queue), malformed
 *     (dropped, not rendered) and provider rejection (bounded retry -> fail);
 *   - SDK failure gate, rotation success/failure, retire on terminal,
 *     reconnect re-derive/resend and no stale-key continuation;
 *   - no key/envelope material in UI state, logs or persistence, and the
 *     server has no NXEK/key knowledge (server-side evidence is executed by
 *     the browser E2E no-leak phase through scripts/calls/e2e-stage12.ps1).
 *
 * Runtime phases (cargo/go/browser E2E/MLS E2E) are NOT executed here: they
 * are executed and evidenced by `scripts/calls/e2e-stage12.ps1`, which calls
 * this verifier as its static phase. A check that cannot be proven here is
 * INFO/BLOCKED, never PASS.
 *
 * Usage:
 *   node scripts/calls/verify-stage12-e2ee.mjs
 *   node scripts/calls/verify-stage12-e2ee.mjs --json-only
 *   node scripts/calls/verify-stage12-e2ee.mjs --report-dir .tools/call-harness/logs
 *
 * Exit code: 0 = no FAIL (INFO allowed), 1 = at least one FAIL. Output:
 * `stage12-e2ee-report.json` in the report dir.
 */

import fs from 'node:fs';
import { checkResetSequences } from './lib/reset-sequence-check.mjs';
import path from 'node:path';
import process from 'node:process';

const args = process.argv.slice(2);
const jsonOnly = args.includes('--json-only');
let reportDir = '.tools/call-harness/logs';
const rdIdx = args.indexOf('--report-dir');
if (rdIdx >= 0 && args[rdIdx + 1]) reportDir = args[rdIdx + 1];

const root = process.cwd();
const checks = [];

function add(id, title, status, details = {}) {
  checks.push({ id, title, status, details });
}

function info(id, title, blocker, details = {}) {
  add(id, title, 'INFO', { blocker, ...details });
}

function fail(id, title, reason, details = {}) {
  add(id, title, 'FAIL', { reason, ...details });
}

// ---------------------------------------------------------------------------
// Repo reading helpers
// ---------------------------------------------------------------------------

const cache = new Map();
function read(rel) {
  if (cache.has(rel)) return cache.get(rel);
  const full = path.join(root, rel);
  let text = '';
  try {
    text = fs.readFileSync(full, 'utf8');
  } catch {
    text = '';
  }
  cache.set(rel, text);
  return text;
}
function exists(rel) {
  return fs.existsSync(path.join(root, rel));
}
function filesUnder(rel) {
  const out = [];
  const walk = (d) => {
    if (!fs.existsSync(d)) return;
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else out.push(path.relative(root, p).replaceAll('\\', '/'));
    }
  };
  walk(path.join(root, rel));
  return out;
}
function find(text, re) {
  const m = text.match(re);
  if (!m) return null;
  return {
    text: m[0],
    line: text.slice(0, m.index).split('\n').length,
  };
}
function findAll(text, re) {
  return [...text.matchAll(re)].map((m) => ({
    text: m[0],
    line: text.slice(0, m.index).split('\n').length,
  }));
}
function count(text, re) {
  const flags = re.flags.includes('g') ? re.flags : `${re.flags}g`;
  return (text.match(new RegExp(re.source, flags)) || []).length;
}
/** Extract `{ ... }` body of the declaration matching `declRe` (brace matched). */
function fnBody(text, declRe) {
  const m = declRe.exec(text);
  if (!m) return null;
  const open = text.indexOf('{', m.index + m[0].length - 1);
  if (open < 0) return null;
  let depth = 0;
  for (let i = open; i < text.length; i += 1) {
    const ch = text[i];
    if (ch === '{') depth += 1;
    else if (ch === '}') {
      depth -= 1;
      if (depth === 0) return text.slice(open, i + 1);
    }
  }
  return null;
}
function requireFiles(relList) {
  const missing = relList.filter((r) => !exists(r));
  if (missing.length) throw new Error(`missing required file(s): ${missing.join(', ')}`);
}
function expect(cond, reason, details = {}) {
  if (!cond) throw new Error(reason);
  return details;
}

// Shorthand sources the checks below read.
const F = {
  service: 'ios/Nexus/CallsCore/NXCallService.swift',
  e2ee: 'ios/Nexus/CallsCore/NXCallE2EE.swift',
  platform: 'ios/Nexus/CallsCore/NXCallPlatform.swift',
  domain: 'ios/Nexus/CallsCore/NXCallDomain.swift',
  mls: 'ios/Nexus/Core/MLSChat.swift',
  crypto: 'ios/Nexus/Crypto/CryptoBridge.swift',
  app: 'ios/Nexus/App/NexusApp.swift',
  callScreens: 'ios/Nexus/Features/Calls/CallScreens.swift',
  callTests: 'ios/Tests/CallTests.swift',
  providerTests: 'ios/Tests/CallE2EEProviderTests.swift',
  routingTests: 'ios/Tests/MLSChatRoutingTests.swift',
  androidApp: 'Sources/NexusAndroid/NexusAndroidApp.swift',
  androidSession: 'Sources/NexusAndroid/Session.swift',
  androidCenter: 'Sources/NexusAndroid/AndroidCallCenter.swift',
  androidPlatform: 'Sources/NexusAndroid/AndroidCallPlatform.swift',
  androidScreen: 'Sources/NexusAndroid/AndroidCallScreen.swift',
  androidMediaClient: 'Sources/NexusAndroid/AndroidLiveKitCallClient.swift',
  kotlinBridge: 'Android/app/src/main/kotlin/LiveKitBridge.kt',
  kotlinSession: 'Android/app/src/main/kotlin/LiveKitCallSession.kt',
  kotlinE2ee: 'Android/app/src/main/kotlin/LiveKitE2EE.kt',
  rustCall: 'crates/nexus-crypto/src/call.rs',
  rustCallKeys: 'crates/nexus-crypto/tests/call_keys.rs',
  projectYml: 'ios/project.yml',
  iosCi: '.github/workflows/ios-unsigned-ipa.yml',
};

function src(name) {
  const text = read(F[name]);
  if (!text) throw new Error(`cannot read ${F[name]}`);
  return text;
}

// ===========================================================================
// 1. NXEK send / receive
// ===========================================================================

function checkParseHelper() {
  const cb = src('crypto');
  const parse = find(cb, /static func parseCallKeyEnvelope\(_ plaintext: Data\) -> NXCallKeyEnvelope\?/);
  expect(parse, 'CryptoBridge.parseCallKeyEnvelope(_:) is missing');
  // The parser must check the magic AND version/kind AND exact length bounds.
  const body = fnBody(cb, /static func parseCallKeyEnvelope/);
  expect(body, 'cannot extract parseCallKeyEnvelope body');
  expect(/ascii: "N"\)[\s\S]{0,80}ascii: "X"\)[\s\S]{0,80}ascii: "E"\)[\s\S]{0,80}ascii: "K"\)/.test(body),
    'parseCallKeyEnvelope does not check the NXEK magic bytes');
  expect(/callKeyEnvelopeVersion/.test(body) && /callKeyEnvelopeKind/.test(body),
    'parseCallKeyEnvelope does not check version/kind');
  expect(/raw\.count == total/.test(body) || /count == total/.test(body),
    'parseCallKeyEnvelope does not enforce the exact v1 length (trailing bytes accepted)');
  expect(/static func isCallKeyEnvelope\(_ plaintext: Data\) -> Bool/.test(cb),
    'CryptoBridge.isCallKeyEnvelope is missing');
  expect(/struct NXCallKeyEnvelope/.test(cb) && /let groupId: String/.test(cb) &&
    /let callId: String/.test(cb) && /let epoch: UInt64/.test(cb),
    'NXCallKeyEnvelope(groupId,callId,epoch) header type is missing');
  return { parserLine: parse.line };
}

function checkRouteFilter() {
  const mls = src('mls');
  const route = find(mls, /static func routeDecryptedApplicationPlaintext\(_ plaintext: Data,\s*chatId: String\) -> Bool/);
  expect(route, 'MLSChat.routeDecryptedApplicationPlaintext is missing');
  const body = fnBody(mls, /static func routeDecryptedApplicationPlaintext/);
  expect(body, 'cannot extract routeDecryptedApplicationPlaintext');
  expect(/CryptoBridge\.parseCallKeyEnvelope\(plaintext\)/.test(body),
    'the routing filter does not use the CryptoBridge NXEK parser');
  expect(/return true/.test(body),
    'the routing filter does not report NXEK as consumed');
  expect(/hasCallKeyMagic\(plaintext\)|looksLikeCallKeyControl\(plaintext\)/.test(body),
    'malformed NXEK (magic but bad header/length) is not filtered out of chat');
  expect(/deliverCallKeyEnvelope\(/.test(body),
    'valid NXEK plaintext is not delivered to the call layer');
  const malformedBranch = body.slice(
    Math.max(body.indexOf('hasCallKeyMagic(plaintext)'), body.indexOf('looksLikeCallKeyControl(plaintext)')));
  expect(/NexusLog\.error/.test(malformedBranch) && /return true/.test(malformedBranch),
    'malformed NXEK is not dropped with an explicit consumed/filtered result');
  const magic = fnBody(mls, /private static func (?:hasCallKeyMagic|looksLikeCallKeyControl)\(_ plaintext: Data\) -> Bool/);
  expect(magic, 'malformed-NXEK magic helper missing (malformed NXEK would fall through to chat)');
  expect(/prefix\(/.test(magic) && /UInt8\(ascii: "N"\)/.test(magic),
    'the magic helper does not detect the NXEК magic prefix');
  expect(/callKeyEnvelopeVersion/.test(magic) && /callKeyEnvelopeKind/.test(magic),
    'the magic helper does not restrict malformed-drop to known service versions/kinds (chat text starting with NXEК must still render)');
  return { routingLine: route.line };
}

function checkIosHistoryRouting() {
  const mls = src('mls');
  const decode = fnBody(mls, /private func decodeText\(_ item: APIMessage, chatId: String, saved: Bool,\s*transport: String = "rest"\) -> ChatMessage\?/);
  expect(decode, 'MLSChat.decodeText is missing');
  const routeAt = decode.indexOf('routeDecryptedApplicationPlaintext');
  const jsonAt = decode.indexOf('JSONDecoder().decode(NXMessagePayload.self');
  expect(routeAt >= 0, 'MLSChat.decodeText does not route NXEK plaintexts');
  expect(jsonAt >= 0, 'MLSChat.decodeText has no chat JSON branch (unexpected)');
  expect(routeAt < jsonAt, 'NXEK routing happens AFTER the chat JSON/UTF-8 branch');
  expect(/return nil/.test(decode.slice(routeAt)),
    'MLSChat.decodeText does not drop NXEK from history (no nil return after routing)');
  // live/current-chat decrypt path in AppSession
  const app = src('app');
  const decrypt = fnBody(app, /private func decrypt\(_ item: APIMessage, chatId: String,\s*transport: String = "rest"\) -> NXMessagePayload\?/);
  expect(decrypt, 'AppSession.decrypt (iOS live paths) is missing');
  const aRoute = decrypt.indexOf('routeDecryptedApplicationPlaintext');
  const aJson = decrypt.indexOf('JSONDecoder().decode(NXMessagePayload.self');
  expect(aRoute >= 0 && aJson >= 0, 'AppSession.decrypt does not route NXEK before the chat branch');
  expect(aRoute < aJson, 'AppSession.decrypt routes NXEK AFTER the chat JSON branch');
  expect(/return nil/.test(decrypt.slice(aRoute)),
    'AppSession.decrypt does not drop NXEK from message/cache history');
  // Every MLS application plaintext decrypt site in the iOS target must route.
  const sites = [];
  for (const rel of ['ios/Nexus/App/NexusApp.swift', 'ios/Nexus/Core/MLSChat.swift']) {
    for (const hit of findAll(read(rel), /process\(groupId:[^)]*message: data\)/g)) {
      sites.push({ rel, line: hit.line });
    }
  }
  expect(sites.length >= 2, `expected >=2 plaintext decrypt sites, found ${sites.length}`);
  const unRouted = [];
  for (const site of sites) {
    const text = read(site.rel);
    const window = text.slice(Math.max(0, text.indexOf('\n', 0) + 0), text.length);
    const lineStart = text.split('\n').slice(0, site.line - 1).join('\n').length;
    // look at the ~40 lines after the decrypt site for the routing call
    const after = window.slice(
      Math.max(0, lineStart),
      Math.max(0, lineStart) + 4000,
    );
    if (!/routeDecryptedApplicationPlaintext/.test(after)) {
      unRouted.push(site);
    }
  }
  expect(unRouted.length === 0,
    `MLS plaintext decrypt site(s) without NXEK routing: ${JSON.stringify(unRouted)}`);
  return { sites: sites.length };
}

function checkAndroidReceive() {
  const center = src('androidCenter');
  const session = src('androidSession');
  // Android reads chat over REST; during a call the call screen replaces the
  // chat, so the WS payload for the call chat must be fed into MLSChat.decode.
  const route = find(center, /func routeLiveCallKeyPayload|routeLiveCallKeyPayload\(/);
  expect(route, 'AndroidCallCenter does not route live MLS payloads to MLSChat during a call');
  expect(/ingestLiveCallMessage/.test(center),
    'AndroidCallCenter does not hand the call-chat payload to Session.ingestLiveCallMessage');
  expect(/NXCallService\.shared\.session\?\.chatID/.test(center),
    'Android live routing is not bound to the current call chat');
  expect(/case \.incoming, \.outgoing, \.connecting, \.active:/.test(center),
    'Android live routing is not limited to the live call phases');
  expect(/case \.idle, \.ended, \.failed:/.test(center),
    'Android live routing does not stop outside live call phases');
  // Stage 15 evolved the Android live-ingest contract from Bool to
  // LiveIngestResult (applied / retry / notApplicable) so the realtime ACK
  // layer can decline to ACK an event whose MLS state did not apply. The
  // invariant this check exists for is unchanged: the item must go through the
  // shared MLSChat decode (which routes NXEK), and an NXEK-only item must be
  // consumed instead of surfacing as chat. `retry` is the new explicit
  // "not applied, resync history and repeat" path.
  const entry = fnBody(session, /func ingestLiveCallMessage\(_ item: APIMessage, chatId: String\) async -> LiveIngestResult/);
  expect(entry && entry.replace(/\s+/g, ' ') === '{ await ingestLiveMessage(item, chatId: chatId) }',
    'Session.ingestLiveCallMessage must forward the same item and return the shared result');
  const ingest = fnBody(session, /func ingestLiveMessage\(_ item: APIMessage, chatId: String\) async -> LiveIngestResult/);
  expect(ingest && /let report = chatCore\.decodeWithReport\(\[item\], chat: target, transport: "ws"\)/.test(ingest),
    'Session.ingestLiveMessage does not route the realtime item through shared MLSChat');
  const filtered = fnBody(ingest, /if report\.filteredCallKeyCount > 0/);
  expect(filtered && /return \.applied\s*}$/.test(filtered) && !/cacheDecoded|messages\.append/.test(filtered),
    'Filtered call items must be consumed without entering history');
  const retry = fnBody(ingest, /if unresolved\s*\{/);
  expect(/let unresolved = !report\.unresolvedApplications\.isEmpty \|\| !report\.unresolvedCommits\.isEmpty/.test(ingest)
    && retry && /return \.retry\s*}$/.test(retry), 'Unresolved items must request retry');
  // The shared Swift routing is the only place; Android must not re-implement it.
  expect(!/parseCallKeyEnvelope/.test(session) && !/parseCallKeyEnvelope/.test(center),
    'Android re-implements NXEK parsing instead of using the shared MLSChat routing');
  return { routeLine: route.line };
}

function checkSendPath() {
  const mls = src('mls');
  const send = find(mls, /func sendCallKeyEnvelope\(_ envelope: Data, to chat: APIChat\) async throws -> SendResult/);
  expect(send, 'MLSChat.sendCallKeyEnvelope is missing');
  const body = fnBody(mls, /func sendCallKeyEnvelope\(_ envelope: Data, to chat: APIChat\)/);
  expect(body, 'cannot extract sendCallKeyEnvelope');
  expect(/callKeySendRequest\(/.test(body), 'send path does not build the MLS application request');
  expect(!/ensureGroup/.test(body),
    'send path calls ensureGroup: a call must not mutate MLS membership');
  expect(!/JSONEncoder|NXMessagePayload/.test(body),
    'send path JSON-wraps the envelope instead of sending the raw NXEK bytes');
  const req = fnBody(mls, /static func callKeySendRequest\(\s*_ envelope: Data,/);
  expect(req, 'MLSChat.callKeySendRequest (testable wire contract) is missing');
  expect(/type: "mls_application"/.test(req), 'call-key send request is not type mls_application');
  expect(/encrypt\(chatId, envelope\)/.test(req),
    'call-key send request does not encrypt the raw envelope bytes');
  expect(/groupEpoch != nil/.test(req),
    'call-key send request does not fail closed when the MLS group is missing');
  expect(/CiphertextPayload\(ciphertextHex: ciphertext\.hexString\)/.test(req),
    'call-key send request does not send an opaque MLS ciphertext payload');
  return { sendLine: send.line };
}

function checkServiceSendOncePerEpoch() {
  const s = src('service');
  const send = find(s, /private func sendCallKeyEnvelope\(chatID: String, callID: String,/);
  expect(send, 'NXCallService.sendCallKeyEnvelope is missing');
  const body = fnBody(s, /private func sendCallKeyEnvelope\(chatID: String, callID: String,/);
  expect(body, 'cannot extract service sendCallKeyEnvelope');
  expect(/keyProvider\.callKeyEnvelope\(/.test(body),
    'service does not build the envelope through the MLS provider');
  expect(/sentCallKeyEnvelopeEpochs\.contains\(expectedEpoch\)/.test(body),
    'service does not dedupe envelope sends per epoch');
  expect(/sentCallKeyEnvelopeCount \+= 1/.test(body),
    'service does not track envelope sends (test diagnostic missing)');
  expect(/callKeySender/.test(body), 'service does not use the callKeySender transport');
  expect(/sender\(envelopeBytes, chatID\)/.test(body),
    'service does not pass the envelope bytes to the sender');
  expect(/e2eeFailure\(/.test(body),
    'a failed envelope build/send is not terminal (fail closed)');
  const start = fnBody(s, /private func startMediaConnection\(_ call: APICall\)/);
  expect(start, 'startMediaConnection missing');
  const normalized = start.replace(/\s+/g, ' ');
  const group = normalized.indexOf('guard let groupID = resolvedGroupID(call)');
  const material = normalized.indexOf('guard let e2eeMaterial = resolveE2EEKeyMaterial(for: call)');
  const first = normalized.indexOf('sendCallKeyEnvelope(chatID: groupID, callID: callID, expectedEpoch: e2eeMaterial.epoch)');
  const drain = normalized.indexOf('drainEarlyCallKeyEnvelopes(callID: callID, groupID: groupID)');
  expect(group >= 0 && material > group && first > material && drain > first,
    'Expected group resolution, initial export, send for the same epoch and early envelope drain in order');
  return { sendLine: send.line };
}

function checkIosSenderWiring() {
  const app = src('app');
  const attach = find(app, /NXCallService\.shared\.attach\(/g);
  expect(attach, 'AppSession does not attach NXCallService');
  expect(/keyProvider: keyProvider/.test(app),
    'iOS app does not pass the protocol key provider (NXCallKeyProviderAdapter)');
  expect(/NXCallKeyProviderAdapter\(/.test(app),
    'iOS app does not construct NXCallKeyProviderAdapter');
  expect(/callKeySender: \{/.test(app),
    'iOS app does not pass a callKeySender closure');
  expect(!/e2eeKeyProvider:\s*\{/.test(app),
    'iOS app still attaches the legacy e2eeKeyProvider closure (no epoch/envelope/retire)');
  expect(/mlsChat\.sendCallKeyEnvelope\(envelope, to: chat\)/.test(app),
    'iOS sender does not send the envelope through MLSChat.sendCallKeyEnvelope');
  expect(/guard let chat = await resolveChat\(chatId: chatId\) else/.test(app),
    'iOS sender resolves the chat nil-silently instead of failing closed');
  return { attachSites: (app.match(/NXCallService\.shared\.attach\(/g) || []).length };
}

function checkAndroidSenderWiring() {
  const a = src('androidApp');
  const p = src('androidPlatform');
  const sess = src('androidSession');
  expect(/makeCallKeySender\(session:/.test(a),
    'Android app does not pass callKeySender at attach');
  expect(/callKeySender:/.test(a), 'Android app attach has no callKeySender argument');
  expect(!/e2eeKeyProvider:/.test(a),
    'Android app still passes the legacy e2eeKeyProvider closure');
  const sender = find(p, /static func makeCallKeySender\(session: Session\) -> NXCallKeyEnvelopeSender/);
  expect(sender, 'AndroidCallPlatform.makeCallKeySender is missing');
  expect(/session\.sendCallKeyEnvelope\(envelope, groupId: groupId\)/.test(p),
    'Android sender does not go through Session.sendCallKeyEnvelope');
  const send = fnBody(sess, /func sendCallKeyEnvelope\(_ envelope: Data, groupId: String\) async throws/);
  expect(send, 'Session.sendCallKeyEnvelope is missing');
  expect(/guard let mls = chat else \{ throw/.test(send), 'Android sender does not fail closed without MLS');
  expect(/guard let target = await callKeyChat\(groupId: groupId\) else \{/.test(send),
    'Android sender does not fail closed when the call chat cannot be resolved');
  expect(/mls\.sendCallKeyEnvelope\(envelope, to: target\)/.test(send),
    'Android sender does not use MLSChat.sendCallKeyEnvelope');
  return { senderLine: sender.line };
}

// ===========================================================================
// 2. Not in history / UI / cache
// ===========================================================================

function checkNotInHistory() {
  const mls = src('mls');
  // decodeText can only produce a ChatMessage on the non-NXEK path.
  const decode = fnBody(mls, /private func decodeText\(_ item: APIMessage, chatId: String, saved: Bool,\s*transport: String = "rest"\) -> ChatMessage\?/);
  const routeAt = decode.indexOf('routeDecryptedApplicationPlaintext');
  const returnNil = decode.indexOf('return nil', routeAt);
  const chatMessageAt = decode.indexOf('return ChatMessage(');
  expect(routeAt >= 0 && returnNil > routeAt && chatMessageAt > returnNil,
    'decodeText order wrong: NXEK must return nil before any ChatMessage is built');
  // The valid-NXEK branch is filtered regardless of the handler result.
  const handlerCall = mls.indexOf('deliverCallKeyEnvelope(plaintext');
  const trueReturn = mls.indexOf('return true', handlerCall);
  expect(handlerCall >= 0 && trueReturn > handlerCall,
    'routeDecryptedApplicationPlaintext does not return true after delivering NXEK');
  // App-level live decode drops it too.
  const app = src('app');
  expect(/routeDecryptedApplicationPlaintext\(processed\.1, chatId: chatId\)\)?\s*\{\s*return nil/.test(
    app.replace(/\s+/g, ' ')),
    'iOS AppSession does not drop NXEK from the live message path');
  // The envelope must not be stored in UI/session state or cached.
  const domain = src('domain');
  const sessionBody = fnBody(domain, /struct NXCallSession: Identifiable, Equatable/);
  expect(sessionBody, 'NXCallSession struct missing');
  expect(!/key|envelope|nxek/i.test(sessionBody.replace(/\/\/.*$/gm, '')),
    'NXCallSession stores key/envelope material in UI state');
  return {};
}

function checkNoEnvelopePersistence() {
  const app = src('app');
  const mls = src('mls');
  // The envelope must only reach MLSChat.sendCallKeyEnvelope (MLS encrypt) and
  // must never be persisted to UserDefaults/Keychain/cache in the call-key path.
  const persistenceRe = /UserDefaults|NSUserDefaults|Keychain|writeToFile|saveMessages/i;
  const lines = app.split('\n');
  const leaky = [];
  for (let i = 0; i < lines.length; i += 1) {
    if (!persistenceRe.test(lines[i])) continue;
    const window = lines.slice(Math.max(0, i - 2), i + 3).join('\n');
    if (/(callKeyEnvelope|sendCallKeyEnvelope|NXCallKeyEnvelope|envelopeBytes|callKeyMLSChat)/.test(window)) {
      leaky.push(`NexusApp.swift:${i + 1}: ${lines[i].trim().slice(0, 120)}`);
    }
  }
  expect(leaky.length === 0, `iOS app persists call-key envelope material: ${leaky.join(' | ')}`);
  expect(!persistenceRe.test(checkResetSequences(mls, app)), 'MLSChat persists call-key envelope material');
  // Envelope bytes are wiped after send.
  const send = fnBody(src('service'), /private func sendCallKeyEnvelope\(chatID: String, callID: String,/);
  expect(/envelopeBytes\.resetBytes\(in: 0\.\.<envelopeBytes\.count\)/.test(send),
    'envelope bytes are not zeroized after send');
  expect(/discarded\.resetBytes\(in: 0\.\.<discarded\.count\)/.test(send),
    'discarded envelope bytes are not zeroized when no sender exists');
  // Early-envelope queue is wiped on terminal.
  const clear = fnBody(src('service'), /private func clearE2EELifecycleForTerminal\(/);
  expect(clear, 'clearE2EELifecycleForTerminal is missing');
  expect(/wipeEarlyCallKeyEnvelopes\(\)/.test(clear),
    'terminal state does not wipe queued early envelopes');
  return {};
}

// ===========================================================================
// 3. Peer gate mandatory
// ===========================================================================

function checkPeerGate() {
  const s = src('service');
  const gate = fnBody(s, /private func reevaluateE2EEGate\(/);
  expect(gate, 'reevaluateE2EEGate missing');
  expect(/sdkReady && peerReady/.test(gate),
    'gate does not require BOTH SDK-confirmed E2EE and the verified peer envelope');
  expect(/confirmedPeerE2EEKeyEpoch == installedE2EEKeyEpoch/.test(gate),
    'gate does not bind the peer confirmation epoch to the installed key epoch');
  const trueAssigns = findAll(s, /isE2EE = true/g);
  expect(trueAssigns.length === 1,
    `isE2EE=true is assigned in ${trueAssigns.length} places; it must only be set by the gate`);
  const gateLine = s.slice(0, s.indexOf('private func reevaluateE2EEGate')).split('\n').length;
  expect(trueAssigns[0].line > gateLine,
    'isE2EE=true assignment is not inside/after the single gate function');
  expect(/private func activate\(\)/.test(s), 'activate() missing');
  const activateCalls = findAll(s, /(?<![A-Za-z0-9_])activate\(\)/g);
  expect(activateCalls.length >= 2,
    'activate() is not called from the gate (expected gate + definition)');
  // CallKit connected strictly after media+E2EE (inside activate()).
  const activate = fnBody(s, /private func activate\(\)/);
  expect(/reportConnected/.test(activate),
    'CallKit connected report is not gated behind activate() (media+E2EE)');
  return { gateLine, isE2EEAssignments: trueAssigns.length };
}

function checkGateTimeout() {
  const s = src('service');
  const handshake = fnBody(s, /private func armE2EEHandshakeTimeout\(\)/);
  expect(handshake, 'armE2EEHandshakeTimeout missing');
  expect(/session\?\.isE2EE != true/.test(handshake),
    'handshake timeout does not require the gate to still be closed');
  expect(/e2eeFailure\(/.test(handshake),
    'handshake timeout does not end the call fail-closed');
  const rotation = fnBody(s, /private func armE2EERotationTimeout\(\)/);
  expect(rotation, 'armE2EERotationTimeout missing');
  expect(/e2eeFailure\(/.test(rotation), 'rotation timeout does not end the call');
  expect(/Продолжение на старом ключе запрещено|старом ключе/.test(rotation) ||
    /e2eeFailure\("E2EE rotation failed/.test(rotation),
  'rotation timeout does not document/implement no stale-key continuation');
  return {};
}

function checkSdkFailureGate() {
  const s = src('service');
  const apply = fnBody(s, /private func applyE2EEState\(_ state: NXCallE2EEState\)/);
  expect(apply, 'applyE2EEState missing');
  expect(/case \.active:[\s\S]*sdkE2EEConfirmed = true[\s\S]*reevaluateE2EEGate\(\)/.test(apply),
    'SDK E2EE active does not set sdkE2EEConfirmed and re-evaluate the gate');
  expect(/case \.failed\(let reason\):[\s\S]*sdkE2EEConfirmed = false[\s\S]*updateSession \{ \$0\.isE2EE = false \}[\s\S]*e2eeFailure\(/.test(apply),
    'SDK E2EE failure does not close the gate and end the call fail-closed');
  expect(/case \.inactive:[\s\S]*sdkE2EEConfirmed = false/.test(apply),
    'SDK E2EE inactive does not close the gate');
  // No plaintext fallback: media connect is unreachable without key material.
  const start = fnBody(s, /private func startMediaConnection\(_ call: APICall\)/);
  const guardAt = start.indexOf('guard let e2eeMaterial = resolveE2EEKeyMaterial(for: call) else');
  const connectAt = start.indexOf('client.connect(');
  expect(guardAt >= 0, 'startMediaConnection does not fail closed when the E2EE key is missing');
  expect(connectAt > guardAt, 'media connect happens before the E2EE key guard');
  expect(/e2eeKey: key/.test(start) || /e2eeKey: key\b/.test(start),
    'media connect does not receive the exported raw key');
  return {};
}

// ===========================================================================
// 4. Envelope matrix (wrong/wrong-call/wrong-group/stale/duplicate/early)
// ===========================================================================

function checkEnvelopeWrongCallGroup() {
  const s = src('service');
  const handler = fnBody(s, /func handleCallKeyPayload\(_ bytes: Data, envelope: NXCallKeyEnvelope\) -> Bool/);
  expect(handler, 'NXCallService.handleCallKeyPayload missing');
  expect(/envelope\.callId == callID, envelope\.groupId == chatID/.test(handler),
    'envelope is not bound to the current call_id AND MLS group_id');
  expect(/return true/.test(handler),
    'foreign NXEK is not reported as consumed/filtered');
  expect(!/confirmedPeerE2EEKeyEpoch = /.test(handler),
    'foreign envelope can set peer confirmation outside the rejection path');
  return {};
}

function checkEnvelopeEpochs() {
  const s = src('service');
  const process = fnBody(s, /private func processCallKeyEnvelope\(/);
  expect(process, 'processCallKeyEnvelope missing');
  expect(/envelope\.epoch >= installedE2EEKeyEpoch/.test(process),
    'stale epoch envelopes are not rejected');
  expect(/envelope\.epoch > installedE2EEKeyEpoch[\s\S]*beginEpochRotation/.test(process),
    'newer-epoch envelopes do not trigger the rotation path');
  expect(/keyProvider\.acceptCallKeyEnvelope\(/.test(process),
    'incoming envelope is not verified through the MLS provider');
  expect(/verified\.zeroize\(\)/.test(process),
    'verified key material from accept is not zeroized');
  expect(/verifiedEpoch == installedE2EEKeyEpoch/.test(process),
    'verified envelope epoch is not required to equal the installed epoch');
  expect(/confirmedPeerE2EEKeyEpoch == verifiedEpoch[\s\S]{0,200}return/.test(process),
    'duplicate same-epoch envelopes are not idempotent');
  expect(/confirmedPeerE2EEKeyEpoch = verifiedEpoch/.test(process),
    'peer confirmation epoch is never set from a verified envelope');
  return {};
}

function checkEnvelopeBoundedRejection() {
  const s = src('service');
  const handler = fnBody(s, /private func handleCallKeyAcceptError\(/);
  expect(handler, 'handleCallKeyAcceptError missing');
  expect(/case \.epochMismatch[\s\S]{0,200}beginEpochRotation/.test(handler),
    'epochMismatch does not take the rotation path');
  expect(/case \.envelopeMismatch[\s\S]{0,200}noteHandshakeRejection/.test(handler),
    'envelopeMismatch is not retried with a bound');
  expect(/case \.confirmationFailed[\s\S]{0,200}noteHandshakeRejection/.test(handler),
    'confirmationFailed is not retried with a bound');
  const note = fnBody(s, /private func noteHandshakeRejection\(/);
  expect(note, 'noteHandshakeRejection missing');
  expect(/handshakeRejectionCount >= 3/.test(note),
    'handshake rejections are not bounded (no terminal fail after 3)');
  expect(/e2eeFailure\(/.test(note), 'bounded rejection exhaustion is not terminal');
  return {};
}

function checkEarlyEnvelopes() {
  const s = src('service');
  const enqueue = fnBody(s, /private func enqueueEarlyCallKeyEnvelope\(/);
  expect(enqueue, 'enqueueEarlyCallKeyEnvelope missing');
  expect(/earlyCallKeyEnvelopeKey\(callID: envelope\.callId,\s*groupID: envelope\.groupId\)/.test(
    enqueue.replace(/\s+/g, ' ')),
    'early envelope queue is not keyed by call_id+group_id');
  expect(/isExpired\(now:|pruneEarlyCallKeyEnvelopes\(\)/.test(enqueue),
    'early envelope queue has no TTL handling');
  expect(/queue\.count >= 4/.test(enqueue), 'early envelope queue per call is unbounded');
  expect(/earlyCallKeyEnvelopeCount > maxEarlyCallKeyEnvelopes/.test(s) ||
    /maxEarlyCallKeyEnvelopes/.test(s),
    'early envelope queue has no global bound');
  expect(/last\.bytes == bytes/.test(enqueue),
    'duplicate early envelopes are not deduped');
  const drain = fnBody(s, /private func drainEarlyCallKeyEnvelopes\(/);
  expect(drain && /processCallKeyEnvelope/.test(drain),
    'early envelopes are not processed when the session starts');
  const enqueueCalls = count(s, /enqueueEarlyCallKeyEnvelope\(/);
  // 1 definition + at least 3 call sites (no session, non-live phase, key not configured yet).
  expect(enqueueCalls >= 4,
    `early envelopes are not queued from all receive-before-session/connecting paths (found ${enqueueCalls} occurrences incl. definition)`);
  return { maxEarly: 16, ttlComment: true };
}

function checkProviderContract() {
  const e = src('e2ee');
  expect(/protocol NXCallE2EEKeyProviding/.test(e),
    'NXCallE2EEKeyProviding protocol missing');
  for (const name of ['exportCallKeyMaterial', 'callKeyEnvelope', 'acceptCallKeyEnvelope', 'retireCallKey']) {
    expect(new RegExp(`func ${name}\\(`).test(e), `NXCallE2EEKeyProviding.${name} missing`);
  }
  expect(/typealias NXCallKeyEnvelopeSender = @MainActor \(Data, String\) async throws -> Void/.test(e),
    'NXCallKeyEnvelopeSender closure contract missing');
  const adapter = fnBody(e, /final class NXCallKeyProviderAdapter/);
  expect(adapter, 'NXCallKeyProviderAdapter missing');
  for (const name of ['exportCallKeyMaterial', 'callKeyEnvelope', 'acceptCallKeyEnvelope']) {
    expect(new RegExp(`try base\\.${name}\\(`).test(adapter),
      `adapter does not forward ${name} (errors must propagate)`);
  }
  expect(/try\? base\.retireCallKey\(/.test(adapter),
    'adapter does not make retire idempotent/non-throwing on terminal transitions');
  return {};
}

// ===========================================================================
// 5. Rotation
// ===========================================================================

function checkRotationHooks() {
  const s = src('service');
  const install = fnBody(s, /private func installE2EERoutingHandlers\(/);
  expect(install, 'installE2EERoutingHandlers missing');
  expect(/MLSChat\.callKeyEnvelopeHandler =/.test(install),
    'NXCallService does not install the MLSChat NXEK handler');
  expect(/MLSChat\.mlsEpochChangedHandler =/.test(install),
    'NXCallService does not install the MLS epoch-change hook');
  expect(/self\.handleCallKeyPayload\(/.test(install),
    'installed NXEK handler does not call handleCallKeyPayload');
  expect(/self\?\.handleMLSEpochChanged\(/.test(install),
    'installed epoch hook does not call handleMLSEpochChanged');
  const uninstall = fnBody(s, /private func uninstallE2EERoutingHandlers\(/);
  expect(uninstall && /= previousCallKeyEnvelopeHandler/.test(uninstall),
    'detach does not restore the previous NXEK handler');
  const attach = fnBody(s, /func attach\(api: APIClient,/);
  expect(/installE2EERoutingHandlers\(\)/.test(attach),
    'attach() does not install the E2EE routing hooks');
  const detach = fnBody(s, /func detach\(\) async/);
  expect(/uninstallE2EERoutingHandlers\(\)/.test(detach),
    'detach() does not uninstall the E2EE routing hooks');
  const mls = src('mls');
  expect(/static var callKeyEnvelopeHandler/.test(mls) &&
    /static var mlsEpochChangedHandler/.test(mls),
  'MLSChat static routing hooks are missing');
  expect(/static func notifyEpochChanged\(/.test(mls), 'MLSChat.notifyEpochChanged missing');
  const notifyCalls = count(mls, /notifyEpochChanged\(chatId:/);
  expect(notifyCalls >= 5,
    `epoch changes are not reported after every commit/welcome path (found ${notifyCalls})`);
  const app = src('app');
  const appNotify = count(app, /notifyMLSEpochChanged\(chatId:/);
  expect(appNotify >= 4,
    `iOS app does not report epoch changes after its inline commit/welcome paths (found ${appNotify})`);
  return { handlerHooks: true, epochNotifySites: notifyCalls + appNotify };
}

function checkRotationImplementation() {
  const s = src('service');
  const rotate = fnBody(s, /private func performEpochRotation\(chatID: String, callID: String\) async/);
  expect(rotate, 'performEpochRotation missing');
  expect(/keyProvider\.exportCallKeyMaterial\(/.test(rotate),
    'rotation does not re-export the key at the new epoch');
  expect(/installedE2EEKeyEpoch = newEpoch/.test(rotate),
    'rotation does not install the new epoch');
  expect(/confirmedPeerE2EEKeyEpoch = nil/.test(rotate) && /sdkE2EEConfirmed = false/.test(rotate),
    'rotation does not reset peer/SDK confirmation for the new key');
  expect(/sendCallKeyEnvelope\(chatID: chatID, callID: callID, expectedEpoch: newEpoch\)/.test(rotate),
    'rotation does not send the new-epoch envelope');
  expect(/media\.updateE2EEKey\(newKey\)/.test(rotate),
    'rotation does not install the new key into the live media SDK');
  expect(/e2eeFailure\("E2EE rotation: SDK не принял новый ключ/.test(rotate),
    'SDK rejecting the rotated key does not end the call (stale key would continue)');
  expect(/pendingMediaE2EEKey = newKey/.test(rotate),
    'rotation during connect is not queued for post-connect installation');
  const pending = fnBody(s, /private func applyPendingE2EEKeyUpdate\(/);
  expect(pending && /client\.updateE2EEKey\(key\)/.test(pending),
    'pending rotated key is not installed after connect');
  const epochHook = fnBody(s, /func handleMLSEpochChanged\(chatId: String, epoch: UInt64\)/);
  expect(epochHook && /beginEpochRotation/.test(epochHook),
    'MLS epoch change does not trigger key rotation');
  expect(/epoch == installedE2EEKeyEpoch/.test(epochHook),
    'same-epoch hook is not handled idempotently');
  return {};
}

// ===========================================================================
// 6. Retire on terminal
// ===========================================================================

function checkRetireOnTerminal() {
  const s = src('service');
  const retire = fnBody(s, /private func retireE2EEKey\(_ callID: String\? = nil\)/);
  expect(retire, 'retireE2EEKey missing');
  expect(/keyProvider\.retireCallKey\(callId: resolved\)/.test(retire),
    'terminal transition does not retire the call key in the MLS registry');
  const terminalFns = [
    'failClosedTerminal',
    'finishEnded',
    'failAccept',
    'failStart',
    'dismiss',
    'failImmediately',
    'remoteAnsweredElsewhere',
  ];
  const missing = [];
  for (const name of terminalFns) {
    const body = fnBody(s, new RegExp(`(?:private |public |internal )?func ${name}\\(`));
    if (!body || !/retireE2EEKey\(/.test(body)) missing.push(name);
  }
  expect(missing.length === 0,
    `terminal helpers without retireE2EEKey: ${missing.join(', ')}`);
  const retireSites = count(s, /retireE2EEKey\(/);
  const retireCalls = retireSites - 1; // exclude the definition itself
  expect(retireCalls >= 8,
    `expected >=8 retire call sites (every terminal path; hangup/reject/cancel/timeout/failure/dismiss/detach), found ${retireCalls} (${retireSites} incl. definition)`);
  const clear = fnBody(s, /private func clearE2EELifecycleForTerminal\(/);
  expect(clear, 'clearE2EELifecycleForTerminal missing');
  expect(/confirmedPeerE2EEKeyEpoch = nil/.test(clear) && /sdkE2EEConfirmed = false/.test(clear),
    'terminal lifecycle does not reset peer/SDK confirmation');
  expect(/wipeEarlyCallKeyEnvelopes\(\)/.test(clear),
    'terminal lifecycle does not wipe early envelopes');
  expect(/wipePendingMediaE2EEKey\(\)/.test(clear),
    'terminal lifecycle does not wipe a pending rotated key');
  expect(/sentCallKeyEnvelopeEpochs\.removeAll\(\)/.test(clear),
    'terminal lifecycle does not clear sent-envelope bookkeeping');
  const configuredClears = count(s, /e2eeKeyConfigured = false/);
  expect(configuredClears >= 2,
    'the configured-key flag is not cleared on terminal/reset paths (found only setup-time assignment)');
  // Android must not bypass the shared service terminal path.
  const center = src('androidCenter');
  const screen = src('androidScreen');
  const platform = src('androidPlatform');
  expect(/NXCallService\.shared\.(?:acceptIncoming|rejectIncoming|cancelOutgoing|endActiveCall|dismiss)\(/.test(center),
    'Android terminal call actions do not go through the shared NXCallService (retire would be skipped)');
  expect(/systemEnd/.test(platform),
    'Android native call screen end is not routed through NXCallService.systemEnd');
  expect(!/transport\.(?:endCall|rejectCall|cancelCall)/.test(center + screen + platform),
    'Android calls the REST transport directly, bypassing the shared service terminal path');
  expect(!/retireCallKey/.test(center) && !/retireCallKey/.test(screen) &&
    !/retireCallKey/.test(platform),
  'Android keeps a second key-retirement path outside the shared call core');
  return { retireSites };
}

// ===========================================================================
// 7. Reconnect / no stale key
// ===========================================================================

function checkReconnect() {
  const s = src('service');
  const refresh = fnBody(s, /private func refreshCallOnForeground\(/);
  expect(refresh, 'refreshCallOnForeground missing');
  expect(/ensureE2EEHandshake\(\)/.test(refresh),
    'foreground/reconnect refresh does not re-run the E2EE handshake');
  const ensure = fnBody(s, /private func ensureE2EEHandshake\(\)/);
  expect(ensure, 'ensureE2EEHandshake missing');
  expect(/confirmedPeerE2EEKeyEpoch != installedE2EEKeyEpoch/.test(ensure),
    'reconnect path resends the envelope without checking peer confirmation');
  expect(/sendCallKeyEnvelope\(chatID: chatID, callID: callID/.test(ensure),
    'reconnect path does not resend the current-epoch envelope');
  expect(/reevaluateE2EEGate\(\)/.test(ensure),
    'reconnect path does not re-evaluate the E2EE gate');
  const refreshCalls = count(s, /ensureE2EEHandshake\(\)/);
  expect(refreshCalls >= 2,
    `reconnect/re-handshake helper is not called from the live paths (found ${refreshCalls})`);
  return {};
}

// ===========================================================================
// 8. No keys/plaintext in DB/REST/WS/logs (static part)
// ===========================================================================

function logLines(text) {
  return text
    .split('\n')
    .map((line, i) => ({ line, n: i + 1 }))
    .filter((x) => /(NXCallLog\.|NexusLog\.|NSLog\(|\bprint\()/.test(x.line));
}

function checkNoKeyLogs() {
  const sources = ['service', 'e2ee', 'mls', 'app', 'androidSession', 'androidCenter', 'androidPlatform'];
  const leaky = [];
  const keyVars = /envelopeBytes|envelope\.bytes|keyMaterial|rawKey|copyRawKeyAndZeroize|base64URLKeyString|base64URLNoPadding\(|\.hexString\b/;
  for (const name of sources) {
    for (const { line, n } of logLines(src(name))) {
      if (keyVars.test(line)) leaky.push(`${F[name]}:${n}: ${line.trim().slice(0, 140)}`);
    }
  }
  expect(leaky.length === 0, `log call(s) may print key/envelope material: ${leaky.join(' | ')}`);
  // Kotlin bridge must log only error classes/type names, never key bytes or
  // key-derived strings (base64url transport value). Words in messages are fine.
  const kotlin = ['kotlinBridge', 'kotlinSession', 'kotlinE2ee']
    .map((n) => src(n))
    .join('\n');
  const kotlinLeaks = kotlin
    .split('\n')
    .filter((l) => {
      if (!/Log\.[dviwe]/.test(l)) return false;
      // Interpolating a key-bearing variable into the log message.
      if (/\$\{[^}]*(?:e2eeKey|keyBytes|keyB64|sharedKey|base64urlKey|keyMaterial)[^}]*\}/.test(l)) return true;
      // Passing a key-bearing variable as a log argument.
      if (/,\s*(?:e2eeKey|keyBytes|keyB64|sharedKey|base64urlKey|keyMaterial)\s*[,)]/.test(l)) return true;
      return false;
    });
  expect(kotlinLeaks.length === 0, `Kotlin logs key material: ${kotlinLeaks.join(' | ')}`);
  return {};
}

function checkNoKeyInStateOrPersistence() {
  // The UI/session state must never carry the raw key or the envelope.
  const domain = src('domain');
  expect(!/(var|let)\s+\w*(callKey|e2eeKey|keyMaterial|envelope)\w*\s*:/.test(domain),
    'NXCallDomain stores call-key/envelope material');
  const s = src('service');
  expect(!/@Published[^\n]*(key|envelope)/i.test(s),
    'NXCallService publishes key/envelope material to the UI');
  // The envelope only travels: provider -> sender -> MLS encrypt. No REST/WS
  // surface accepts it as a field, and the server never sees NXEK.
  const api = read('ios/Nexus/Core/API.swift');
  expect(!/nxek|call_key_envelope|callKeyEnvelope/i.test(api),
    'the REST client has an envelope/key field (server would see key material)');
  expect(!/nxek|call_key_envelope|callKeyEnvelope/i.test(read('ios/Nexus/Core/Realtime.swift')),
    'the WS client has an envelope/key field (server would see key material)');
  const goFiles = filesUnder('internal').filter((f) => f.endsWith('.go'));
  const goHits = goFiles.filter((f) => /NXEK|call_key_envelope|nexus_call_key/i.test(read(f)));
  expect(goHits.length === 0,
    `server code knows about NXEK/key envelopes (must stay opaque ciphertext): ${goHits.join(', ')}`);
  // Rust core redacts the key in Debug and the test proves metadata hygiene.
  const rust = src('rustCall');
  expect(/Debug/.test(rust) && /\[REDACTED\]|redacted|ROSTER/.test(rust),
    'Rust CallKey has no redacted Debug (key could leak into logs)');
  expect(/fn call_key_never_reaches_logs_state_or_backend_metadata/.test(src('rustCallKeys')),
    'Rust test call_key_never_reaches_logs_state_or_backend_metadata missing');
  return {};
}

function checkServerOpaqueAndTransport() {
  // The server must treat the envelope as an opaque MLS application message:
  // the only persistence path for call-key data is a ciphertext row.
  const mls = src('mls');
  expect(/crypto\.encrypt\(groupId: groupId, plaintext: plaintext\)/.test(mls) ||
    /self\.crypto\.encrypt\(groupId: groupId, plaintext: plaintext\)/.test(mls),
  'call-key send path does not encrypt the envelope into MLS ciphertext');
  const req = fnBody(mls, /static func callKeySendRequest\(\s*_ envelope: Data,/);
  expect(!/envelope\.base64EncodedString/.test(req) && !/envelope\.hexString/.test(req),
    'call-key send path serialises the raw envelope into the REST payload');
  // No call-key material is added to the LiveKit token/REST Call payload.
  const callsGo = read('internal/mvp/calls.go');
  expect(!/call_key|callKey|NXEK/i.test(callsGo),
    'the Go call API carries call-key material');
  const tokensGo = read('internal/mvp/call_tokens.go');
  expect(!/call_key|callKey|NXEK/i.test(tokensGo),
    'the LiveKit token code carries call-key material');
  return {};
}

function checkUiGate() {
  const screen = src('androidScreen');
  // Android UI must show E2EE strictly from the service-gated session state.
  expect(/session\.isE2EE|session\?\.isE2EE/.test(screen),
    'Android call UI does not read the service-gated session.isE2EE');
  expect(!/isE2EE = true/.test(screen), 'Android UI sets isE2EE itself');
  expect(!/receivedE2EEKey|e2eeKey != nil/.test(screen),
    'Android UI treats mere key presence as E2EE');
  const app = src('app');
  const screens = src('callScreens');
  expect(/session\?\.isE2EE|session\.isE2EE/.test(screens) || /session\?\.isE2EE|session\.isE2EE/.test(app),
    'iOS call UI does not read the gated session.isE2EE');
  expect(!/isE2EE = true/.test(screens), 'iOS call UI sets isE2EE itself');
  return {};
}

// ===========================================================================
// 9. Tests exist and are wired into CI (execution is CI-gated, not local)
// ===========================================================================

function checkSwiftTests() {
  requireFiles([F.callTests, F.providerTests, F.routingTests]);
  const callTests = src('callTests');
  const lifecycle = findAll(callTests, /func test\w*(?:E2EE|Peer|Envelope|Rotation|Retire|Handshake|Reconnect)\w*\(/g);
  expect(lifecycle.length >= 12,
    `CallTests has only ${lifecycle.length} E2EE lifecycle tests (expected >=12)`);
  const required = [
    ['peer gate', /testGateBlocksActiveUntilSDKConfirmsE2EE/],
    ['missing key fail-closed', /testMissingE2EEKeyFailsClosedAndNeverConnects/],
    ['SDK failure', /testE2EEFailureFromSDKEndsCall/],
    ['handshake timeout', /testHandshakeTimeoutFailsClosedAndRetiresKey/],
    ['sent once', /testEnvelopeIsSentOnceAndGateStaysClosed/],
    ['duplicate', /testDuplicatePeerEnvelopeIsIdempotent/],
    ['early', /testEarlyPeerEnvelopeIsQueuedAndDrainedOnSessionStart/],
    ['wrong call/group', /testWrongCallAndGroupEnvelopesAreRejected/],
    ['stale epoch', /testStaleEpochEnvelopeIsRejected/],
    ['rotation success', /testEpochRotationUpdatesMediaKeyAndReconfirms/],
    ['rotation failure', /testRotationFailureEndsCallWithoutStaleKey/],
    ['rotation timeout', /testRotationTimeoutFailsCall/],
    ['sender failure', /testEnvelopeSenderFailureEndsCall/],
    ['legacy cannot pass', /testLegacyKeyProviderCannotPassPeerGate/],
    ['retire on hangup', /testHangupRetiresCallKey/],
    ['retire on reject', /testRejectIncomingRetiresCallKey/],
  ];
  const missing = required.filter(([, re]) => !re.test(callTests)).map(([name]) => name);
  expect(missing.length === 0, `CallTests missing stage-12 cases: ${missing.join(', ')}`);
  const routing = src('routingTests');
  const routingCases = findAll(routing, /func test\w+\(/g).length;
  expect(routingCases >= 6, `MLSChatRoutingTests has only ${routingCases} cases`);
  for (const re of [/testEnvelopeIsRoutedWithParsedHeaderAndNeverFallsThroughToChat/,
    /testMalformedNxekPlaintextIsDroppedNotRenderedAsText/,
    /testDuplicateAndEarlyEnvelopeAreSafeAndNeverBecomeChat/,
    /testSendPathUsesMLSApplicationCiphertextAndNoGroupMutation/]) {
    expect(re.test(routing), `MLSChatRoutingTests missing required case ${re}`);
  }
  const provider = src('providerTests');
  expect(findAll(provider, /func test\w+\(/g).length >= 4,
    'CallE2EEProviderTests has too few cases');
  return { callTests: lifecycle.length, routingTests: routingCases };
}

function checkCiWiring() {
  const project = src('projectYml');
  expect(/NexusTests:/.test(project) && /sources: \[Tests\]/.test(project),
    'ios/project.yml does not compile ios/Tests into the NexusTests target');
  const ci = src('iosCi');
  expect(/xcodebuild build-for-testing/.test(ci),
    'iOS CI does not build the test bundle (build-for-testing)');
  expect(/xcodebuild test-without-building/.test(ci),
    'iOS CI does not run the Swift unit tests (test-without-building)');
  return {};
}

function checkDeviceBlocked() {
  info('device.execution', 'Physical iOS/Android call, CallKit audio session, cross-device MLS E2EE handshake',
    'BLOCKED: no iPhone/Android device, no Xcode/Android SDK toolchain and no Apple/Google credentials on this host; Swift/Kotlin unit tests are CI-gated (see tests.ci_wiring). Browser E2E is not device proof.',
    { blocked: true });
}

function checkSwiftTestsNotRunLocally() {
  // Honesty check: the Swift tests above are not executed by this script.
  info('tests.local_execution', 'Swift/Kotlin unit tests executed on this host',
    'BLOCKED: no Swift compiler / xcodebuild / Kotlin toolchain on this Windows host. The tests are compiled and executed by the iOS CI workflow; local evidence is source-level only.',
    { blocked: true });
}

function checkDynamicHandoff() {
  info('dynamic.handoff', 'Runtime stages (cargo/go/browser E2E/MLS E2E)',
    'EXECUTED by scripts/calls/e2e-stage12.ps1, not by this static verifier: it merges those results into stage12-summary.json. Do not read this static script alone as the full QA pass.',
    { handoff: 'scripts/calls/e2e-stage12.ps1' });
}

// ===========================================================================
// Run
// ===========================================================================

const plan = [
  // NXEK send/receive
  ['nxek.parse_helper', 'CryptoBridge parses the frozen NXEK v1 header (magic/version/kind/length)', checkParseHelper],
  ['nxek.route_filter', 'MLSChat routes valid NXEK and drops malformed NXEK before chat', checkRouteFilter],
  ['nxek.receive_ios', 'iOS history + live decrypt paths route NXEK before the chat branch', checkIosHistoryRouting],
  ['nxek.receive_android', 'Android live call-chat payloads reach the shared MLSChat routing', checkAndroidReceive],
  ['nxek.send_api', 'Call-key send path is a raw-bytes MLS application message with no group mutation', checkSendPath],
  ['nxek.send_once', 'Service sends the envelope once per epoch through the app/Android sender', checkServiceSendOncePerEpoch],
  ['nxek.sender_ios', 'iOS app attaches provider+callKeySender (no legacy closure) and sends via MLSChat', checkIosSenderWiring],
  ['nxek.sender_android', 'Android attaches makeCallKeySender and sends via Session+MLSChat', checkAndroidSenderWiring],
  // History
  ['history.nxek_not_message', 'NXEK is never rendered/cached as a chat message', checkNotInHistory],
  ['history.no_envelope_state', 'Envelope/key bytes are not persisted; queues and buffers are wiped', checkNoEnvelopePersistence],
  // Peer gate
  ['gate.peer_mandatory', 'E2EE/active require SDK-confirmed E2EE AND verified peer epoch', checkPeerGate],
  ['gate.timeouts', 'Handshake and rotation are time-bounded and end the call fail-closed', checkGateTimeout],
  ['gate.sdk_failure', 'SDK E2EE failure/inactive closes the gate; no plaintext media fallback', checkSdkFailureGate],
  // Envelope matrix
  ['envelope.binding', 'Wrong call/wrong group envelopes are rejected and filtered', checkEnvelopeWrongCallGroup],
  ['envelope.epochs', 'Stale epoch rejected; duplicate idempotent; newer epoch rotates', checkEnvelopeEpochs],
  ['envelope.bounded_retry', 'Envelope mismatches retry with a bound and then fail closed', checkEnvelopeBoundedRejection],
  ['envelope.early_queue', 'Early envelopes are bounded/TTL-queued and drained on session start', checkEarlyEnvelopes],
  ['envelope.provider_contract', 'Fail-closed key-provider contract (export/envelope/accept/retire) exists', checkProviderContract],
  // Rotation
  ['rotation.hooks', 'MLS epoch changes are hooked and forwarded to the call layer', checkRotationHooks],
  ['rotation.rekey_media', 'Rotation re-exports, re-sends, installs the new key and resets confirmation', checkRotationImplementation],
  // Retire / reconnect
  ['retire.terminal', 'Every terminal path retires the call key (single shared path on both platforms)', checkRetireOnTerminal],
  ['reconnect.no_stale', 'Reconnect re-derives/re-sends the current epoch and never confirms stale keys', checkReconnect],
  // Leaks
  ['leak.no_key_logs', 'No Swift/Kotlin log call prints envelope/key material', checkNoKeyLogs],
  ['leak.no_key_state', 'No key/envelope in UI state, persistence, REST/WS payloads or server code', checkNoKeyInStateOrPersistence],
  ['leak.opaque_transport', 'Envelope leaves the device only as MLS ciphertext; call API/token carry no key material', checkServerOpaqueAndTransport],
  ['ui.gate_only', 'Call UI claims E2EE only from the service-gated state', checkUiGate],
  // Tests / CI / honesty
  ['tests.swift_cases', 'Stage-12 Swift unit tests exist for the full matrix', checkSwiftTests],
  ['tests.ci_wiring', 'iOS CI compiles and runs the Swift unit tests', checkCiWiring],
  ['tests.local_execution', 'Swift/Kotlin unit tests executed on this host', checkSwiftTestsNotRunLocally],
  ['device.execution', 'Physical device behaviour', checkDeviceBlocked],
  ['dynamic.handoff', 'Runtime stages executed by the stage-12 orchestrator', checkDynamicHandoff],
];

for (const [id, title, fn] of plan) {
  try {
    const details = fn() || {};
    if (checks.some((c) => c.id === id)) continue;
    add(id, title, 'PASS', details);
  } catch (e) {
    if (!checks.some((c) => c.id === id)) {
      fail(id, title, e.message);
    }
  }
}

// ---------------------------------------------------------------------------
// Report
// ---------------------------------------------------------------------------

const passed = checks.filter((c) => c.status === 'PASS').length;
const failed = checks.filter((c) => c.status === 'FAIL').length;
const infos = checks.filter((c) => c.status === 'INFO').length;

const report = {
  kind: 'stage12-nxek-e2ee-static-verification',
  generatedAt: new Date().toISOString(),
  host: process.platform,
  node: process.version,
  staticOnly: true,
  note:
    'Source-level verification only: no Swift/Kotlin toolchain or physical devices on this host. '
    + 'Runtime stages are executed by scripts/calls/e2e-stage12.ps1. INFO/BLOCKED is never a pass.',
  counts: { total: checks.length, passed, failed, info: infos },
  checks,
};

fs.mkdirSync(reportDir, { recursive: true });
const reportPath = path.join(reportDir, 'stage12-e2ee-report.json');
fs.writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`);

if (!jsonOnly) {
  for (const c of checks) {
    const tag = c.status.padEnd(4, ' ');
    console.log(`[${tag}] ${c.id}: ${c.title}`);
    if (c.status === 'FAIL') console.log(`         reason: ${c.details.reason}`);
    if (c.status === 'INFO') console.log(`         blocker: ${c.details.blocker}`);
  }
  console.log('');
  console.log(`checks: ${passed} passed, ${failed} failed, ${infos} info/blocked`);
  console.log(`STATIC RESULT: ${failed === 0 ? 'OK (no FAIL; INFO/BLOCKED not counted as pass)' : 'FAILED'}`);
  console.log(`Report: ${reportPath}`);
} else {
  console.log(JSON.stringify(report));
}

process.exit(failed === 0 ? 0 : 1);
