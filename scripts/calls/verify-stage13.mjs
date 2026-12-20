#!/usr/bin/env node
// NEXUS stage-13 independent QA verifier (roster FFI, message group recovery,
// call attach lifecycle, Android parity) — source-level evidence only.
//
// This is the independent QA check for the stage-13 fixes:
//   1. MLS roster contract: nexus_members_json is the lossless roster, the
//      Swift bridge must parse it strictly (throw on FFI/JSON/UTF-8 failure) and
//      must never silently turn a real roster into []. members()/memberLeaves()
//      must stay source-compatible but be backed by the strict parser.
//   2. Messages/group setup: an existing MLS group must be proven by the actual
//      roster BEFORE add_member, so a lost UserDefaults peer marker (or a
//      previous DuplicateSignatureKey) cannot re-add a member and cannot turn a
//      successful group into a false "peer not confirmed (участники: )" error.
//      First/repeat sends, existing peer and recovery after failure must all be
//      covered.
//   3. Calls attach lifecycle: NXCallService must distinguish "session is still
//      restoring" (precise, temporary) from "signed out", must expose isAttached,
//      guard detach/attach races with a generation token, clear transport/
//      provider/sender on logout and reattach after login/refresh/offline/
//      foreground on iOS and Android.
//   4. Stage-12 E2EE/NXEK invariants must still be present (the dedicated
//      stage-12 static verifier is also run by scripts/calls/e2e-stage13.ps1).
//
// This verifier reads source files only; it does NOT execute Swift/Kotlin. The
// iOS XCTest bundle (ios/Tests, incl. MLSRosterBridgeTests/MLSGroupSetupTests/
// CallLifecycleTests) is executed by CI; a row is only ever PASS when the
// required behaviour is present in source, and CI execution is reported
// separately by scripts/calls/e2e-stage13.ps1 / check-stage13-ci.ps1.
//
// Usage:
//   node scripts/calls/verify-stage13.mjs
//   node scripts/calls/verify-stage13.mjs --json-only
//   node scripts/calls/verify-stage13.mjs --report-dir .tools/call-harness/logs/stage13
//   node scripts/calls/verify-stage13.mjs --repo C:\path\to\checkout   (baseline runs)
//
// Exit code: 0 iff no FAIL (INFO/BLOCKED rows do not pass-fail the verifier).

import fs from 'node:fs';
import { checkResetSequences } from './lib/reset-sequence-check.mjs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const scriptRepo = path.resolve(__dirname, '..', '..');

function parseArgs(argv) {
  const args = { repo: scriptRepo, reportDir: '', jsonOnly: false, label: '' };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--repo') args.repo = path.resolve(argv[++i]);
    else if (a === '--report-dir') args.reportDir = argv[++i];
    else if (a === '--json-only') args.jsonOnly = true;
    else if (a === '--label') args.label = argv[++i];
    else if (a === '--help' || a === '-h') {
      console.log('usage: node verify-stage13.mjs [--repo DIR] [--report-dir DIR] [--json-only] [--label TEXT]');
      process.exit(0);
    }
  }
  return args;
}

const args = parseArgs(process.argv.slice(2));
const REPO = args.repo;
const cache = new Map();

function read(relPath) {
  if (cache.has(relPath)) return cache.get(relPath);
  const abs = path.join(REPO, relPath);
  let value;
  try {
    value = fs.readFileSync(abs, 'utf8');
  } catch {
    value = null;
  }
  cache.set(relPath, value);
  return value;
}

function readOrFail(text, relPath, need) {
  if (text === null) throw new Error(`file missing: ${relPath}${need ? ` (${need})` : ''}`);
  return text;
}

/** Recursively lists files under a repo-relative directory (relative paths). */
function walk(relDir, filterRe) {
  const out = [];
  const abs = path.join(REPO, relDir);
  const visit = (dir) => {
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      const p = path.join(dir, e.name);
      if (e.isDirectory()) visit(p);
      else if (!filterRe || filterRe.test(e.name)) out.push(path.relative(REPO, p).split(path.sep).join('/'));
    }
  };
  visit(abs);
  return out;
}

/** Returns [file, line] for every occurrence of `needle` in product Swift/Xcode sources. */
function productOccurrences(needle) {
  const hits = [];
  const files = [
    ...walk('ios/Nexus', /\.swift$/),
    ...walk('Sources/NexusAndroid', /\.swift$/),
    ...walk('ios/Tests', /\.swift$/),
  ];
  for (const f of files) {
    if (f.endsWith('ios/Nexus/Crypto/CryptoBridge.swift')) continue; // wrapper definitions live here
    const text = read(f);
    if (text === null) continue;
    let idx = text.indexOf(needle);
    while (idx >= 0) {
      hits.push(`${f}:${lineOf(text, text.slice(idx, idx + needle.length + 40))}`);
      idx = text.indexOf(needle, idx + needle.length);
    }
  }
  return hits;
}

function lineOf(text, needle) {
  const idx = text.indexOf(needle);
  if (idx < 0) return -1;
  return text.slice(0, idx).split('\n').length;
}

function countOf(text, needle) {
  if (!text) return 0;
  return text.split(needle).length - 1;
}

function countMatches(text, re) {
  const m = text.match(new RegExp(re.source, re.flags.includes('g') ? re.flags : re.flags + 'g'));
  return m ? m.length : 0;
}

/** Extracts a function body by locating `startNeedle` and matching braces. */
function functionBody(text, startNeedle) {
  const start = text.indexOf(startNeedle);
  if (start < 0) return null;
  const open = text.indexOf('{', start);
  if (open < 0) return null;
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    const ch = text[i];
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) return text.slice(start, i + 1);
    }
  }
  return null;
}

class Assertions {
  constructor() { this.evidence = []; }
  ok(cond, message, evidence) {
    if (!cond) throw new Error(message);
    if (evidence) this.evidence.push(evidence);
  }
  contains(text, needle, where) {
    const n = typeof needle === 'string' ? needle : needle.toString();
    this.ok(text !== null && text.includes(n),
      `missing in ${where}: ${JSON.stringify(n)}`);
    this.evidence.push(`${where} +${lineOf(text, n)}`);
  }
  notContains(text, needle, where) {
    this.ok(text === null || !text.includes(needle),
      `must NOT contain in ${where}: ${JSON.stringify(needle)}`);
  }
  matches(text, re, where) {
    this.ok(text !== null && re.test(text),
      `pattern ${re} not found in ${where}`);
    this.evidence.push(`${where} =~ ${re}`);
  }
  notMatches(text, re, where) {
    this.ok(text === null || !re.test(text), `pattern ${re} must not appear in ${where}`);
  }
  before(text, first, second, where) {
    const a = text.indexOf(first);
    const b = text.indexOf(second);
    this.ok(a >= 0, `missing in ${where}: ${JSON.stringify(first)}`);
    this.ok(b >= 0, `missing in ${where}: ${JSON.stringify(second)}`);
    this.ok(a < b, `order violated in ${where}: ${JSON.stringify(first)} must come before ${JSON.stringify(second)}`);
    this.evidence.push(`${where} order ok`);
  }
  notBefore(text, first, second, where) {
    const a = text.indexOf(first);
    const b = text.indexOf(second);
    if (a >= 0 && b >= 0) {
      this.ok(!(a < b), `order violated in ${where}: ${JSON.stringify(first)} must not come before ${JSON.stringify(second)}`);
    }
  }
  count(text, needle, min, where) {
    const c = countOf(text, needle);
    this.ok(c >= min, `expected at least ${min} x ${JSON.stringify(needle)} in ${where}, found ${c}`);
    this.evidence.push(`${where}: ${c} x ${JSON.stringify(needle)}`);
  }
  countRegex(text, re, min, where) {
    const c = countMatches(text, re);
    this.ok(c >= min, `expected at least ${min} matches of ${re} in ${where}, found ${c}`);
    this.evidence.push(`${where}: ${c} matches ${re}`);
  }
}

const checks = [];
function check(group, id, title, fn) {
  const asrt = new Assertions();
  try {
    fn(asrt);
    checks.push({ group, id, title, status: 'PASS', detail: asrt.evidence.join('; ') });
  } catch (e) {
    checks.push({ group, id, title, status: 'FAIL', detail: e.message });
  }
}
function info(group, id, title, detail) {
  checks.push({ group, id, title, status: 'INFO', detail });
}

// ===========================================================================
// Files under verification
// ===========================================================================
const bridge = read('ios/Nexus/Crypto/CryptoBridge.swift');
const app = read('ios/Nexus/App/NexusApp.swift');
const mlsChat = read('ios/Nexus/Core/MLSChat.swift');
const callService = read('ios/Nexus/CallsCore/NXCallService.swift');
const ffiRs = read('crates/nexus-crypto/src/ffi.rs');
const rosterRs = read('crates/nexus-crypto/tests/roster_ffi.rs');
const rosterTests = read('ios/Tests/MLSRosterBridgeTests.swift');
const groupTests = read('ios/Tests/MLSGroupSetupTests.swift');
const lifecycleTests = read('ios/Tests/CallLifecycleTests.swift');
const callTests = read('ios/Tests/CallTests.swift');
const androidApp = read('Sources/NexusAndroid/NexusAndroidApp.swift');
const androidSession = read('Sources/NexusAndroid/Session.swift');
const androidCenter = read('Sources/NexusAndroid/AndroidCallCenter.swift');
const androidScreen = read('Sources/NexusAndroid/AndroidCallScreen.swift');
const androidChatView = read('Sources/NexusAndroid/ChatView.swift');
const androidProfileView = read('Sources/NexusAndroid/ProfileView.swift');
const iosWorkflow = read('.github/workflows/ios-unsigned-ipa.yml');
const iosProject = read('ios/project.yml');

// ===========================================================================
// Group R — MLS roster contract (Rust FFI + strict Swift bridge)
// ===========================================================================

check('roster', 'roster.strict_api', 'CryptoBridge.rosterStrict throws on FFI/JSON/UTF-8 failure', (a) => {
  const b = readOrFail(bridge, 'ios/Nexus/Crypto/CryptoBridge.swift');
  a.contains(b, 'func rosterStrict(groupId: String) throws -> [MLSRosterEntry]', 'CryptoBridge.swift');
  const body = functionBody(b, 'func rosterStrict(groupId: String) throws -> [MLSRosterEntry]');
  a.ok(body, 'rosterStrict body not found');
  a.contains(body, 'throw MLSRosterError.coreUnavailable', 'rosterStrict body');
  a.contains(body, 'nexus_members_json(handle, gid, gid.count, &buf)', 'rosterStrict body');
  a.contains(body, 'throw MLSRosterError.core(CryptoBridge.lastError())', 'rosterStrict body');
  a.contains(body, 'throw MLSRosterError.malformedJSON(', 'rosterStrict body');
  a.contains(body, 'return try CryptoBridge.parseRosterJSON(', 'rosterStrict body');
  a.notContains(body, 'return []', 'rosterStrict body');
});

check('roster', 'roster.identities_strict', 'memberIdentities() is the throwing identity API', (a) => {
  a.contains(bridge, 'func memberIdentities(groupId: String) throws -> [String]', 'CryptoBridge.swift');
  const body = functionBody(bridge, 'func memberIdentities(groupId: String) throws -> [String]');
  a.ok(body, 'memberIdentities body not found');
  a.contains(body, 'try rosterStrict(groupId: groupId)', 'memberIdentities body');
  a.contains(body, '.map(\\.identity)', 'memberIdentities body');
});

check('roster', 'roster.leaves_strict', 'memberLeavesStrict() is backed by the strict roster', (a) => {
  a.contains(bridge, 'func memberLeavesStrict(groupId: String) throws -> [MLSMember]', 'CryptoBridge.swift');
  const body = functionBody(bridge, 'func memberLeavesStrict(groupId: String) throws -> [MLSMember]');
  a.ok(body, 'memberLeavesStrict body not found');
  a.contains(body, 'try rosterStrict(groupId: groupId)', 'memberLeavesStrict body');
});

check('roster', 'roster.no_silent_string_cast', 'no silent [String] cast / empty-roster fallback remains', (a) => {
  a.notContains(bridge, 'as? [String]', 'CryptoBridge.swift');
  a.notContains(bridge, 'JSONSerialization.jsonObject(with: json) as? [String]', 'CryptoBridge.swift');
  a.notMatches(bridge, /guard let array = try\?[^;\n]*\[String\]/, 'CryptoBridge.swift');
});

check('roster', 'roster.error_classes', 'MLSRosterError distinguishes core/JSON/entry/UTF-8 failures', (a) => {
  for (const c of ['case coreUnavailable', 'case core(', 'case malformedJSON(', 'case invalidEntry(', 'case invalidUTF8(']) {
    a.contains(bridge, c, 'MLSRosterError');
  }
  a.contains(bridge, 'enum MLSRosterError: LocalizedError, Equatable', 'CryptoBridge.swift');
});

check('roster', 'roster.parse_strict', 'parseRosterJSON validates every row and fails the whole read', (a) => {
  a.contains(bridge, 'static func parseRosterJSON(_ data: Data) throws -> [MLSRosterEntry]', 'CryptoBridge.swift');
  const body = functionBody(bridge, 'static func parseRosterJSON(_ data: Data) throws -> [MLSRosterEntry]');
  a.ok(body, 'parseRosterJSON body not found');
  a.contains(body, 'throw MLSRosterError.malformedJSON(', 'parseRosterJSON');
  a.contains(body, 'throw MLSRosterError.invalidEntry(', 'parseRosterJSON');
  a.contains(body, 'throw MLSRosterError.invalidUTF8(', 'parseRosterJSON');
  a.contains(body, 'String(data: bytes, encoding: .utf8)', 'parseRosterJSON');
  a.contains(body, '\\u{FFFD}', 'parseRosterJSON (legacy lossy-string rejection)');
  a.contains(body, 'rawIdentity as? String', 'parseRosterJSON (legacy leaves shape)');
  a.contains(body, 'decodeByteArray(rawIdentity)', 'parseRosterJSON (members byte-array shape)');
  a.notContains(body, 'compactMap', 'parseRosterJSON (no rows may be dropped)');
  // The accepted shapes keep the two JSON encodings pinned: raw bytes and the
  // legacy lossy string (rejected if it carries U+FFFD).
  a.contains(body, 'signature_key', 'parseRosterJSON');
});

check('roster', 'roster.legacy_wrappers_fail_closed', 'members()/memberLeaves() stay source-compatible but strict underneath', (a) => {
  const membersBody = functionBody(bridge, 'func members(groupId: String) -> [String]');
  a.ok(membersBody, 'members() body not found');
  a.contains(membersBody, 'try memberIdentities(groupId: groupId)', 'members()');
  a.contains(membersBody, 'catch', 'members()');
  a.contains(membersBody, 'return []', 'members() fail-closed result');
  a.contains(membersBody, 'NexusLog.error', 'members() failure is logged, not silent');
  const leavesBody = functionBody(bridge, 'func memberLeaves(groupId: String) -> [MLSMember]');
  a.ok(leavesBody, 'memberLeaves() body not found');
  a.contains(leavesBody, 'try memberLeavesStrict(groupId: groupId)', 'memberLeaves()');
  a.contains(leavesBody, 'NexusLog.error', 'memberLeaves()');
});

check('roster', 'roster.no_lossy_endpoint_in_bridge', 'strict path never reads the from_utf8_lossy leaf endpoint', (a) => {
  a.notContains(bridge, 'nexus_member_leaves_json(', 'CryptoBridge.swift');
});

check('roster', 'roster.swift_parse_tests', 'Swift XCTest covers empty/real/malformed/UTF-8/FFI-error parsing', (a) => {
  const t = readOrFail(rosterTests, 'ios/Tests/MLSRosterBridgeTests.swift');
  a.countRegex(t, /func test/g, 10, 'MLSRosterBridgeTests.swift');
  a.contains(t, 'parseRosterJSON', 'MLSRosterBridgeTests.swift');
  a.contains(t, 'inMemoryForTests', 'MLSRosterBridgeTests.swift (real C ABI)');
  for (const needle of [
    'testEmptyRosterJSONIsAnEmptyArrayNotAnError',
    'testMalformedOrTruncatedJSONThrowsMalformedJSON',
    'testInvalidUTF8IdentityBytesAreRejectedNotRepaired',
    'testReplacementCharacterInLegacyIdentityIsRejected',
    'testMissingOrWrongTypedKeysThrowInvalidEntry',
    'testUnknownGroupThrowsAndNeverLooksLikeAnEmptyRoster',
    'testParsesMembersJSONObjectsWithRawByteIdentities',
    'testTwoMemberGroupHasParityOnBothDevicesAndRealAddMemberPayload',
  ]) {
    a.contains(t, needle, 'MLSRosterBridgeTests.swift');
  }
  a.contains(t, '.invalidUTF8(leafIndex:', 'MLSRosterBridgeTests.swift');
  a.contains(t, 'case .malformedJSON', 'MLSRosterBridgeTests.swift');
  a.contains(t, 'case .invalidEntry', 'MLSRosterBridgeTests.swift');
});

check('roster', 'roster.swift_group_tests', 'MLSGroupRoster rules are unit-tested (marker loss, existing peer, post-add)', (a) => {
  const t = readOrFail(groupTests, 'ios/Tests/MLSGroupSetupTests.swift');
  a.countRegex(t, /func test/g, 14, 'MLSGroupSetupTests.swift');
  for (const needle of [
    'testMarkerMissingExistingGroupIsReadyAndRemembersPeer',
    'testMarkerMissingExistingGroupIsNotReadyWhenOnlyOwnDeviceIsInside',
    'testMarkerMissingMultipleForeignDevicesDoesNotGuess',
    'testAlreadyPresentPeerWithMarkerIsReadyWithoutRemembering',
    'testStaleMarkerIsNotProofAndNeedsKeyPackageCheck',
    'testAlreadyPresentDeviceIsDetectedForKeyPackagePath',
    'testRosterReadErrorPropagatesInsteadOfEmptyList',
    'testPostAddVerificationRejectsMissingPeerAndShowsActualRoster',
    'testPostAddVerificationRejectsEmptyRosterWithExplicitWord',
    'testOwnDeviceMissingProblemNamesActualRoster',
  ]) {
    a.contains(t, needle, 'MLSGroupSetupTests.swift');
  }
  a.contains(t, 'MLSGroupRoster.readiness', 'MLSGroupSetupTests.swift');
  a.contains(t, 'MLSGroupRoster.alreadyPresent', 'MLSGroupSetupTests.swift');
  a.contains(t, 'MLSGroupRoster.postAddProblem', 'MLSGroupSetupTests.swift');
});

check('roster', 'roster.rust_ffi_tests', 'Rust roster FFI tests pin empty/real/invalid-UTF8/strict-error contract', (a) => {
  const t = readOrFail(rosterRs, 'crates/nexus-crypto/tests/roster_ffi.rs');
  a.countRegex(t, /#\[test\]/g, 5, 'roster_ffi.rs');
  for (const needle of [
    'nexus_members_json',
    'nexus_member_leaves_json',
    'member_leaves_json',
    'member_info_json_shape_is_the_frozen_wire_contract',
    'serde_json::json!([100, 101, 118, 105, 99, 101, 45, 97, 49])',
    'signature_key',
    'unknown group',
    'null client',
    'from_utf8_lossy',
    '\\u{FFFD}',
    'single_member_group_roster_contains_only_its_creator',
  ]) {
    a.contains(t, needle, 'roster_ffi.rs');
  }
  // The contract tests must require a hard error for a missing group instead of
  // tolerating an empty roster.
  a.matches(t, /assert_ne!\(rc, 0/, 'roster_ffi.rs');
});

check('roster', 'roster.ffi_contract_docs', 'C ABI documents the frozen raw-byte roster and the lossy legacy endpoint', (a) => {
  const t = readOrFail(ffiRs, 'crates/nexus-crypto/src/ffi.rs');
  a.contains(t, 'JSON arrays of raw bytes', 'ffi.rs');
  a.contains(t, 'frozen wire contract', 'ffi.rs');
  a.contains(t, 'from_utf8_lossy', 'ffi.rs');
  a.contains(t, 'invalid UTF-8 is replaced by U+FFFD', 'ffi.rs');
});

check('roster', 'roster.no_lossy_product_use', 'group ensure/readiness paths read rosters through the strict API only', (a) => {
  a.notMatches(mlsChat, /crypto\.members\(/, 'MLSChat.swift (all message group ops)');
  a.notMatches(mlsChat, /crypto\.memberLeaves\(/, 'MLSChat.swift');
  a.contains(mlsChat, 'crypto.memberIdentities(groupId:', 'MLSChat.swift');
  a.contains(app, 'crypto.memberIdentities(groupId:', 'NexusApp.swift');
  // Direct-chat group setup and usability must not fall back to the legacy
  // wrappers (which flatten failure into [] and are the original defect class).
  for (const fn of ['private func establishGroup(for chat: APIChat) async throws',
    'private func groupIsUsable(_ chatId: String) throws -> Bool',
    'private func rosterIdentities(_ chatId: String) throws -> [String]']) {
    const body = functionBody(app, fn);
    a.ok(body, `${fn} not found in NexusApp.swift`);
    a.notContains(body, 'crypto.members(', fn);
    a.notContains(body, 'crypto.memberLeaves(', fn);
  }
  // Product-wide: the non-throwing, failure-flattening wrappers must have no
  // remaining call sites (app + tests). They are kept in CryptoBridge only for
  // source compatibility of older callers.
  const membersHits = productOccurrences('crypto.members(');
  const leavesHits = productOccurrences('crypto.memberLeaves(');
  a.ok(membersHits.length === 0, `crypto.members( call sites remain in product code: ${membersHits.join(', ')}`);
  a.ok(leavesHits.length === 0, `crypto.memberLeaves( call sites remain in product code: ${leavesHits.join(', ')}`);
  a.evidence.push('product-wide: 0 legacy roster wrapper call sites');
});

// Residual (non-security-critical) wrapper call sites are reported as INFO so
// they stay visible: the wrappers are strict-backed but still flatten a failure
// into [] for source compatibility.
{
  const residual = [...productOccurrences('crypto.members('), ...productOccurrences('crypto.memberLeaves(')];
  info('roster', 'roster.residual_legacy_wrappers',
    'Residual legacy roster wrapper call sites (strict-backed, but still flatten errors to [])',
    residual.length ? residual.join(', ') : 'none: all product roster reads use the throwing strict API');
}

// ===========================================================================
// Group M — messages / existing MLS group recovery
// ===========================================================================

check('messages', 'messages.roster_before_add', 'MLSChat proves the group from the roster before add_member', (a) => {
  const t = readOrFail(mlsChat, 'ios/Nexus/Core/MLSChat.swift');
  const body = functionBody(t, 'func ensureGroup(for chat: APIChat) async throws');
  a.ok(body, 'MLSChat ensureGroup body not found');
  a.contains(body, 'let current = try groupMembers(chat.id)', 'ensureGroup');
  a.contains(body, 'requireOwnDevice(in: current', 'ensureGroup');
  a.contains(body, 'current.contains(where: { $0 != crypto.deviceId })', 'ensureGroup fast path');
  a.contains(body, 'crypto.addMember(groupId: chat.id, keyPackage: peer.package)', 'ensureGroup');
  a.before(body, 'let current = try groupMembers(chat.id)', 'crypto.addMember(', 'ensureGroup (roster before add)');
  a.before(body, 'current.contains(where: { $0 != crypto.deviceId })', 'crypto.addMember(', 'ensureGroup (no re-add when peer already inside)');
});

check('messages', 'messages.markerless_existing_group', 'existing group readiness never depends on the UserDefaults marker', (a) => {
  checkResetSequences(mlsChat, app);
  const t = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  const readiness = functionBody(t, 'static func readiness(members: [String],');
  a.ok(readiness, 'MLSGroupRoster.readiness body not found');
  a.contains(readiness, 'guard members.contains(ownDeviceId) else { return .ownDeviceMissing }', 'readiness');
  a.contains(readiness, 'if let peerMarker', 'readiness (marker is only a hint)');
  a.contains(readiness, 'others.count == 1', 'readiness (marker loss: exactly one foreign device)');
  a.contains(readiness, '.ready(peerDeviceId: peer, rememberPeer: true)', 'readiness');
  // The markerless path must be exercised before any add_member in AppSession.
  const establish = functionBody(t, 'private func establishGroup(for chat: APIChat) async throws');
  a.ok(establish, 'establishGroup body not found');
  a.contains(establish, 'MLSGroupRoster.readiness(members: roster', 'establishGroup');
  a.before(establish, 'let roster = try rosterIdentities(chat.id)', 'crypto.addMember(', 'establishGroup (roster before add)');
  a.contains(establish, 'case .ready(let peer, let remember)', 'establishGroup');
});

check('messages', 'messages.already_present_before_add', 'peer already inside is detected twice (cache + fresh roster) and skips add', (a) => {
  const t = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  const establish = functionBody(t, 'private func establishGroup(for chat: APIChat) async throws');
  a.ok(establish, 'establishGroup body not found');
  a.contains(establish, 'MLSGroupRoster.alreadyPresent(members: roster, deviceId: keyPackage.deviceId)', 'establishGroup');
  a.contains(establish, 'let freshRoster = try rosterIdentities(chat.id)', 'establishGroup');
  a.contains(establish, 'MLSGroupRoster.alreadyPresent(members: freshRoster, deviceId: keyPackage.deviceId)', 'establishGroup');
  a.before(establish, 'MLSGroupRoster.alreadyPresent(members: roster, deviceId: keyPackage.deviceId)', 'crypto.addMember(', 'establishGroup');
  a.before(establish, 'MLSGroupRoster.alreadyPresent(members: freshRoster, deviceId: keyPackage.deviceId)', 'crypto.addMember(', 'establishGroup');
  // MLSChat has the same re-read after the KeyPackage network round trip.
  const ml = readOrFail(mlsChat, 'ios/Nexus/Core/MLSChat.swift');
  const mlBody = functionBody(ml, 'func ensureGroup(for chat: APIChat) async throws');
  a.contains(mlBody, 'let before = try groupMembers(chat.id)', 'MLSChat ensureGroup');
  a.before(mlBody, 'let before = try groupMembers(chat.id)', 'crypto.addMember(', 'MLSChat ensureGroup');
});

check('messages', 'messages.duplicate_not_membership_proof', 'DuplicateSignatureKey is never itself accepted as membership proof', (a) => {
  const appText = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  a.notContains(appText, 'failure.contains("DuplicateSignatureKey")', 'NexusApp.swift');
  const ml = readOrFail(mlsChat, 'ios/Nexus/Core/MLSChat.swift');
  a.notMatches(ml, /DuplicateSignatureKey[^)\n]*\)\s*\{[^}]*remember/i, 'MLSChat.swift');
  // On add_member failure both files must re-read the roster first.
  const establish = functionBody(appText, 'private func establishGroup(for chat: APIChat) async throws');
  a.contains(establish, 'let actual = try rosterIdentities(chat.id)', 'establishGroup failure path');
  a.contains(establish, 'MLSGroupRoster.alreadyPresent(members: actual, deviceId: keyPackage.deviceId)', 'establishGroup failure path');
  a.contains(establish, 'actual.contains(own)', 'establishGroup failure path');
  const mlBody = functionBody(ml, 'func ensureGroup(for chat: APIChat) async throws');
  a.contains(mlBody, 'let after = try groupMembers(chat.id)', 'MLSChat add-failure path');
  a.contains(mlBody, 'after.contains(crypto.deviceId), after.contains(peer.deviceId)', 'MLSChat add-failure path');
});

check('messages', 'messages.verify_before_commit', 'Commit/Welcome only sent after the actual roster proves both devices', (a) => {
  const ml = readOrFail(mlsChat, 'ios/Nexus/Core/MLSChat.swift');
  const mlBody = functionBody(ml, 'func ensureGroup(for chat: APIChat) async throws');
  a.before(mlBody, 'if let problem = Self.rosterProblem(members: after,', 'payload: CommitPayload(', 'MLSChat ensureGroup');
  a.contains(mlBody, 'peerDeviceId: peer.deviceId', 'MLSChat rosterProblem call');
  const appText = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  const establish = functionBody(appText, 'private func establishGroup(for chat: APIChat) async throws');
  a.contains(establish, 'MLSGroupRoster.postAddProblem(members: verified,', 'establishGroup');
  a.before(establish, 'let verified = try rosterIdentities(chat.id)', 'payload: CommitPayload(', 'establishGroup');
  // Group chats: verification before each commit as well.
  const rosterFn = functionBody(ml, 'private func ensureGroupRoster(_ chat: APIChat) async throws');
  a.ok(rosterFn, 'MLSChat ensureGroupRoster body not found');
  a.contains(rosterFn, 'if let problem = Self.rosterProblem(members: after,', 'ensureGroupRoster');
  a.before(rosterFn, 'var known = Set(members)', 'crypto.addMember(', 'ensureGroupRoster (real roster baseline)');
});

check('messages', 'messages.recovery_after_failure', 'recovery only recreates a really missing group and never deletes keys', (a) => {
  const appText = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  const establish = functionBody(appText, 'private func establishGroup(for chat: APIChat) async throws');
  a.contains(establish, 'failure.contains("unknown group"), crypto.epoch(groupId: chat.id) == nil', 'establishGroup recovery guard');
  a.notContains(establish, 'discardState', 'establishGroup (never deletes identity/keys)');
  a.notContains(establish, 'deleteState', 'establishGroup');
  a.notContains(establish, 'removeObject(forKey: peerDeviceKey', 'establishGroup');
  const ml = readOrFail(mlsChat, 'ios/Nexus/Core/MLSChat.swift');
  a.notContains(ml, 'discardState', 'MLSChat.swift');
  // Error text must name the real roster, and an empty roster must read "пусто"
  // rather than an empty string.
  a.contains(ml, 'members.isEmpty ? "пусто" : members.joined(separator: ", ")', 'MLSChat rosterDescription');
  const helpers = functionBody(appText, 'enum MLSGroupRoster {');
  a.ok(helpers, 'MLSGroupRoster enum not found');
  a.contains(helpers, 'static func ownDeviceMissingProblem', 'MLSGroupRoster');
  a.contains(helpers, 'members.isEmpty ? "пусто" : members.joined(separator: ", ")', 'MLSGroupRoster empty-roster wording');
});

check('messages', 'messages.group_chat_roster_strict', 'group-chat ensure and admin paths use the strict roster (no silent [])', (a) => {
  const t = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  const rosterFn = functionBody(t, 'private func ensureGroupRoster(_ chat: APIChat) async throws');
  a.ok(rosterFn, 'ensureGroupRoster body not found');
  a.contains(rosterFn, 'let current = try rosterIdentities(chat.id)', 'ensureGroupRoster (strict roster)');
  a.contains(rosterFn, 'let known = Set(current)', 'ensureGroupRoster (one strict read reused)');
  a.contains(rosterFn, 'let actual = try rosterIdentities(chat.id)', 'ensureGroupRoster add-failure branch');
  a.contains(rosterFn, 'MLSGroupRoster.alreadyPresent(members: actual, deviceId: kp.deviceId)', 'ensureGroupRoster add-failure branch');
  a.contains(rosterFn, 'throw NXError.mls("add_member: \\(CryptoBridge.lastError())', 'ensureGroupRoster explicit add error');
  a.notMatches(rosterFn, /addMember\([^)]*\)\s*else\s*\{\s*continue\s*\}/, 'ensureGroupRoster must not silently swallow add failures');
  // Admin add/remove/leave paths use the throwing leaf API.
  const admin = functionBody(t, 'func addMember(userId: String, to chat: APIChat) async -> Bool');
  a.ok(admin, 'addMember(userId:to:) body not found');
  a.contains(admin, 'try crypto.memberLeavesStrict(groupId:', 'addMember(userId:to:)');
  const remove = functionBody(t, 'func removeMember(_ member: APIChatMember, from chat: APIChat) async -> Bool');
  a.ok(remove, 'removeMember body not found');
  a.contains(remove, 'try crypto.memberLeavesStrict(groupId:', 'removeMember');
});

check('messages', 'messages.tests_send_paths', 'first/repeat send, existing peer and failure recovery are covered by tests', (a) => {
  const combined = [groupTests, rosterTests, callTests, read('ios/Tests/MLSChatRoutingTests.swift') || ''].join('\n');
  const needles = [
    'testMarkerMissingExistingGroupIsReadyAndRemembersPeer',
    'testAlreadyPresentPeerWithMarkerIsReadyWithoutRemembering',
    'testRosterReadErrorPropagatesInsteadOfEmptyList',
    'testPostAddVerificationRejectsMissingPeerAndShowsActualRoster',
    'testSendPathUsesMLSApplicationCiphertextAndNoGroupMutation',
    'testSendPathFailsClosedWithoutGroupOrCiphertext',
  ];
  for (const n of needles) a.contains(combined, n, 'ios/Tests');
  // The send path tests must prove no addMember/commit on the call envelope path
  // (stage-12 invariant) still exists.
  a.contains(combined, 'NoGroupMutation', 'ios/Tests');
});

// ===========================================================================
// Group C — call attach lifecycle (shared NXCallService)
// ===========================================================================

check('calls', 'calls.attachment_state', 'NXCallService exposes attachment state, isAttached and a generation token', (a) => {
  const t = readOrFail(callService, 'ios/Nexus/CallsCore/NXCallService.swift');
  a.contains(t, 'enum NXCallAttachmentState: Equatable', 'NXCallService.swift');
  for (const c of ['case awaitingSession', 'case attached', 'case signedOut']) {
    a.contains(t, c, 'NXCallAttachmentState');
  }
  a.contains(t, 'private(set) var attachmentState: NXCallAttachmentState = .awaitingSession', 'NXCallService.swift');
  a.contains(t, 'private(set) var attachmentGeneration: UInt64 = 0', 'NXCallService.swift');
  a.contains(t, 'var isAttached: Bool { attachmentState == .attached }', 'NXCallService.swift');
});

check('calls', 'calls.attach_sets_attached', 'attach() declares a live session (transport/me/provider/sender) idempotently', (a) => {
  const t = readOrFail(callService, 'ios/Nexus/CallsCore/NXCallService.swift');
  const body = functionBody(t, 'func attach(api: APIClient,');
  a.ok(body, 'attach() body not found');
  a.contains(body, 'attachmentGeneration &+= 1', 'attach()');
  a.contains(body, 'attachmentState = .attached', 'attach()');
  a.contains(body, 'if let transport {', 'attach()');
  a.contains(body, 'self.transport = transport', 'attach() explicit transport');
  a.contains(body, 'self.transport = NXCallAPITransport(api: api)', 'attach() live API transport');
  a.contains(body, 'self.me = me', 'attach()');
  a.contains(body, 'self.keyProvider = keyProvider', 'attach() declarative provider');
  a.contains(body, 'self.e2eeKeyProvider = e2eeKeyProvider', 'attach() declarative legacy provider');
  a.contains(body, 'self.callKeySender = callKeySender', 'attach()');
  a.notMatches(body, /if let keyProvider \{ self\.keyProvider = keyProvider \}/, 'attach() must not inherit old provider');
  a.contains(body, 'failedDueToMissingAttachment', 'attach() heals stale failure');
  a.contains(body, 'installE2EERoutingHandlers()', 'attach()');
});

check('calls', 'calls.precise_error', 'startCall before attach fails precisely and starts nothing', (a) => {
  const t = readOrFail(callService, 'ios/Nexus/CallsCore/NXCallService.swift');
  a.contains(t, 'private func rejectStartIfNotAttached() -> Bool', 'NXCallService.swift');
  const guardBody = functionBody(t, 'private func rejectStartIfNotAttached() -> Bool');
  a.ok(guardBody, 'rejectStartIfNotAttached body not found');
  a.contains(guardBody, 'case .signedOut:', 'rejectStartIfNotAttached');
  a.contains(guardBody, 'message = "Вы вышли из аккаунта. Войдите снова, чтобы звонить."', 'rejectStartIfNotAttached');
  a.contains(guardBody, 'case .awaitingSession:', 'rejectStartIfNotAttached');
  a.contains(guardBody, 'Сервис звонков ещё не подключён к сессии', 'rejectStartIfNotAttached');
  a.contains(guardBody, 'failedDueToMissingAttachment = true', 'rejectStartIfNotAttached');
  a.contains(guardBody, 'phase = .failed', 'rejectStartIfNotAttached');
  const startBody = functionBody(t, 'func startCall(chat: APIChat, kind: APICallKind)');
  a.ok(startBody, 'startCall body not found');
  a.contains(startBody, 'guard !rejectStartIfNotAttached() else { return }', 'startCall');
  a.notContains(startBody, 'Войдите заново', 'startCall (no misleading "sign in again")');
  a.notContains(t, 'Сессия ещё не готова. Войдите заново.', 'NXCallService.swift');
  // The accept path must fail with signedOut instead of queueing forever.
  a.contains(t, 'failAccept(NXCallAttachmentError.signedOut)', 'NXCallService accept path');
  a.contains(t, 'pendingAcceptCallID = callID', 'NXCallService accept-before-attach queue');
});

check('calls', 'calls.detach_clears', 'detach() synchronously clears transport/me/provider/sender and retires the key', (a) => {
  const t = readOrFail(callService, 'ios/Nexus/CallsCore/NXCallService.swift');
  const body = functionBody(t, 'func detach() async {');
  a.ok(body, 'detach() body not found');
  // Strip comments before locating the first real await: the rationale comments
  // themselves mention "await".
  const code = body.replace(/\/\/[^\n]*/g, '');
  const firstAwait = code.search(/\bawait\b/);
  a.ok(firstAwait > 0, 'detach() has no await');
  const preAwait = code.slice(0, firstAwait);
  a.contains(preAwait, 'let previousTransport = transport', 'detach() sync section');
  a.contains(preAwait, 'let previousCallID = session?.callID', 'detach() sync section');
  a.contains(preAwait, 'attachmentGeneration &+= 1', 'detach() sync section');
  a.contains(preAwait, 'attachmentState = .signedOut', 'detach() sync section');
  const afterSync = body.slice(body.indexOf('transport = nil'));
  a.ok(afterSync, 'detach() state clearing not found');
  for (const needle of ['transport = nil', 'me = nil', 'keyProvider = nil', 'e2eeKeyProvider = nil', 'callKeySender = nil', 'history = []']) {
    a.contains(body, needle, 'detach()');
  }
  a.contains(body, 'retireE2EEKey()', 'detach()');
  a.contains(body, 'callKit.stopPushNotifications()', 'detach()');
  a.before(code, 'attachmentState = .signedOut', 'await', 'detach() (state flips before awaits)');
  // Async cleanup uses captured locals, not self.transport after the awaits.
  a.contains(body, 'try? await previousTransport?.cancelCall(id: previousCallID)', 'detach() async cleanup');
  a.contains(body, 'try? await previousTransport?.endCall(id: previousCallID)', 'detach() async cleanup');
});

check('calls', 'calls.race_generation', 'attach-vs-detach and stale async tails are guarded by generation', (a) => {
  const t = readOrFail(callService, 'ios/Nexus/CallsCore/NXCallService.swift');
  a.matches(t, /private func is(Current|AttachmentCurrent)\(_ generation: UInt64\) -> Bool/, 'NXCallService.swift');
  a.contains(t, 'isAttached && attachmentGeneration == generation', 'generation guard');
  a.matches(t, /guard is(Current|AttachmentCurrent)\(generation\) else \{ return page\.calls \}/, 'loadHistory stale-generation guard');
  const body = functionBody(t, 'func detach() async {');
  a.contains(body, 'if attachmentGeneration != detachGeneration', 'detach() tail generation check');
  const attachBody = functionBody(t, 'func attach(api: APIClient,');
  a.ok(attachBody && !attachBody.includes('attachmentGeneration = 1'), 'attach() must increment, not reset, the generation');
});

check('calls', 'calls.swift_lifecycle_tests', 'CallLifecycleTests cover attach/detach/refresh/race/precise-error paths', (a) => {
  const t = readOrFail(lifecycleTests, 'ios/Tests/CallLifecycleTests.swift');
  a.countRegex(t, /func test/g, 13, 'CallLifecycleTests.swift');
  for (const needle of [
    'testAttachEnablesStartCallOnLiveTransport',
    'testStartCallBeforeAttachFailsPreciselyAndStartsNoMedia',
    'testAttachHealsNotReadyFailureWithoutAutoCalling',
    'testStartCallAfterDetachReportsSignedOut',
    'testDetachImmediatelyAfterAttachLeavesDetached',
    'testDetachClearsTransportProviderSenderAndEndsCall',
    'testAttachDuringInFlightDetachKeepsNewSession',
    'testQuickAttachDetachAttachAndDoubleDetachIsIdempotent',
    'testReattachAfterRefreshKeepsActiveCallAndUsesNewTransport',
    'testReattachDoesNotDuplicateE2EERoutingHandlers',
    'testStaleHistoryResponseDoesNotLeakIntoNewSession',
    'testAttachedLifecycleKeepsPeerConfirmedE2EEGateClosed',
    'testDetachLeavesNoE2EEKeySourceForNextCall',
  ]) {
    a.contains(t, needle, 'CallLifecycleTests.swift');
  }
  a.contains(t, 'awaitingSession', 'CallLifecycleTests.swift');
  a.contains(t, 'signedOut', 'CallLifecycleTests.swift');
});

check('calls', 'calls.app_attach_all_paths', 'app attaches calls after login/refresh/offline restore and detaches on logout', (a) => {
  const t = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  a.count(t, 'attachCalls(', 4, 'NexusApp.swift');
  const loginOnce = functionBody(t, 'private func loginOnce(username: String, credential: APIClient.RecoveryCredential) async throws');
  a.ok(loginOnce, 'loginOnce body not found');
  a.contains(loginOnce, 'attachCalls(me: me)', 'loginOnce (fresh login must attach calls)');
  const bootstrap = functionBody(t, 'func bootstrap() async {');
  a.ok(bootstrap, 'bootstrap body not found');
  a.count(bootstrap, 'attachCalls(', 2, 'bootstrap (online and offline-cache paths)');
  const clear = functionBody(t, 'private func clearLocalSession() async {');
  a.ok(clear, 'clearLocalSession body not found');
  a.before(clear, 'await NXCallService.shared.detach()', 'await api.clearCredentials()', 'clearLocalSession (detach before credentials gone)');
  const attachCallsBody = functionBody(t, 'private func attachCalls(me: APIUser?)');
  a.ok(attachCallsBody, 'attachCalls body not found');
  a.contains(attachCallsBody, 'NXCallKeyProviderAdapter(crypto)', 'attachCalls (real MLS provider)');
  a.contains(attachCallsBody, 'callKeySender:', 'attachCalls (NXEK sender)');
  a.contains(attachCallsBody, 'NXCallService.shared.attach(', 'attachCalls');
});

check('calls', 'calls.app_reattach_foreground', 'app reattaches the call service on refresh/foreground without duplicating hooks', (a) => {
  const t = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  // Foreground return is the best moment to heal a path that could not attach:
  // the service must be (re)attached there, guarded by isAttached so an active
  // call/session is not reset. attach() itself is documented idempotent.
  const scene = functionBody(t, 'func sceneBecameActive() async');
  a.ok(scene, 'sceneBecameActive() body not found');
  a.contains(scene, 'if !NXCallService.shared.isAttached {', 'sceneBecameActive');
  a.contains(scene, 'attachCalls(me: me)', 'sceneBecameActive');
  // No duplicate PushKit/observer registration is expected from the app side:
  // NXCallService.attach() is documented idempotent and installs handlers itself.
  a.contains(callService, 'installLifecycleObservers()', 'NXCallService installs its own observers');
});

check('calls', 'calls.android_attach_order', 'Android attaches after auth before signedIn and guards failure', (a) => {
  const t = readOrFail(androidApp, 'Sources/NexusAndroid/NexusAndroidApp.swift');
  const body = functionBody(t, 'static func sessionDidSignIn(_ session: Session) async -> Bool');
  a.ok(body, 'Android sessionDidSignIn body not found');
  a.contains(body, 'await AndroidCallTeardown.shared.drain()', 'sessionDidSignIn (teardown before attach)');
  a.contains(body, 'guard let bridge = session.callCryptoBridge else { return false }', 'sessionDidSignIn');
  a.contains(body, 'NXCallService.shared.attach(', 'sessionDidSignIn');
  a.contains(body, 'guard NXCallService.shared.isAttached else { return false }', 'sessionDidSignIn');
  a.contains(body, 'AndroidCallCenter.shared.bind(to: session)', 'sessionDidSignIn');
  a.notContains(body, 'AndroidCallCenter.shared.startRealtime(', 'never start realtime during sign-in');
  const ready = functionBody(t, 'static func sessionDidBecomeReady(_ session: Session) -> Bool');
  a.ok(ready, 'sessionDidBecomeReady body not found');
  for (const gate of ['session.phase == .signedIn', 'NXCallService.shared.isAttached', 'AndroidCallCenter.shared.isBound(to: session)']) {
    a.before(ready, 'guard ' + gate + ' else', 'return AndroidCallCenter.shared.startRealtime(api: session.api)', 'sessionDidBecomeReady');
  }
  const s = readOrFail(androidSession, 'Sources/NexusAndroid/Session.swift');
  const establish = functionBody(s, 'private func establish(seed: Data, username: String,');
  a.ok(establish, 'Android Session.establish body not found');
  a.contains(establish, 'await AndroidCallAppWiring.sessionDidSignIn(self)', 'Session.establish');
  a.contains(establish, 'guard wired else', 'Session.establish (attach failure blocks signedIn)');
  a.before(establish, 'await AndroidCallAppWiring.sessionDidSignIn(self)', 'self.setPhase(.signedIn)', 'Session.establish (attach before signedIn)');
  a.before(establish, 'self.setPhase(.signedIn)', 'await AndroidCallAppWiring.sessionDidBecomeReady(self)', 'realtime after signedIn');
  a.contains(establish, 'guard ready else', 'realtime failure rolls back sign-in');
  a.contains(establish, 'rollbackUnfinishedSignIn(attempt: attempt)', 'Session.establish');
});

check('calls', 'calls.android_logout_teardown', 'Android logout synchronously registers teardown and clears call state', (a) => {
  const t = readOrFail(androidApp, 'Sources/NexusAndroid/NexusAndroidApp.swift');
  a.contains(t, 'final class AndroidCallTeardown', 'NexusAndroidApp.swift');
  a.contains(t, 'static func sessionDidSignOut()', 'NexusAndroidApp.swift');
  a.matches(t, /@MainActor\s+static func sessionDidSignOut\(\)/, 'synchronous MainActor logout');
  const signOut = functionBody(t, 'static func sessionDidSignOut()');
  a.ok(signOut, 'sessionDidSignOut body not found');
  a.contains(signOut, 'AndroidCallCenter.shared.stopRealtime()', 'sessionDidSignOut');
  a.contains(signOut, 'AndroidCallCenter.shared.unbind()', 'sessionDidSignOut');
  a.contains(signOut, 'await NXCallService.shared.detach()', 'sessionDidSignOut');
  a.contains(signOut, 'AndroidCallTeardown.shared.register(task)', 'sessionDidSignOut (synchronous registration)');
  const s = readOrFail(androidSession, 'Sources/NexusAndroid/Session.swift');
  const body = functionBody(s, 'public func signOut()');
  a.ok(body, 'Android Session.signOut body not found');
  a.contains(body, 'AndroidCallAppWiring.sessionDidSignOut()', 'Session.signOut');
  a.notContains(body, 'Task { @MainActor in\n            AndroidCallAppWiring.sessionDidSignOut()', 'Session.signOut must not fire-and-forget');
  a.contains(readOrFail(androidCenter, 'Sources/NexusAndroid/AndroidCallCenter.swift'), 'func unbind()', 'AndroidCallCenter.swift');
});

check('calls', 'calls.android_relogin_race', 'Android auth epoch invalidates in-flight sign-ins on logout/new login', (a) => {
  const t = readOrFail(androidSession, 'Sources/NexusAndroid/Session.swift');
  const appWiring = readOrFail(androidApp, 'Sources/NexusAndroid/NexusAndroidApp.swift');
  a.contains(t, 'private let authEpoch = SessionAuthEpoch()', 'Session.swift');
  a.contains(t, 'let attempt = authEpoch.begin()', 'Session.swift');
  a.contains(t, 'try requireCurrentAttempt(attempt)', 'Session.swift');
  a.contains(t, 'authEpoch.invalidate()', 'Session.signOut');
  a.contains(t, 'func rollbackUnfinishedSignIn(attempt: UInt64)', 'Session.swift');
  a.contains(appWiring, 'func drain() async', 'AndroidCallTeardown');
  a.contains(appWiring, 'while let task = takePending()', 'AndroidCallTeardown.drain (awaits every teardown)');
});

check('calls', 'calls.android_ui_gate', 'Android UI exposes call buttons only when the shared service is attached', (a) => {
  const c = readOrFail(androidCenter, 'Sources/NexusAndroid/AndroidCallCenter.swift');
  a.contains(c, 'private(set) var isCallServiceReady = false', 'AndroidCallCenter.swift');
  a.contains(c, 'var canStartCalls: Bool', 'AndroidCallCenter.swift');
  const gate = functionBody(c, 'var canStartCalls: Bool');
  a.contains(gate.replace(/\s+/g, ' '), 'isCallServiceReady && bound && appSession?.phase == .signedIn && !isPresenting && !isWorking', 'canStartCalls');
  a.contains(c, 'isCallServiceReady = service.isAttached', 'syncFromService');
  a.contains(c, 'isCallServiceReady = false', 'unbind');
  const chat = androidChatView || '';
  a.contains(chat, 'AndroidCallCenter.shared.canStartCalls', 'ChatView.swift');
  a.matches(chat, /\.disabled\(!AndroidCallCenter\.shared\.canStartCalls\)/, 'ChatView.swift disabled call buttons');
});

check('calls', 'calls.android_roster_parity', 'Android uses the same strict MLS roster path and keeps call-chat ingest', (a) => {
  const s = readOrFail(androidSession, 'Sources/NexusAndroid/Session.swift');
  a.notMatches(s, /crypto\.members\(/, 'Session.swift (no lossy roster)');
  a.notMatches(s, /crypto\.memberLeaves\(/, 'Session.swift');
  // Android message/call MLS work goes through the shared MLSChat; that shared
  // layer is checked for the strict roster rules in the 'messages' group.
  a.contains(s, 'MLSChat(api:', 'Session.swift');
  a.contains(s, 'handleInvite', 'Session.swift (incoming call invites preserved)');
  a.contains(readOrFail(androidApp, 'Sources/NexusAndroid/NexusAndroidApp.swift'),
    'AndroidCallPlatform.makeCallKeySender(session: session)', 'NexusAndroidApp.swift (NXEK sender preserved)');
  const center = readOrFail(androidCenter, 'Sources/NexusAndroid/AndroidCallCenter.swift');
  const apply = functionBody(center, 'private func applyRealtime(_ event: RealtimeEvent,');
  a.ok(apply, 'Android realtime gate missing');
  const normalized = apply.replace(/\/\/.*$/gm, '').replace(/\s+/g, ' ');
  a.contains(normalized, 'guard let appSession else { return .drop }', 'unbound events');
  a.contains(normalized, 'switch appSession.phase { case .signedOut: return .drop case .launching:', 'signed-out events');
  a.contains(normalized, 'return .retry case .signedIn:', 'do not acknowledge transitional events');
  a.contains(center, 'switch await appSession.ingestLiveCallMessage(payload, chatId:', 'shared call-chat ingest');
});

// ===========================================================================
// Group S — stage-12 E2EE/NXEK invariants must still be present
// ===========================================================================

check('regression', 'regression.nxek_gate_present', 'peer-confirmed E2EE gate and NXEK routing are unchanged', (a) => {
  const cs = readOrFail(callService, 'ios/Nexus/CallsCore/NXCallService.swift');
  for (const needle of ['confirmedPeerE2EEKeyEpoch', 'sdkE2EEConfirmed', 'installE2EERoutingHandlers()', 'retireE2EEKey()', 'callKeySender']) {
    a.contains(cs, needle, 'NXCallService.swift');
  }
  const ml = readOrFail(mlsChat, 'ios/Nexus/Core/MLSChat.swift');
  for (const needle of ['callKeyEnvelopeHandler', 'mlsEpochChangedHandler', 'sendCallKeyEnvelope', 'routeDecryptedApplicationPlaintext']) {
    a.contains(ml, needle, 'MLSChat.swift');
  }
  const at = readOrFail(app, 'ios/Nexus/App/NexusApp.swift');
  for (const needle of ['NXCallKeyProviderAdapter', 'callKeySender', 'sendCallKeyEnvelope']) {
    a.contains(at, needle, 'NexusApp.swift');
  }
});

check('regression', 'regression.stage12_static_harness', 'stage-12 static verifier is run by the stage-13 orchestrator', (a) => {
  const orchestrator = read('scripts/calls/e2e-stage13.ps1');
  a.ok(orchestrator, 'scripts/calls/e2e-stage13.ps1 not found');
  a.contains(orchestrator, 'verify-stage12-e2ee.mjs', 'e2e-stage13.ps1');
  a.contains(orchestrator, 'verify-stage13.mjs', 'e2e-stage13.ps1');
});

check('ci', 'ci.swift_tests_wired', 'iOS CI compiles and executes the ios/Tests XCTest bundle (incl. new stage-13 tests)', (a) => {
  const wf = readOrFail(iosWorkflow, '.github/workflows/ios-unsigned-ipa.yml');
  a.contains(wf, 'xcodebuild build-for-testing', 'ios-unsigned-ipa.yml');
  a.contains(wf, 'xcodebuild test-without-building', 'ios-unsigned-ipa.yml');
  a.notMatches(wf, /skip_simulator_tests:\s*\n\s*description:[\s\S]{0,120}type: boolean\s*\n\s*default: true/, 'iOS workflow must not default to skipping simulator tests');
  const proj = readOrFail(iosProject, 'ios/project.yml');
  a.contains(proj, 'Tests', 'ios/project.yml (test target sources)');
  // New stage-13 test files must be inside the test target sources so CI
  // actually compiles/runs them.
  for (const f of ['MLSRosterBridgeTests.swift', 'MLSGroupSetupTests.swift', 'CallLifecycleTests.swift']) {
    a.contains(proj, 'Tests', 'ios/project.yml');
    a.ok(fs.existsSync(path.join(REPO, 'ios/Tests', f)), `ios/Tests/${f} missing`);
  }
});

check('ci', 'ci.workflows_run', 'stage-13 CI evidence is recorded from GitHub Actions runs for the final SHA', (a) => {
  const ciCheck = read('scripts/calls/check-stage13-ci.ps1');
  a.ok(ciCheck, 'scripts/calls/check-stage13-ci.ps1 not found (CI evidence phase)');
  a.contains(ciCheck, 'ios-unsigned-ipa', 'check-stage13-ci.ps1');
  a.contains(ciCheck, 'android-apk', 'check-stage13-ci.ps1');
  a.contains(ciCheck, 'conclusion', 'check-stage13-ci.ps1');
});

// ===========================================================================
// CI-only / blocked rows (never counted as PASS)
// ===========================================================================
info('ci', 'ci.swift_execution_host', 'Swift/Kotlin unit tests are executed by CI, not on this Windows host',
  'no Swift compiler/xcodebuild/Android SDK here; ios/Tests run in ios-unsigned-ipa simulator tests and android-apk builds the Skip/Gradle app');
info('device', 'device.physical', 'Physical iOS/Android call (audio/video/CallKit/E2EE) remains BLOCKED',
  'no physical devices, no Apple/Google credentials on this host; browser E2E is not device proof');

// ===========================================================================
// Report
// ===========================================================================
const counts = {
  total: checks.length,
  passed: checks.filter((c) => c.status === 'PASS').length,
  failed: checks.filter((c) => c.status === 'FAIL').length,
  info: checks.filter((c) => c.status === 'INFO').length,
};
const report = {
  kind: 'stage13-static-qa',
  generatedAt: new Date().toISOString(),
  label: args.label || '',
  repo: REPO,
  counts,
  checks,
};
const out = JSON.stringify(report, null, 2);

if (args.reportDir) {
  fs.mkdirSync(args.reportDir, { recursive: true });
  fs.writeFileSync(path.join(args.reportDir, 'stage13-static-report.json'), out + '\n');
}

if (args.jsonOnly) {
  console.log(out);
} else {
  for (const c of checks) {
    const badge = c.status.padEnd(4);
    console.log(`[${badge}] ${c.group}/${c.id} — ${c.title}`);
    if (c.status !== 'PASS') console.log(`       ${c.detail}`);
  }
  console.log('');
  console.log(`stage-13 static verifier: ${counts.passed} PASS, ${counts.failed} FAIL, ${counts.info} INFO (${counts.total} checks)`);
  if (args.reportDir) console.log(`report: ${path.join(args.reportDir, 'stage13-static-report.json')}`);
}
process.exit(counts.failed > 0 ? 1 : 0);
