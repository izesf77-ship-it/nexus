#!/usr/bin/env node
/**
 * NEXUS stage 16.1 — independent regression verifier for the Android realtime
 * startup race (`establish()` used to start the WebSocket before the session
 * reached `.signedIn`, and `AndroidCallCenter.applyRealtime` used to return
 * `.drop` for a not-yet-signed-in session; `.drop` is ACKed, so the first
 * message.new / mls_commit / NXEK / call.invite were acknowledged, lastSeq
 * advanced and the events were lost).
 *
 * What this script is
 * -------------------
 * A deterministic, offline verifier with two layers:
 *
 *   1. SOURCE CONTRACT checks (S1..S6, R1..R2, T1) over the real Swift files:
 *      the establish order, the applyRealtime classification, synchronous WS
 *      stop on signOut, the single realtime client, call-button gating, the
 *      shared RealtimeClient ACK rules, and the Android immediate-event routing
 *      (call.*, mls_commit, NXEK) with one-shot MLS dedupe.
 *   2. LOGICAL SCENARIOS (L*) — a small executable policy model whose inputs
 *      are the facts parsed in layer 1 (order facts, .drop/.retry classification,
 *      ACK rules, dedupe). It walks the race schedules: immediate events at WS
 *      connect/login, an event in the transitional state, logout during connect,
 *      fast logout/login, reconnect after network loss, and app restart.
 *
 * It does NOT run Swift, Android, a WebSocket or a device. Layer 2 is a model,
 * not execution of the app; the Swift XCTest suite (ios/Tests) is the runtime
 * test gate and this script's T* checks assert the ACK regression tests exist.
 *
 * Usage:
 *   node scripts/android/verify-lifecycle.mjs [--repo <dir>] [--verbose] [--json]
 *
 *   --repo <dir>   tree to verify (default: repository root, two levels up)
 *   --verbose      print per-check evidence lines
 *   --json         also print a machine-readable result object
 *
 * Exit code: 0 when every check passes, 1 otherwise, 2 on usage/IO error.
 *
 * Expected QA use:
 *   baseline d3799b3 (clean extraction):  exit 1 (race proves itself)
 *   fixed tree (task-39, lifecycle):       exit 0
 *
 * No secrets, no network, no timers, no random: output is byte-stable for a
 * given tree (path header aside).
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const flag = (name) => argv.includes(name);
function option(name, fallback) {
  const i = argv.indexOf(name);
  if (i === -1) return fallback;
  const v = argv[i + 1];
  if (v === undefined || v.startsWith('--')) {
    console.error(`error: ${name} needs a value`);
    process.exit(2);
  }
  return v;
}
const REPO = path.resolve(option('--repo', path.resolve(HERE, '..', '..')));
const VERBOSE = flag('--verbose');
const JSON_OUT = flag('--json');

// ---------------------------------------------------------------------------
// Tiny reporting framework
// ---------------------------------------------------------------------------

const passed = [];
const failed = [];

function report(id, title, ok, evidence = []) {
  const item = { id, title, ok: !!ok, evidence: evidence.filter(Boolean) };
  if (ok) passed.push(item);
  else failed.push(item);
}

// ---------------------------------------------------------------------------
// Swift source helpers: comment/string-aware, index-preserving lexer
// ---------------------------------------------------------------------------

/**
 * Returns two same-length views of `src`:
 *  - `noComments`: comments blanked, string literals kept (so event names such
 *    as "message.new" stay greppable);
 *  - `masked`: comments AND string interiors blanked, braces/parens kept, so
 *    structure extraction ignores braces in strings/comments.
 * Newlines are preserved, therefore indices in both views match the original
 * and each other.
 */
function lexSwift(src) {
  const n = src.length;
  const nc = new Array(n);
  const mk = new Array(n);
  const blank = (c) => (c === '\n' || c === '\r' ? c : ' ');
  let i = 0;
  while (i < n) {
    const c = src[i];
    // line comment
    if (c === '/' && src[i + 1] === '/') {
      while (i < n && src[i] !== '\n') { nc[i] = ' '; mk[i] = ' '; i += 1; }
      continue;
    }
    // nested block comment
    if (c === '/' && src[i + 1] === '*') {
      let depth = 0;
      while (i < n) {
        if (src[i] === '/' && src[i + 1] === '*') {
          depth += 1; nc[i] = ' '; mk[i] = ' '; nc[i + 1] = ' '; mk[i + 1] = ' '; i += 2; continue;
        }
        if (src[i] === '*' && src[i + 1] === '/') {
          depth -= 1; nc[i] = ' '; mk[i] = ' '; nc[i + 1] = ' '; mk[i + 1] = ' '; i += 2;
          if (depth === 0) break;
          continue;
        }
        nc[i] = blank(src[i]); mk[i] = blank(src[i]); i += 1;
      }
      continue;
    }
    // string literal (plain, multiline, raw #"..."# / #"""..."""#)
    let hashes = 0;
    while (src[i + hashes] === '#') hashes += 1;
    if (src[i + hashes] === '"') {
      const quoteStart = i + hashes;
      const triple = src.startsWith('"""', quoteStart);
      const delim = triple ? '"""' : '"';
      const close = delim + '#'.repeat(hashes);
      let j = i;
      while (j < quoteStart + delim.length) { nc[j] = src[j]; mk[j] = src[j]; j += 1; }
      while (j < n) {
        if (src.startsWith(close, j)) {
          for (let k = j; k < j + close.length; k += 1) { nc[k] = src[k]; mk[k] = src[k]; }
          j += close.length;
          break;
        }
        if (!triple && hashes === 0 && src[j] === '\\' && j + 1 < n) {
          nc[j] = src[j]; mk[j] = ' '; nc[j + 1] = src[j + 1]; mk[j + 1] = blank(src[j + 1]); j += 2; continue;
        }
        nc[j] = src[j]; mk[j] = blank(src[j]); j += 1;
      }
      i = j;
      continue;
    }
    nc[i] = c; mk[i] = c; i += 1;
  }
  return { noComments: nc.join(''), masked: mk.join('') };
}

function matchDelim(masked, openIdx, open, close) {
  let depth = 0;
  for (let i = openIdx; i < masked.length; i += 1) {
    if (masked[i] === open) depth += 1;
    else if (masked[i] === close) {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return -1;
}
const matchBrace = (masked, openIdx) => matchDelim(masked, openIdx, '{', '}');
const matchParen = (masked, openIdx) => matchDelim(masked, openIdx, '(', ')');

function escapeRe(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }

/** Every `func <name>(...)` in `src`, with brace-matched body. */
function extractFuncs(src, name) {
  const { noComments, masked } = lexSwift(src);
  const out = [];
  const re = new RegExp(`\\bfunc\\s+${escapeRe(name)}\\s*\\(`, 'g');
  let m;
  while ((m = re.exec(masked))) {
    const openParen = m.index + m[0].length - 1;
    const closeParen = matchParen(masked, openParen);
    if (closeParen < 0) continue;
    let brace = -1;
    for (let k = closeParen + 1; k < masked.length; k += 1) {
      if (masked[k] === '{') { brace = k; break; }
      // A new declaration before any brace means this was not a function body.
      if (masked[k] === '\n' && /\bfunc\s/.test(masked.slice(k, k + 40))) break;
    }
    if (brace < 0) continue;
    const end = matchBrace(masked, brace);
    if (end < 0) continue;
    out.push({
      name,
      fullStart: m.index,
      fullEnd: end + 1,
      header: noComments.slice(m.index, brace).trim(),
      bodyStart: brace + 1,
      bodyEnd: end,
      body: noComments.slice(brace + 1, end),
      maskedBody: masked.slice(brace + 1, end),
      noComments,
      masked,
    });
  }
  return out;
}

function extractFunc(src, name) {
  const all = extractFuncs(src, name);
  return all.length ? all[0] : null;
}

/** Computed property `var <name>: ... { ... }`. */
function extractProp(src, name) {
  const { noComments, masked } = lexSwift(src);
  const re = new RegExp(`\\bvar\\s+${escapeRe(name)}\\s*:[^{=\\n]*\\{`, 'g');
  const m = re.exec(masked);
  if (!m) return null;
  const brace = m.index + m[0].length - 1;
  const end = matchBrace(masked, brace);
  if (end < 0) return null;
  return {
    header: noComments.slice(m.index, brace).trim(),
    body: noComments.slice(brace + 1, end),
    maskedBody: masked.slice(brace + 1, end),
  };
}

/** Blank every `Task { ... }` / `Task.detached { ... }` / async-dispatch block. */
function stripDeferred(nc, mk) {
  const out = nc.split('');
  const re = /\b(?:Task(?:\.detached)?(?:\s*<[^{};]*>)?(?:\s*\([^{};]*\))?|DispatchQueue\.[A-Za-z0-9_]+\.(?:async|asyncAfter)(?:\s*\([^{};]*\))?)\s*\{/g;
  let m;
  while ((m = re.exec(mk))) {
    // For DispatchQueue.asyncAfter(deadline: ...) { the first `{` after the
    // call is found by the regex only when no braces intervene; that is enough
    // for this codebase. For plain `Task {` the regex ends at the brace.
    let brace = mk.indexOf('{', m.index + m[0].length - 1);
    if (brace < 0) continue;
    const end = matchBrace(mk, brace);
    if (end < 0) continue;
    for (let k = m.index; k <= end; k += 1) {
      if (out[k] !== '\n' && out[k] !== '\r') out[k] = ' ';
    }
  }
  return out.join('');
}

/** Top-level guard/if statements in a slice, with brace-matched bodies. */
function controlStatements(nc, mk, start = 0, end = nc.length) {
  const out = [];
  const re = /\b(guard|if)\b/g;
  re.lastIndex = start;
  let m;
  while ((m = re.exec(mk)) && m.index < end) {
    const keyword = m[1];
    if (keyword === 'if') {
      const brace = topLevelBrace(mk, m.index + m[0].length, end);
      if (brace < 0) continue;
      const close = matchBrace(mk, brace);
      if (close < 0 || close > end) continue;
      out.push({
        keyword,
        index: m.index,
        cond: nc.slice(m.index + m[0].length, brace).trim(),
        body: nc.slice(brace + 1, close),
        fullEnd: close,
      });
      re.lastIndex = close;
    } else {
      const elseIdx = mk.indexOf('else', m.index + m[0].length);
      if (elseIdx < 0 || elseIdx > end) continue;
      const brace = mk.indexOf('{', elseIdx);
      if (brace < 0 || brace > end) continue;
      const close = matchBrace(mk, brace);
      if (close < 0 || close > end) continue;
      out.push({
        keyword,
        index: m.index,
        cond: nc.slice(m.index + m[0].length, elseIdx).trim(),
        body: nc.slice(brace + 1, close),
        fullEnd: close,
      });
      re.lastIndex = close;
    }
  }
  return out;
}

function topLevelBrace(mk, from, end) {
  let parens = 0;
  for (let i = from; i < end; i += 1) {
    const c = mk[i];
    if (c === '(' || c === '[') parens += 1;
    else if (c === ')' || c === ']') parens -= 1;
    else if (c === '{') {
      if (parens <= 0) return i;
    } else if (c === ';' || c === '}') {
      if (parens <= 0) return -1;
    }
  }
  return -1;
}

function findCalls(nc, regex, from = 0) {
  const out = [];
  const re = new RegExp(regex.source, regex.flags.includes('g') ? regex.flags : `${regex.flags}g`);
  re.lastIndex = from;
  let m;
  while ((m = re.exec(nc))) out.push({ index: m.index, text: m[0], groups: m.slice(1) });
  return out;
}

/** Split `switch` body into case label -> block text. */
function switchCases(switchBody) {
  const cases = [];
  const re = /\b(?:case\s+([^:]+)|default)\s*:/g;
  let m;
  while ((m = re.exec(switchBody))) {
    cases.push({ label: (m[1] || 'default').trim(), labelIndex: m.index, bodyStart: m.index + m[0].length });
  }
  for (let i = 0; i < cases.length; i += 1) {
    cases[i].body = switchBody.slice(cases[i].bodyStart, i + 1 < cases.length ? cases[i + 1].labelIndex : switchBody.length);
  }
  return cases;
}

/** Outcome of a case block: first return .applied/.retry/.drop, else "continue". */
function caseOutcome(block) {
  const m = /\breturn\s+\.(applied|retry|drop)\b/.exec(block);
  if (m) return m[1];
  if (/\bcontinue\b/.test(block)) return 'continue';
  return 'continue';
}

// ---------------------------------------------------------------------------
// File loading
// ---------------------------------------------------------------------------

function readOrNull(rel) {
  const p = path.join(REPO, rel);
  try { return fs.readFileSync(p, 'utf8'); } catch { return null; }
}

const FILES = {
  session: 'Sources/NexusAndroid/Session.swift',
  wiring: 'Sources/NexusAndroid/NexusAndroidApp.swift',
  callCenter: 'Sources/NexusAndroid/AndroidCallCenter.swift',
  chatView: 'Sources/NexusAndroid/ChatView.swift',
  profileView: 'Sources/NexusAndroid/ProfileView.swift',
  realtime: 'ios/Nexus/Core/Realtime.swift',
  mlsChat: 'ios/Nexus/Core/MLSChat.swift',
  ackTests: 'ios/Tests/RealtimeAckContractTests.swift',
};

const SRC = {};
const missing = [];
for (const [key, rel] of Object.entries(FILES)) {
  const text = readOrNull(rel);
  if (text === null) missing.push(rel);
  SRC[key] = text || '';
}
// Session/App/CallCenter + shared realtime are mandatory for production checks.
const MANDATORY = ['session', 'wiring', 'callCenter', 'realtime'];
const missingMandatory = MANDATORY.filter((k) => !SRC[k]);
if (missingMandatory.length) {
  console.error(`error: cannot read required files under ${REPO}: ${missingMandatory.map((k) => FILES[k]).join(', ')}`);
  process.exit(2);
}

// ---------------------------------------------------------------------------
// Fact extraction
// ---------------------------------------------------------------------------

function inspectCanStartCalls() {
  const f = {
    found: false,
    requiresAttached: false,
    requiresSignedIn: false,
    requiresBound: false,
    uiChatButtons: 0,
    uiProfileButtons: 0,
    readyFromService: false,
    evidence: '',
  };
  const prop = extractProp(SRC.callCenter, 'canStartCalls');
  if (prop) {
    f.found = true;
    f.requiresAttached = /\bisCallServiceReady\b/.test(prop.body);
    f.requiresSignedIn = /appSession\??\.phase\s*==\s*\.signedIn\b/.test(prop.body)
      || /\bphase\s*==\s*\.signedIn\b/.test(prop.body);
    f.requiresBound = /\bbound\b/.test(prop.body);
    f.evidence = prop.body.replace(/\s+/g, ' ').trim().slice(0, 220);
  }
  f.uiChatButtons = (SRC.chatView.match(/\.disabled\(\s*(?:!AndroidCallCenter\.shared\.canStartCalls|AndroidCallCenter\.shared\.canStartCalls\s*==\s*false)\s*\)/g) || []).length;
  f.uiProfileButtons = (SRC.profileView.match(/\.disabled\(\s*AndroidCallCenter\.shared\.canStartCalls\s*==\s*false\s*\)/g) || []).length;
  f.readyFromService = /isCallServiceReady\s*=\s*service\.isAttached\b/.test(SRC.callCenter);
  f.ok = f.found && f.requiresAttached && f.requiresSignedIn && f.requiresBound
    && f.uiChatButtons >= 2 && f.uiProfileButtons >= 1 && f.readyFromService;
  return f;
}

function inspectEstablish() {
  const f = {
    found: false,
    signInCallAwaited: false,
    signInBeforePhase: false,
    phaseAssigned: false,
    readyCallAfterPhase: false,
    readyCallName: null,
    wsStartsBeforePhase: false,
    wsStartsAfterPhase: false,
    wsStartsFromSignIn: false,
    sessionDidSignIn: {
      found: false,
      attachBeforeBind: false,
      stopsStaleRealtime: false,
      startsRealtime: false,
      drainsTeardown: false,
      guardsCryptoBridge: false,
      guardsAttached: false,
    },
    ready: {
      found: false,
      startsRealtime: false,
      guardsPhase: false,
      guardsAttached: false,
      guardsBoundSession: false,
      returnsBool: false,
      onFailureRollsBackAndThrows: false,
    },
    establishesDrain: false,
    epochChecksAfterWiring: false,
    commitChecksEpoch: false,
    evidence: [],
    ok: false,
  };
  const est = extractFunc(SRC.session, 'establish');
  const signIn = extractFunc(SRC.wiring, 'sessionDidSignIn');
  if (!est) { f.evidence.push('Session.establish not found'); return f; }
  f.found = true;

  // Every wiring function and which ones (transitively) start the WS.
  const wiringFuncs = new Map();
  for (const m of SRC.wiring.matchAll(/\bfunc\s+([A-Za-z_]\w*)\s*\(/g)) {
    if (wiringFuncs.has(m[1])) continue;
    const fn = extractFunc(SRC.wiring, m[1]);
    if (fn) wiringFuncs.set(m[1], fn);
  }
  const starters = new Set();
  for (const [name, fn] of wiringFuncs) if (/\bstartRealtime\s*\(/.test(fn.body)) starters.add(name);
  let changed = true;
  while (changed) {
    changed = false;
    for (const [name, fn] of wiringFuncs) {
      if (starters.has(name)) continue;
      for (const call of findCalls(fn.body, /AndroidCallAppWiring\.(\w+)\s*\(/)) {
        if (starters.has(call.groups[0])) { starters.add(name); changed = true; break; }
      }
    }
  }

  // Both fresh authentication and persisted sessions now delegate to activate.
  const resume = extractFunc(SRC.session, 'resumeSession');
  const activate = extractFunc(SRC.session, 'activate');
  const install = extractFunc(SRC.session, 'installTokens');
  const paths = [est, resume];
  if (!activate || !install || paths.some(fn => !fn ||
      !/try await installTokens\([\s\S]*?try await activate\(/.test(fn.body) ||
      /\bstartRealtime\(|AndroidCallAppWiring\./.test(fn.body)) ||
      /\bstartRealtime\(|AndroidCallAppWiring\./.test(install.body)) {
    f.evidence.push('Expected both auth paths to install credentials before shared activation');
    return f;
  }
  const bc = est.body + '\n' + activate.body;
  // 1) await AndroidCallAppWiring.sessionDidSignIn(self)
  const signInCalls = findCalls(bc, /AndroidCallAppWiring\.sessionDidSignIn\s*\(/);
  const signInAwait = /await\s+AndroidCallAppWiring\.sessionDidSignIn\s*\(/.test(bc);
  f.signInCallAwaited = signInCalls.length > 0 && signInAwait;
  // The UI and session must transition synchronously before realtime starts.
  const setter = extractFunc(SRC.session, 'setPhase');
  const commitsAndNotifies = setter &&
    /^\s*phase\s*=\s*next\s+phaseChanged\?\(next\)\s*$/.test(setter.body);
  const phaseMatch = commitsAndNotifies && /(?:self\.)?setPhase\(\.signedIn\)/.exec(bc);
  f.phaseAssigned = !!phaseMatch;
  // 3) wiring calls / direct startRealtime in establish
  const wiringCalls = findCalls(bc, /AndroidCallAppWiring\.(\w+)\s*\(/);
  const directStarts = findCalls(bc, /\bstartRealtime\s*\(/);
  const phaseIdx = phaseMatch ? phaseMatch.index : Infinity;
  const signInIdx = signInCalls.length ? signInCalls[0].index : Infinity;
  f.signInBeforePhase = f.signInCallAwaited && f.phaseAssigned && signInIdx < phaseIdx;

  const wsCalls = [];
  for (const c of wiringCalls) if (starters.has(c.groups[0])) wsCalls.push({ index: c.index, name: c.groups[0] });
  for (const c of directStarts) wsCalls.push({ index: c.index, name: 'startRealtime' });
  wsCalls.sort((a, b) => a.index - b.index);
  f.wsStartsBeforePhase = wsCalls.some((c) => c.index < phaseIdx);
  const afterPhase = wsCalls.filter((c) => c.index > phaseIdx);
  f.wsStartsAfterPhase = afterPhase.length > 0;
  if (afterPhase.length) {
    f.readyCallName = afterPhase[0].name;
    f.readyCallAfterPhase = true;
  }

  // 4) sessionDidSignIn: attach + bind only, no WS start
  if (signIn) {
    const b = signIn.body;
    f.sessionDidSignIn.found = true;
    const attachIdx = /NXCallService\.shared\.attach\s*\(/.exec(b);
    const bindIdx = /AndroidCallCenter\.shared\.bind\s*\(\s*to\s*:/.exec(b);
    f.sessionDidSignIn.attachBeforeBind = !!attachIdx && !!bindIdx && attachIdx.index < bindIdx.index;
    f.sessionDidSignIn.stopsStaleRealtime = /AndroidCallCenter\.shared\.stopRealtime\s*\(/.test(b);
    f.sessionDidSignIn.drainsTeardown = /AndroidCallTeardown\.shared\.drain\s*\(/.test(b);
    f.sessionDidSignIn.guardsCryptoBridge = /guard\s+.*callCryptoBridge/.test(b);
    f.sessionDidSignIn.guardsAttached = /guard\s+NXCallService\.shared\.isAttached/.test(b);
    const directStart = /\bstartRealtime\s*\(/.test(b);
    let indirectStart = false;
    for (const call of findCalls(b, /AndroidCallAppWiring\.(\w+)\s*\(/)) {
      if (call.groups[0] !== 'sessionDidSignIn' && starters.has(call.groups[0])) indirectStart = true;
    }
    f.sessionDidSignIn.startsRealtime = directStart || indirectStart;
    f.wsStartsFromSignIn = f.sessionDidSignIn.startsRealtime;
  }
  if (f.wsStartsBeforePhase && f.wsStartsFromSignIn) {
    // canonical description: WS starts from sessionDidSignIn, before phase.
  }

  // 5) sessionDidBecomeReady / chosen ready function
  const readyName = f.readyCallName;
  if (readyName && readyName !== 'startRealtime' && wiringFuncs.has(readyName)) {
    const r = wiringFuncs.get(readyName);
    const rb = r.body;
    f.ready.found = true;
    f.ready.returnsBool = /->\s*Bool\b/.test(r.header);
    const startIdx = (/\bstartRealtime\s*\(/.exec(rb) || { index: Infinity }).index;
    f.ready.startsRealtime = startIdx < Infinity;
    const phaseGuard = /(?:session\.phase\s*==\s*\.signedIn|\.phase\s*==\s*\.signedIn)/.exec(rb);
    f.ready.guardsPhase = !!phaseGuard && phaseGuard.index < startIdx;
    const attachedGuard = /NXCallService\.shared\.isAttached/.exec(rb);
    f.ready.guardsAttached = !!attachedGuard && attachedGuard.index < startIdx;
    const boundGuard = /AndroidCallCenter\.shared\.isBound\s*\(\s*to\s*:\s*session\s*\)/.exec(rb);
    f.ready.guardsBoundSession = !!boundGuard && boundGuard.index < startIdx;
    // Failure of the ready step must roll the half-signed-in session back and
    // throw, not leave a session with phase = .signedIn and no WS.
    const afterReadyCall = bc.slice(afterPhase[0].index);
    f.ready.onFailureRollsBackAndThrows = /rollbackUnfinishedSignIn|phase\s*=\s*\.signedOut/.test(afterReadyCall)
      && /throw\b/.test(afterReadyCall);
  } else if (readyName === 'startRealtime') {
    // Direct start after phase is acceptable for the order itself, but the
    // readiness guards belong in the ready function in this codebase.
    f.ready.found = false;
  }

  // 6) teardown drain before the very first network step; epoch checks
  f.establishesDrain = /await\s+AndroidCallTeardown\.shared\.drain\s*\(/.test(bc);
  const afterWiring = f.phaseAssigned ? bc.slice(phaseIdx) : '';
  // requireCurrentAttempt(attempt) must sit between the wiring call and the
  // phase commit (wiring is awaited above, so a signOut during it must win).
  const between = (signInIdx < phaseIdx) ? bc.slice(signInIdx, phaseIdx) : '';
  const beforePhaseCommitGuard = /try\s+requireCurrentAttempt\s*\(\s*attempt\s*\)/.test(between);
  f.epochChecksAfterWiring = beforePhaseCommitGuard;
  // The phase commit itself must check authEpoch.isCurrent(attempt).
  const commitWindow = bc.slice(Math.max(0, phaseIdx - 900), phaseIdx);
  f.commitChecksEpoch = /authEpoch\.isCurrent\s*\(\s*attempt\s*\)/.test(commitWindow);

  f.ok = f.found && f.signInCallAwaited && f.signInBeforePhase && f.phaseAssigned
    && f.readyCallAfterPhase && !f.wsStartsBeforePhase
    && f.ready.found && f.ready.startsRealtime && f.ready.guardsPhase
    && f.ready.guardsAttached && f.ready.guardsBoundSession && f.ready.returnsBool
    && f.sessionDidSignIn.found && f.sessionDidSignIn.attachBeforeBind
    && !f.sessionDidSignIn.startsRealtime
    && f.sessionDidSignIn.guardsCryptoBridge && f.sessionDidSignIn.guardsAttached
    && f.sessionDidSignIn.drainsTeardown;
  return f;
}

function inspectApplyRealtime() {
  const f = {
    found: false,
    noSessionDrop: false,
    signedOutDrop: false,
    transitionalRetry: false,
    transitionalDrop: false,
    readinessRetry: false,
    generationRetry: false,
    recoverGuarded: false,
    appNilClosureRetry: false,
    recoverNilClosure: false,
    staleGenerationRetry: false,
    evidence: [],
  };
  const fn = extractFunc(SRC.callCenter, 'applyRealtime');
  if (!fn) { f.evidence.push('AndroidCallCenter.applyRealtime not found'); return f; }
  f.found = true;
  const body = fn.body;
  // Guards before the first event dispatch.
  const marker = /if\s+event\.type\b|if\s+let\s+\w+\s*=\s*event\.(?:payload|call|receipt)\b|switch\s+event\./.exec(body);
  const prefix = body.slice(0, marker ? marker.index : Math.min(body.length, 2600));
  const guards = controlStatements(prefix, fn.maskedBody.slice(0, prefix.length));

  // no-session guard: `guard let appSession else { return .drop }`
  for (const g of guards) {
    if (/\bappSession\b/.test(g.cond) && /\breturn\s+\.drop\b/.test(g.body)) f.noSessionDrop = true;
    if (/\bphase\b/.test(g.cond) && /==\s*\.signedIn\b/.test(g.cond)) {
      if (/\breturn\s+\.retry\b/.test(g.body)) f.transitionalRetry = true;
      if (/\breturn\s+\.drop\b/.test(g.body)) f.transitionalDrop = true;
    }
    if (/isRealtimeReady\b/.test(g.cond)) {
      if (/\breturn\s+\.retry\b/.test(g.body)) f.readinessRetry = true;
    }
    if (/generation\s*==\s*realtimeGeneration\b|realtimeGeneration\s*==\s*generation\b/.test(g.cond)) {
      if (/\breturn\s+\.retry\b/.test(g.body)) f.generationRetry = true;
    }
  }

  // lifecycle contract: `switch appSession.phase { case .signedOut: .drop; case .launching: .retry; case .signedIn: continue }`
  const sw = /switch\s+appSession\.phase\s*\{/.exec(prefix);
  if (sw) {
    const brace = prefix.indexOf('{', sw.index);
    const close = matchBrace(fn.maskedBody.slice(0, prefix.length), brace);
    if (brace >= 0 && close > brace) {
      const bodyOfSwitch = prefix.slice(brace + 1, close);
      for (const c of switchCases(bodyOfSwitch)) {
        const outcome = caseOutcome(c.body);
        if (/^\.signedOut$/.test(c.label)) {
          if (outcome === 'drop') f.signedOutDrop = true;
        } else if (/^\.launching$/.test(c.label)) {
          if (outcome === 'retry') f.transitionalRetry = true;
          if (outcome === 'drop') f.transitionalDrop = true;
        }
      }
    }
  }

  // recoverRealtimeEvent must not run recovery (or ACK) for a stale/unready session.
  const recover = extractFunc(SRC.callCenter, 'recoverRealtimeEvent');
  if (recover) {
    const rb = recover.body;
    f.recoverGuarded = /generation\s*==\s*realtimeGeneration\b/.test(rb)
      && /isRealtimeReady\b/.test(rb)
      && /phase\s*==\s*\.signedIn\b/.test(rb)
      && /\breturn\s+false\b/.test(rb);
  }

  // startRealtime closures: torn-down self must yield .retry (never .drop/ACK).
  const start = extractFunc(SRC.callCenter, 'startRealtime');
  if (start) {
    const sb = start.body;
    const applyClosure = /apply\s*:\s*\{\s*\[weak self\][\s\S]{0,260}?\}/.exec(sb);
    if (applyClosure) f.appNilClosureRetry = /\breturn\s+\.retry\b/.test(applyClosure[0]);
    const recoverClosure = /recover\s*:\s*\{\s*\[weak self\][\s\S]{0,260}?\}/.exec(sb);
    if (recoverClosure) f.recoverNilClosure = /\breturn\s+false\b/.test(recoverClosure[0]);
  }

  f.staleGenerationRetry = f.generationRetry;
  f.transitionalPolicy = f.transitionalRetry ? 'retry' : (f.transitionalDrop ? 'drop' : 'unknown');
  f.evidence.push(`guards before dispatch: ${guards.map((g) => `${g.keyword}(${g.cond.replace(/\s+/g, ' ').slice(0, 70)}) -> ${caseOutcome(g.body)}`).join(' | ') || 'none'}`);
  f.ok = f.found && f.noSessionDrop && f.signedOutDrop && f.transitionalRetry
    && !f.transitionalDrop && f.readinessRetry && f.generationRetry
    && f.recoverGuarded && (f.appNilClosureRetry || !start);
  return f;
}

function inspectSignOut() {
  const f = {
    found: false,
    isMainActor: false,
    syncStop: false,
    syncStopVia: null,
    syncUnbind: false,
    stopBeforeDetach: false,
    detachFound: false,
    teardownRegisteredSync: false,
    registerOutsideTask: false,
    epochInvalidated: false,
    callTeardownHelperMainActor: false,
    evidence: [],
    ok: false,
  };
  const so = extractFunc(SRC.session, 'signOut');
  if (!so) { f.evidence.push('Session.signOut not found'); return f; }
  f.found = true;
  const prelude = SRC.session.slice(Math.max(0, so.fullStart - 120), so.fullStart);
  f.isMainActor = /@MainActor\b[^]{0,80}$/.test(prelude);
  f.epochInvalidated = /authEpoch\.invalidate\s*\(/.test(so.body);

  // Helpers invoked synchronously from signOut.
  const wiringFuncs = [];
  for (const call of findCalls(so.body, /AndroidCallAppWiring\.(\w+)\s*\(/)) {
    const fn = extractFunc(SRC.wiring, call.groups[0]);
    if (fn) wiringFuncs.push({ name: call.groups[0], fn, callIndex: call.index });
  }
  const syncSignOut = stripDeferred(so.body, so.maskedBody);
  const syncHelpers = [];
  for (const w of wiringFuncs) {
    // A helper only runs synchronously if its call survives in signOut's sync part.
    const syncCall = new RegExp(`AndroidCallAppWiring\\.${escapeRe(w.name)}\\s*\\(`).test(syncSignOut);
    if (!syncCall) continue;
    const sync = stripDeferred(w.fn.body, w.fn.maskedBody);
    syncHelpers.push({ name: w.name, fn: w.fn, callIndex: w.callIndex, sync });
  }

  const stopRe = /\b(?:stopRealtime|unbind)\s*\(/;
  const unbindRe = /\bunbind\s*\(/;
  const registerRe = /AndroidCallTeardown\.shared\.register\s*\(/;
  const detachRe = /NXCallService\.shared\.detach\s*\(/;

  // Locate the first synchronous stop (signOut itself first, then helpers).
  if (stopRe.test(syncSignOut)) {
    f.syncStop = true;
    f.syncStopVia = 'Session.signOut';
    f.syncUnbind = unbindRe.test(syncSignOut);
  }
  for (const h of syncHelpers) {
    if (!f.syncStop && stopRe.test(h.sync)) {
      f.syncStop = true;
      f.syncStopVia = h.name;
    }
    if (unbindRe.test(h.sync)) f.syncUnbind = true;
    if (registerRe.test(h.sync)) {
      f.teardownRegisteredSync = true;
      f.registerOutsideTask = true;
    }
  }
  if (registerRe.test(syncSignOut)) {
    f.teardownRegisteredSync = true;
    f.registerOutsideTask = true;
  }

  // Detach location and ordering relative to the synchronous stop.
  let detachInSignOut = detachRe.exec(so.body);
  let detachInHelper = null;
  for (const h of syncHelpers) {
    const m = detachRe.exec(h.fn.body);
    if (m && !detachInHelper) detachInHelper = { ...h, index: m.index };
  }
  f.detachFound = !!detachInSignOut || !!detachInHelper;

  let orderOk = false;
  if (f.syncStop && f.detachFound) {
    const stopInSignOut = stopRe.exec(syncSignOut);
    const stopInHelper = syncHelpers.find((h) => stopRe.test(h.sync));
    if (stopInSignOut) {
      if (detachInSignOut && detachInSignOut.index > stopInSignOut.index) orderOk = true;
      if (detachInHelper) {
        // stop must execute before the helper that (later) awaits detach is called
        const helperCall = findCalls(so.body, new RegExp(`AndroidCallAppWiring\\.${escapeRe(detachInHelper.name)}\\s*\\(`));
        orderOk = orderOk || (helperCall.length > 0 && helperCall[0].index > stopInSignOut.index);
      }
    } else if (stopInHelper) {
      const stopIdx = stopRe.exec(stopInHelper.fn.body).index;
      if (detachInHelper && detachInHelper.name === stopInHelper.name) {
        orderOk = stopIdx < detachInHelper.index;
      }
      if (detachInSignOut) {
        orderOk = orderOk || stopInHelper.callIndex < detachInSignOut.index;
      }
      if (detachInHelper && detachInHelper.name !== stopInHelper.name) {
        // stop helper is called before the detach helper in signOut?
        const detachHelperCall = findCalls(so.body, new RegExp(`AndroidCallAppWiring\\.${escapeRe(detachInHelper.name)}\\s*\\(`));
        orderOk = orderOk || (detachHelperCall.length > 0 && stopInHelper.callIndex < detachHelperCall[0].index);
      }
    }
  }
  f.stopBeforeDetach = orderOk;

  for (const h of syncHelpers) {
    if (/@MainActor\b/.test(SRC.wiring.slice(Math.max(0, h.fn.fullStart - 80), h.fn.fullStart))) {
      f.callTeardownHelperMainActor = true;
    }
  }

  // Helpers that are async via Task must not be the only place WS is stopped:
  // stripDeferred already proved stopRealtime is outside every Task block.
  if (!f.syncStop) {
    const deferredStops = [];
    for (const w of wiringFuncs) if (stopRe.test(w.fn.body)) deferredStops.push(w.name);
    if (deferredStops.length) {
      f.evidence.push(`WS stop for ${deferredStops.join(', ')} only exists inside a deferred Task (not synchronous)`);
    }
  }

  f.evidence.push(`signOut @MainActor=${f.isMainActor}; sync stop via=${f.syncStopVia || 'none'}; sync unbind=${f.syncUnbind}; detach found=${f.detachFound}; register sync=${f.teardownRegisteredSync}; stop-before-detach=${f.stopBeforeDetach}`);
  f.ok = f.found && f.isMainActor && f.syncStop && f.syncUnbind && f.stopBeforeDetach
    && f.detachFound && f.teardownRegisteredSync && f.registerOutsideTask && f.epochInvalidated;
  return f;
}

function inspectRealtimeAck() {
  const f = {
    found: false,
    retryNoAck: false,
    retryNoAdvance: false,
    retryRecoversThenReapplies: false,
    retryBudgetBounded: false,
    appliedAckOnce: false,
    appliedAckAfterApply: false,
    dropAckOnce: false,
    duplicateAcksWithoutApply: false,
    readyNoAdvance: false,
    reconnectFromLastSeq: false,
    stopStopsTransport: false,
    startIsIdempotent: false,
    loopAbortsOnStop: false,
    trackerMaxAttempts: 4,
    evidence: [],
  };
  const fn = extractFunc(SRC.realtime, 'applyEvent');
  if (!fn) { f.evidence.push('RealtimeClient.applyEvent not found'); return f; }
  f.found = true;
  const b = fn.body;
  const idx = {
    applied: (/\bcase\s+\.applied\s*:/.exec(b) || { index: -1 }).index,
    drop: (/\bcase\s+\.drop\s*:/.exec(b) || { index: -1 }).index,
    retry: (/\bcase\s+\.retry\s*:/.exec(b) || { index: -1 }).index,
    dropAfter: (/\bcase\s+\.dropAfterRecovery\s*:/.exec(b) || { index: -1 }).index,
    applyHandler: (/\bapplyHandler\s*\(\s*event\s*\)/.exec(b) || { index: -1 }).index,
  };
  if (idx.applied < 0 || idx.drop < 0 || idx.retry < 0 || idx.dropAfter < 0) {
    f.evidence.push('could not locate switch cases in applyEvent');
    return f;
  }
  const appliedBlock = b.slice(idx.applied, idx.drop);
  const dropBlock = b.slice(idx.drop, idx.retry);
  const retryPrefix = b.slice(idx.retry, idx.dropAfter);
  const retryBudget = b.slice(idx.dropAfter);

  const sendAck = (s) => (s.match(/\bsendAck\s*\(/g) || []).length;

  // .applied: apply -> registerSuccess -> lastSeq = max -> ACK exactly once
  f.appliedAckOnce = sendAck(appliedBlock) === 1
    && /ackTracker\.registerSuccess\s*\(\s*seq:\s*event\.seq\s*\)/.test(appliedBlock)
    && /lastSeq\s*=\s*max\s*\(\s*lastSeq\s*,\s*event\.seq\s*\)/.test(appliedBlock);
  const ackIdx = appliedBlock.search(/\bsendAck\s*\(/);
  const seqIdx = appliedBlock.search(/lastSeq\s*=\s*max\s*\(/);
  f.appliedAckAfterApply = idx.applyHandler >= 0 && idx.applyHandler < idx.applied && seqIdx >= 0 && ackIdx > seqIdx;

  // .drop: ACK + advance (intentional not-applicable)
  f.dropAckOnce = sendAck(dropBlock) === 1
    && /lastSeq\s*=\s*max\s*\(\s*lastSeq\s*,\s*event\.seq\s*\)/.test(dropBlock);

  // .retry (until the bounded-drop branch): no sendAck, no lastSeq movement.
  f.retryNoAck = sendAck(retryPrefix) === 0;
  f.retryNoAdvance = !/lastSeq\s*=/.test(retryPrefix);
  f.retryRecoversThenReapplies = /if\s+recovered\s*\{[\s\S]{0,600}?continue\b/.test(retryPrefix)
    && /return\s+\.reconnectWithoutAck\b/.test(retryPrefix)
    && !/ackTracker\.registerSuccess\s*\(/.test(retryPrefix);
  // after the attempt budget: recovery + ACK so a poison event cannot stall the stream
  f.retryBudgetBounded = sendAck(retryBudget) === 1
    && /lastSeq\s*=\s*max\s*\(\s*lastSeq\s*,\s*event\.seq\s*\)/.test(retryBudget)
    && /ackTracker\.registerSuccess\s*\(\s*seq:\s*event\.seq\s*\)/.test(retryBudget)
    && /ackTracker\.maxAttempts/.test(retryBudget);

  // duplicate (seq <= lastSeq): re-ACK, never re-apply, never move lastSeq.
  const dupGuard = controlStatements(b, fn.maskedBody).find((g) => /isDuplicate\s*\(/.test(g.cond));
  if (dupGuard) {
    f.duplicateAcksWithoutApply = /sendAck\s*\(/.test(dupGuard.body)
      && !/applyHandler/.test(dupGuard.body)
      && !/registerSuccess/.test(dupGuard.body)
      && !/lastSeq\s*=/.test(dupGuard.body);
  }

  // ready frame is not an implicit ACK watermark.
  const readyBlock = /case\s+"ready"\s*:([\s\S]*?)(?=\b(?:case|default)\b)/.exec(b);
  f.readyNoAdvance = !readyBlock || (!/lastSeq\s*=/.test(readyBlock[1]) && !/sendAck\s*\(/.test(readyBlock[1]));

  // reconnect resumes from the ACKed lastSeq, not from 0/head.
  f.reconnectFromLastSeq = /webSocketURL\s*\(\s*ticket:\s*ticket\s*,\s*sinceSeq:\s*lastSeq\s*\)/.test(SRC.realtime);

  // stop() cancels transport synchronously; start() is single-client.
  const stop = extractFunc(SRC.realtime, 'stop');
  if (stop) {
    f.stopStopsTransport = /stopped\s*=\s*true/.test(stop.body)
      && /runner\?\.cancel\s*\(\)/.test(stop.body)
      && /socket\?\.cancel\s*\(/.test(stop.body)
      && /socket\s*=\s*nil/.test(stop.body)
      && !/\bawait\b/.test(stop.body);
  }
  const starts = extractFuncs(SRC.realtime, 'start');
  f.startIsIdempotent = starts.some((s) => /guard\s+runner\s*==\s*nil\s+else\s*\{\s*return\s*\}/.test(s.body));
  f.loopAbortsOnStop = /while\s+!stopped\s*,\s*!Task\.isCancelled/.test(b) && idx.applyHandler >= 0;

  const ma = /init\s*\(\s*maxAttempts:\s*Int\s*=\s*(\d+)\s*\)/.exec(SRC.realtime);
  f.trackerMaxAttempts = ma ? Number(ma[1]) : 4;

  f.evidence.push(`retry: ack=${sendAck(retryPrefix)} lastSeqMove=${/lastSeq\s*=/.test(retryPrefix)}; applied: ack=${sendAck(appliedBlock)}; drop: ack=${sendAck(dropBlock)}; duplicateSafe=${f.duplicateAcksWithoutApply}`);
  f.ok = f.found && f.retryNoAck && f.retryNoAdvance && f.retryRecoversThenReapplies
    && f.retryBudgetBounded && f.appliedAckOnce && f.appliedAckAfterApply && f.dropAckOnce
    && f.duplicateAcksWithoutApply && f.readyNoAdvance && f.reconnectFromLastSeq
    && f.stopStopsTransport && f.startIsIdempotent && f.loopAbortsOnStop;
  return f;
}

function inspectCallCenterMechanism() {
  const f = {
    bound: false,
    unbindClearsSession: false,
    unbindStopsRealtime: false,
    stopRealtimeClears: false,
    generationBumpedInStop: false,
    startIdempotent: false,
    startRequiresReady: false,
    startBumpsGeneration: false,
    startCount: false,
    oneClientConstruction: false,
    oneStartCallSite: false,
    generationCaptured: false,
    applyNilSelfRetry: false,
    recoverNilSelf: false,
    stopIsSync: false,
    evidence: [],
    ok: false,
  };
  const bind = extractFunc(SRC.callCenter, 'bind');
  if (bind) {
    // Either `if bound, appSession !== session { unbind() }` or
    // `if let previous = appSession, previous !== session { unbind() }`:
    // binding a DIFFERENT session must first tear the old one down.
    const staleBinding =
      (/if\s+let\s+\w+\s*=\s*appSession\s*,\s*\w+\s*!==\s*session\b/.test(bind.body)
        || /if\s+bound\s*,\s*(?:let\s+\w+\s*=\s*)?appSession\s*!==\s*session\b/.test(bind.body))
      && /unbind\s*\(\s*\)/.test(bind.body);
    f.bound = /appSession\s*=\s*session/.test(bind.body)
      && staleBinding;
  }
  const unbind = extractFunc(SRC.callCenter, 'unbind');
  if (unbind) {
    f.unbindClearsSession = /appSession\s*=\s*nil/.test(unbind.body);
    f.unbindStopsRealtime = /stopRealtime\s*\(\s*\)/.test(unbind.body);
  }
  const stop = extractFunc(SRC.callCenter, 'stopRealtime');
  if (stop) {
    f.stopRealtimeClears = /realtime\s*=\s*nil/.test(stop.body) && /\.stop\s*\(\s*\)/.test(stop.body);
    f.generationBumpedInStop = /realtimeGeneration\s*&?\+=\s*1/.test(stop.body);
    f.stopIsSync = !/\bawait\b/.test(stop.body);
  }
  const start = extractFunc(SRC.callCenter, 'startRealtime');
  if (start) {
    const b = start.body;
    f.startIdempotent = /if\s+realtime\s*!=\s*nil\s*\{[\s\S]{0,300}?return\s+true/.test(b)
      || /guard\s+realtime\s*==\s*nil\s+else\s*\{[^}]*\breturn(?:\s+true)?\b/.test(b);
    f.startRequiresReady = /guard\s+isRealtimeReady\s+else\b/.test(b) || /if\s+!isRealtimeReady\b/.test(b);
    f.startBumpsGeneration = /realtimeGeneration\s*&?\+=\s*1/.test(b);
    f.startCount = /realtimeStartCount\s*(\+=|&?\+=\s*1)/.test(b);
    f.generationCaptured = /let\s+generation\s*=\s*realtimeGeneration\b/.test(b)
      && (b.match(/\bgeneration\b/g) || []).length >= 3;
    const applyClosure = /apply\s*:\s*\{\s*\[weak self\][\s\S]{0,300}?\}/.exec(b);
    if (applyClosure) f.applyNilSelfRetry = /\breturn\s+\.retry\b/.test(applyClosure[0]);
    const recoverClosure = /recover\s*:\s*\{\s*\[weak self\][\s\S]{0,300}?\}/.exec(b);
    if (recoverClosure) f.recoverNilSelf = /\breturn\s+false\b/.test(recoverClosure[0]);
  }
  const codeAll = [SRC.session, SRC.wiring, SRC.callCenter].map((s) => lexSwift(s).noComments).join('\n');
  f.oneClientConstruction = (codeAll.match(/\bRealtimeClient\s*\(/g) || []).length === 1;
  // Count `startRealtime(` in comment-free code: one declaration + one call site.
  const startMentions = [...codeAll.matchAll(/\bstartRealtime\s*\(/g)];
  const startCallSites = startMentions.filter((m) => !/func\s+$/.test(codeAll.slice(Math.max(0, m.index - 8), m.index))).length;
  f.oneStartCallSite = startCallSites === 1;
  f.evidence.push(`one RealtimeClient=${f.oneClientConstruction}; startRealtime call sites=${startCallSites}; idempotent=${f.startIdempotent}; generation stop/start=${f.generationBumpedInStop}/${f.startBumpsGeneration}; oneStart=${f.startCount}`);
  f.ok = f.bound && f.unbindClearsSession && f.unbindStopsRealtime && f.stopRealtimeClears
    && f.generationBumpedInStop && f.startIdempotent && f.startRequiresReady
    && f.startBumpsGeneration && f.startCount && f.oneClientConstruction && f.oneStartCallSite
    && f.generationCaptured && f.applyNilSelfRetry && f.recoverNilSelf && f.stopIsSync;
  return f;
}

function inspectIngest() {
  const f = {
    found: false,
    requiresSignedIn: false,
    dedupeBeforeDecode: false,
    dedupeReturnsApplied: false,
    decodeUsed: false,
    unresolvedRetry: false,
    handledPersisted: false,
    routeMLSRetries: false,
    callsRouted: false,
    nxekRoutedBeforeChat: false,
    nxekNeverInHistory: false,
    nxekHandlerSeam: false,
    evidence: [],
    ok: false,
  };
  const ingest = extractFunc(SRC.session, 'ingestLiveMessage');
  if (ingest) {
    f.found = true;
    const b = ingest.body;
    f.requiresSignedIn = /guard\s+phase\s*==\s*\.signedIn\s*,\s*let\s+chatCore\s*=\s*chat\s+else\s*\{\s*return\s+\.notApplicable\s*\}/.test(b);
    const dedupe = /if\s+handledEnvelopeIDs\[chatId\]\?\.contains\(item\.id\)\s*==\s*true\s*\{/.exec(b);
    const decodeIdx = b.indexOf('decodeWithReport');
    f.dedupeBeforeDecode = !!dedupe && decodeIdx > dedupe.index;
    if (dedupe) {
      const brace = b.indexOf('{', dedupe.index);
      const close = matchBrace(ingest.maskedBody, brace);
      const block = close > brace ? b.slice(brace, close) : '';
      f.dedupeReturnsApplied = /\breturn\s+\.applied\b/.test(block);
    }
    f.decodeUsed = /chatCore\.decodeWithReport\s*\(/.test(b);
    f.unresolvedRetry = /if\s+unresolved\s*\{[\s\S]{0,700}?return\s+\.retry\b/.test(b);
  }
  // History cache carries handled envelope IDs across app restarts.
  f.handledPersisted = /handledEnvelopeIDs\s*=\s*snapshot\.handled/.test(SRC.session)
    && /historyCache\?\.save\(decodedHistory,\s*handled:\s*handledEnvelopeIDs\)/.test(SRC.session)
    && /handledEnvelopeIDs\s*=\s*snapshot\.handled/.test(SRC.session);

  // Android immediate MLS routing (mls_commit / mls_application / NXEK)
  const applyFn = extractFunc(SRC.callCenter, 'applyRealtime');
  if (applyFn) {
    const b = applyFn.body;
    f.callsRouted = /event\.type\.hasPrefix\s*\(\s*"call\."\s*\)/.test(b) && /handleRealtimeEvent\s*\(/.test(b);
    f.routeMLSRetries = /routeLiveMLSPayload\s*\(/.test(b)
      && /payload\.type\s*==\s*"mls_application"\s*\|\|\s*payload\.type\s*==\s*"mls_commit"/.test(b);
  }
  const route = extractFunc(SRC.callCenter, 'routeLiveMLSPayload');
  if (route) {
    const b = route.body;
    f.routeMLSRetries = f.routeMLSRetries
      && /ingestLiveMessage\s*\(/.test(b)
      && /reloadChats\s*\(/.test(b)
      && /case\s+\.retry\s*:/.test(b)
      && /case\s+\.notApplicable\s*:/.test(b)
      && (b.match(/return\s+\.retry\b/g) || []).length >= 2;
  }
  // MLSChat NXEK classification before chat JSON/UTF-8
  const mls = SRC.mlsChat || '';
  const routeIdx = mls.indexOf('static func routeDecryptedApplicationPlaintext');
  if (routeIdx >= 0) {
    const fnStart = routeIdx;
    const brace = mls.indexOf('{', routeIdx);
    const maskedMls = lexSwift(mls).masked;
    const close = matchBrace(maskedMls, brace);
    const body = close > brace ? mls.slice(brace + 1, close) : '';
    f.nxekRoutedBeforeChat = /CryptoBridge\.isCallKeyEnvelope\s*\(/.test(body)
      && /deliverCallKeyEnvelope\s*\(/.test(body)
      && /return\s+true\b/.test(body);
    f.nxekNeverInHistory = /looksLikeCallKeyControl\s*\(plaintext\)/.test(body)
      && /return\s+false\b/.test(body)
      && /return\s+true\b/.test(body);
  }
  f.nxekHandlerSeam = /static\s+var\s+callKeyEnvelopeHandler\b/.test(mls);
  f.ok = f.found && f.requiresSignedIn && f.dedupeBeforeDecode && f.dedupeReturnsApplied
    && f.decodeUsed && f.unresolvedRetry && f.handledPersisted && f.routeMLSRetries
    && f.callsRouted && f.nxekRoutedBeforeChat && f.nxekNeverInHistory && f.nxekHandlerSeam;
  return f;
}

function inspectIosTests() {
  const f = {
    found: false,
    tests: {},
    usesTrackerSeam: false,
    usesMlsSeam: false,
    usesDriverSeam: false,
    evidence: [],
    ok: false,
  };
  if (!SRC.ackTests) { f.evidence.push(`${FILES.ackTests} not found`); return f; }
  f.found = true;
  const b = SRC.ackTests;
  const required = [
    'testRetryResultNeverAcknowledgesOrAdvancesLastSeq',
    'testRetryThenSuccessfulApplyAcknowledgesExactlyOnce',
    'testDuplicateReplayAfterAckIsNotReapplied',
    'testMLSApplicationKeyNotConsumedOnRetryAndNeverUsedTwice',
    'testRetryBudgetIsBoundedAndEventuallyAcknowledges',
  ];
  for (const name of required) {
    f.tests[name] = new RegExp(`func\\s+${name}\\s*\\(`).test(b);
  }
  f.usesTrackerSeam = /RealtimeAckTracker\b/.test(b);
  f.usesMlsSeam = /CryptoBridge\.inMemoryForTests\s*\(/.test(b) && /decodeWithReport\s*\(/.test(b);
  f.usesDriverSeam = /RealtimeAckContractDriver\b/.test(b);
  f.evidence.push(`tests present: ${Object.entries(f.tests).map(([k, v]) => `${k}=${v}`).join(', ')}`);
  f.ok = f.found && Object.values(f.tests).every(Boolean) && f.usesTrackerSeam && f.usesMlsSeam && f.usesDriverSeam;
  return f;
}

// ---------------------------------------------------------------------------
// Layer 2: deterministic policy model (inputs = parsed source facts)
// ---------------------------------------------------------------------------

class TrackerModel {
  constructor(maxAttempts) {
    this.maxAttempts = Math.max(1, maxAttempts);
    this.attempts = new Map();
  }
  isDuplicate(seq, lastAcknowledged) { return seq <= lastAcknowledged; }
  registerFailure(seq) {
    const count = (this.attempts.get(seq) || 0) + 1;
    this.attempts.set(seq, Math.min(count, this.maxAttempts));
    return count < this.maxAttempts ? 'retryAfterRecovery' : 'dropAfterRecovery';
  }
  registerSuccess(seq) { this.attempts.delete(seq); }
}

/**
 * Mirrors the verified RealtimeClient.applyEvent decision table and the
 * Android session/generation gates. Every policy input comes from the facts
 * parsed out of the real Swift sources, so a source regression changes the
 * simulation outcome.
 */
class StreamModel {
  constructor(f) {
    this.f = f;
    this.maxAttempts = f.realtime.trackerMaxAttempts || 4;
    this.tracker = new TrackerModel(this.maxAttempts);
    this.lastSeq = 0;
    this.serverAcked = 0;       // server's per-device ACK cursor
    this.acks = [];
    this.applied = [];
    this.lost = [];
    this.applyCalls = [];
    this.keyUses = new Map();   // message id -> failed/ok key consumption count
    this.handled = new Set();   // persisted handled envelope ids
    this.phase = 'signedOut';
    this.bound = false;
    this.ready = false;
    this.stopped = true;
    this.generation = 0;
    this.clientGeneration = 0;
    this.clients = 0;
    this.activeClients = 0;
  }

  // applyRealtime reflection (transitional / stale transport handled by caller)
  // returns 'applied' | 'retry' | 'drop'
  applyGate(sessionState) {
    const a = this.f.apply;
    if (sessionState === 'none') return a.noSessionDrop ? 'drop' : (a.signedOutDrop ? 'drop' : 'retry');
    if (sessionState === 'signedOut') {
      if (a.signedOutDrop) return 'drop';
      return a.transitionalRetry ? 'retry' : 'drop';
    }
    if (sessionState === 'transitional') {
      if (a.transitionalRetry) return 'retry';
      if (a.transitionalDrop) return 'drop';
      return 'drop';
    }
    if (sessionState === 'staleGeneration') {
      return a.generationRetry ? 'retry' : 'drop';
    }
    if (sessionState === 'notReady') {
      return a.readinessRetry ? 'retry' : 'drop';
    }
    return null; // signedIn + ready + current generation: proceed to event application
  }

  startLogin({ startWsBeforePhase = false } = {}) {
    this.phase = 'launching';
    this.bound = true;
    if (startWsBeforePhase) {
      // Baseline order: sessionDidSignIn -> startRealtime while phase != signedIn.
      this.startClient();
    }
  }

  startClient() {
    this.clients += 1;
    this.activeClients = 1;
    this.generation += 1;
    this.clientGeneration = this.generation;
    this.stopped = false;
  }

  finishLogin() {
    this.phase = 'signedIn';
    this.ready = true;
    if (this.stopped) this.startClient();
  }

  signOut(syncStop, syncUnbind, registerTeardown) {
    // If stop is asynchronous (baseline), the dying client keeps processing
    // events until the teardown Task runs; the model delivers one such event.
    if (syncStop) {
      this.stopped = true;
      this.activeClients = 0;
      this.generation += 1;
    }
    this.phase = 'signedOut';
    if (syncUnbind) this.bound = false;
    this.teardownPending = { syncStop, syncUnbind, registerTeardown };
  }

  deliver(event, sessionState) {
    // event: {seq, id, kind, keyed: boolean}
    if (this.stopped) return { outcome: 'not-delivered', acked: false };
    if (this.activeClients !== 1) return { outcome: 'not-delivered', acked: false };
    const seq = event.seq;
    // duplicate check (RealtimeClient) happens before applyHandler
    if (this.f.realtime.duplicateAcksWithoutApply && this.f.realtime.readyNoAdvance
      && this.tracker.isDuplicate(seq, this.lastSeq)) {
      this.acks.push(seq);
      this.serverAcked = Math.max(this.serverAcked, seq);
      return { outcome: 'duplicate-acked', acked: true };
    }
    let gate = sessionState;
    if (!gate) {
      if (this.clientGeneration !== this.generation) gate = 'staleGeneration';
      else if (!this.bound) gate = 'none';
      else if (this.phase === 'signedOut') gate = 'signedOut';
      else if (this.phase !== 'signedIn') gate = 'transitional';
      else if (!this.ready) gate = 'notReady';
    }
    const gated = this.applyGate(gate);
    if (gated) return this.ackOutcome(seq, gated, event, gate);
    return this.applyOutcome(seq, event);
  }

  applyOutcome(seq, event) {
    this.applyCalls.push({ seq, id: event.id });
    // Android ingestLiveMessage: phase == .signedIn then handled-dedupe before decode.
    if (this.f.ingest.requiresSignedIn && this.phase !== 'signedIn') {
      return this.ackOutcome(seq, 'drop', event, 'notSignedInIngest');
    }
    if (this.f.ingest.dedupeBeforeDecode && this.f.ingest.dedupeReturnsApplied && this.handled.has(event.id)) {
      // redelivery after restart/reconnect: success without consuming a key again
      return this.ackOutcome(seq, 'applied', event, 'dedupe');
    }
    // simulate a transient MLS failure once when asked (L5) via event.failFirst
    if (event.failFirst && !event.failedOnce) {
      event.failedOnce = true;
      return this.ackOutcome(seq, 'retry', event, 'mlsUnresolved');
    }
    if (event.keyed) {
      this.keyUses.set(event.id, (this.keyUses.get(event.id) || 0) + 1);
    }
    this.handled.add(event.id);
    return this.ackOutcome(seq, 'applied', event, 'applied');
  }

  ackOutcome(seq, result, event, reason) {
    const r = this.f.realtime;
    if (result === 'applied') {
      if (r.appliedAckOnce) {
        if (r.appliedAckAfterApply) {
          this.tracker.registerSuccess(seq);
          this.lastSeq = Math.max(this.lastSeq, seq);
          this.acks.push(seq);
          this.serverAcked = Math.max(this.serverAcked, seq);
        }
        this.applied.push({ seq, id: event.id, reason });
        return { outcome: 'applied', acked: true };
      }
      return { outcome: 'applied-no-ack(bug)', acked: false };
    }
    if (result === 'drop') {
      if (r.dropAckOnce) {
        this.tracker.registerSuccess(seq);
        this.lastSeq = Math.max(this.lastSeq, seq);
        this.acks.push(seq);
        this.serverAcked = Math.max(this.serverAcked, seq);
        this.lost.push({ seq, id: event.id, reason });
        return { outcome: 'dropped', acked: true };
      }
      return { outcome: 'dropped-no-ack(bug)', acked: false };
    }
    // retry: register failure; no ACK / no lastSeq movement until budget exhausted
    const decision = this.tracker.registerFailure(seq);
    if (decision === 'retryAfterRecovery' && r.retryNoAck && r.retryNoAdvance) {
      return { outcome: 'retry-no-ack', acked: false };
    }
    if (decision === 'dropAfterRecovery' && r.retryBudgetBounded) {
      this.tracker.registerSuccess(seq);
      this.lastSeq = Math.max(this.lastSeq, seq);
      this.acks.push(seq);
      this.serverAcked = Math.max(this.serverAcked, seq);
      this.lost.push({ seq, id: event.id, reason: 'retry-budget' });
      return { outcome: 'dropped-after-budget', acked: true };
    }
    // client that ACKs retry (or drops without budget) is the regression
    this.acks.push(seq);
    this.serverAcked = Math.max(this.serverAcked, seq);
    this.lost.push({ seq, id: event.id, reason: 'retry-acked(bug)' });
    return { outcome: 'retry-acked(bug)', acked: true };
  }

  replayUnacked(events) {
    // server resends events above its ACK cursor (or all unacked on restart)
    return events.filter((e) => e.seq > this.serverAcked);
  }
}

function scenarioImmediateEvents(est, apply, rt, ingest) {
  const f = { apply, realtime: rt, ingest };
  const okEvidence = [];
  const badEvidence = [];

  // ---- fixed reading: WS only after phase=.signedIn (order facts true)
  // ---- baseline reading: WS comes from sessionDidSignIn before phase.
  const build = (wsAfterSignedIn) => {
    const m = new StreamModel(f);
    m.startLogin({ startWsBeforePhase: !wsAfterSignedIn });
    m.ready = false;
    // Events that arrive immediately after WS connect (server replays unacked).
    const events = [
      { seq: 1, id: 'm1', kind: 'message.new', type: 'mls_application', keyed: true },
      { seq: 2, id: 'c1', kind: 'message.new', type: 'mls_commit', keyed: false },
      { seq: 3, id: 'nxek1', kind: 'message.new', type: 'NXEK', keyed: false },
      { seq: 4, id: 'call1', kind: 'call.invite', keyed: false },
    ];
    // While WS is up but phase is still transitional, deliver the events.
    if (!wsAfterSignedIn) {
      for (const e of events) m.deliver(e);
    }
    // Phase flips to signedIn (after wiring); fixed starts WS only now.
    m.finishLogin();
    if (wsAfterSignedIn) {
      for (const e of events) m.deliver(e);
    }
    return { m, events };
  };

  const scenarioOk = (wsOrder) => {
    const { m, events } = build(wsOrder);
    const fixedOrder = est.ok;
    return {
      wsOrder: wsOrder ? 'after_signedIn' : 'before_signedIn',
      acks: m.acks.length,
      applied: m.applied.length,
      lost: m.lost.length,
      lastSeq: m.lastSeq,
      lostIds: m.lost.map((x) => x.id),
      events: events.length,
    };
  };

  // What the tree actually dictates:
  const actualWinsAfter = est.ok;
  if (actualWinsAfter) {
    const fixedRun = scenarioOk(true);
    const pass = fixedRun.applied === 4 && fixedRun.acks === 4 && fixedRun.lost === 0 && fixedRun.lastSeq === 4;
    return {
      ok: pass,
      evidence: [
        `tree order: WS started after signedIn=${actualWinsAfter}; immediate events applied=${fixedRun.applied}/4, ACKs=${fixedRun.acks}, lost=${fixedRun.lost}, lastSeq=${fixedRun.lastSeq}`,
        ...(pass ? [] : [`lost=${JSON.stringify(fixedRun.lostIds)}`]),
      ],
    };
  }
  // Baseline/buggy order: WS starts before phase is signedIn, so events are
  // delivered while phase is transitional. The model uses the parsed
  // applyRealtime policy to decide what happens.
  const badRun = scenarioOk(false);
  const dropped = apply.transitionalPolicy !== 'retry';
  const expectedLoss = dropped;
  return {
    ok: false,
    evidence: [
      `tree order: WS started after signedIn=${actualWinsAfter} (baseline: startRealtime inside sessionDidSignIn)`,
      `immediate events (waiting at connect): applied=${badRun.applied}/4, ACKs=${badRun.acks}, lastSeq=${badRun.lastSeq}, lost=${badRun.lost} ${JSON.stringify(badRun.lostIds)}`,
      `applyRealtime treats the transitional state as ${apply.transitionalPolicy || 'drop'}${expectedLoss ? ' -> ACKed and lost before signedIn' : ''}`,
    ],
  };
}

function scenarioTransitionalRetry(est, apply, rt, ingest) {
  const f = { apply, realtime: rt, ingest };
  const m = new StreamModel(f);
  // Bind+attach happen before signedIn; no WS should be running yet. The event
  // represents the defensive path: a callback arrives while the bound session
  // is still transitional (e.g. an in-flight frame raced with logout/login).
  m.bound = true;
  m.phase = 'launching';
  m.ready = false;
  m.stopped = false; // simulate an active callback path
  m.activeClients = 1;
  m.clients = 1;
  m.generation = 1;
  m.clientGeneration = 1;
  const event = { seq: 1, id: 'm1', kind: 'message.new', type: 'mls_application', keyed: true };
  const first = m.deliver(event, 'transitional');
  const afterFirst = { ack: m.acks.length, lastSeq: m.lastSeq, applied: m.applied.length, keyUses: m.keyUses.get('m1') || 0, outcome: first.outcome };
  // Now the session reaches signedIn and the server redelivers from lastSeq.
  m.phase = 'signedIn';
  m.ready = true;
  const redelivered = m.replayUnacked([event]);
  let recovered = null;
  if (redelivered.length) recovered = m.deliver(redelivered[0]);
  const ok = first.outcome === 'retry-no-ack' && afterFirst.ack === 0 && afterFirst.lastSeq === 0
    && redelivered.length === 1 && recovered && recovered.outcome === 'applied'
    && m.acks.length === 1 && m.lastSeq === 1 && (m.keyUses.get('m1') || 0) === 1;
  return {
    ok,
    evidence: [
      `transitional apply => ${first.outcome}; ACK=${afterFirst.ack}, lastSeq=${afterFirst.lastSeq}, applied=${afterFirst.applied}, keyUses=${afterFirst.keyUses}`,
      redelivered.length
        ? `server redelivery after signedIn => ${recovered.outcome}; ACKs=${m.acks.length}, lastSeq=${m.lastSeq}, keyUses=${m.keyUses.get('m1') || 0}`
        : 'server did not redeliver: event was already ACKed while transitional -> lost',
    ],
  };
}

function scenarioLogoutDuringConnect(est, apply, signOut, rt, ingest, mech) {
  const f = { apply, realtime: rt, ingest };
  const run = (syncStop) => {
    const m = new StreamModel(f);
    m.startLogin({ startWsBeforePhase: !est.ok });
    m.ready = false;
    if (est.ok) {
      // fixed order: phase signedIn then WS; simulate mid-connect logout after WS connect
      m.finishLogin();
    }
    // event #1 is being processed / queued at the moment the user taps sign out
    const event = { seq: 1, id: 'm1', kind: 'call.invite', keyed: false };
    // The teardown does what the source says: sync stop or deferred Task stop.
    if (syncStop) {
      m.stopped = true;
      m.generation += 1;
      m.activeClients = 0;
    }
    m.phase = 'signedOut';
    if (mech.unbindClearsSession && (signOut.syncUnbind || syncStop)) m.bound = false;
    const delivered = m.deliver(event, undefined);
    const afterLogout = { ack: m.acks.length, lastSeq: m.lastSeq, outcome: delivered.outcome };
    // If the event was not ACKed yet it stays in the server outbox for the next login.
    const pending = m.replayUnacked([event]);
    // Next login: fresh client, server replays unacked events.
    m.phase = 'signedIn';
    m.bound = true;
    m.ready = true;
    m.stopped = false;
    m.activeClients = 1;
    m.generation += 1;
    m.clientGeneration = m.generation;
    let replayOutcome = 'none';
    if (pending.length) {
      const r = m.deliver(pending[0], 'signedIn');
      replayOutcome = r.outcome;
    }
    return { afterLogout, pending: pending.length, replayOutcome, applied: m.applied.length, acks: m.acks.length };
  };

  const sync = !!signOut.syncStop;
  const actual = run(sync);
  const pass = actual.afterLogout.ack === 0 && actual.pending === 1
    && actual.replayOutcome === 'applied' && actual.applied === 1 && actual.acks === 1
    && (sync || signOut.signedOutDrop !== false);
  return {
    ok: pass,
    evidence: [
      `signOut sync WS stop=${sync}${sync ? '' : ' (deferred Task; WS can still ACK events after logout)'}; event while logging out => ${actual.afterLogout.outcome}, ACK=${actual.afterLogout.ack}, lastSeq=${actual.afterLogout.lastSeq}`,
      `server pending for next login=${actual.pending}; next login redelivery => ${actual.replayOutcome}; applied=${actual.applied}, ACKs=${actual.acks}`,
    ],
  };
}

function scenarioFastRelogin(est, apply, signOut, rt, ingest, mech) {
  const f = { apply, realtime: rt, ingest };
  const safe = est.ok && signOut.syncStop && signOut.teardownRegisteredSync
    && signOut.epochInvalidated && est.sessionDidSignIn.drainsTeardown
    && est.establishesDrain && est.epochChecksAfterWiring && est.commitChecksEpoch
    && signOut.syncUnbind && mech.startIdempotent && mech.oneClientConstruction;
  // Model: login A -> logout (sync stop, teardown registered) -> immediate login B.
  const m = new StreamModel(f);
  m.startLogin({ startWsBeforePhase: !est.ok });
  m.finishLogin();
  m.signOut(signOut.syncStop, signOut.syncUnbind, signOut.teardownRegisteredSync);
  // B's establish drains A's teardown before attach. A's teardown only detaches
  // the call service; it must not stop B's client (A's WS was already stopped).
  m.phase = 'launching';
  m.bound = true;
  if (!est.ok) m.startClient(); // B starts WS before signedIn on the buggy order
  const event = { seq: 1, id: 'm1', kind: 'message.new', type: 'mls_application', keyed: true };
  if (!est.ok) m.deliver(event);
  m.finishLogin();
  if (est.ok) m.deliver(event);
  const passed = safe && m.applied.length === 1 && m.acks.length === 1 && m.lost.length === 0
    && m.activeClients === 1 && m.clients === 2;
  return {
    ok: passed,
    evidence: [
      `drain/epoch/sync-stop/single-client facts: ${safe}; immediate relogin event => applied=${m.applied.length}, ACKs=${m.acks.length}, lost=${m.lost.length}, activeClients=${m.activeClients}, clientsCreated=${m.clients}`,
    ],
  };
}

function scenarioReconnect(est, apply, rt, ingest) {
  const f = { apply, realtime: rt, ingest };
  const m = new StreamModel(f);
  m.startLogin({ startWsBeforePhase: false });
  m.finishLogin();
  const e1 = { seq: 1, id: 'm1', kind: 'message.new', keyed: true };
  const e2 = { seq: 2, id: 'm2', kind: 'message.new', keyed: true };
  m.deliver(e1);
  m.deliver(e2);
  const before = { lastSeq: m.lastSeq, serverAcked: m.serverAcked, acks: m.acks.length };
  // Network loss: client reconnects from lastSeq (verified in Realtime.swift).
  // Server resends only events above its ACK cursor. Event 3's first apply
  // fails transiently (missing commit); recovery fails first, then succeeds.
  const e3 = { seq: 3, id: 'm3', kind: 'message.new', keyed: true, failFirst: true };
  let attempts = 0;
  let lastOutcome = null;
  let noAckOnRetry = true;
  while (attempts < 6) {
    attempts += 1;
    lastOutcome = m.deliver(e3);
    if (lastOutcome.acked) break;
    if (!rt.retryNoAck || !rt.retryNoAdvance) noAckOnRetry = false;
    // reconnect happens with lastSeq unchanged; server resends from serverAcked
    const pending = m.replayUnacked([e3]);
    if (!pending.length) break;
  }
  const after3 = { lastSeq: m.lastSeq, serverAcked: m.serverAcked, acks: m.acks.length, outcome: lastOutcome.outcome, attempts };
  const seq3AcksBeforeReplay = m.acks.filter((x) => x === 3).length;
  // Lost ACK replay: server resends seq 3 even though the client already applied it.
  const duplicate = m.deliver(e3);
  const keyUses3 = m.keyUses.get('m3') || 0;
  // Poison event: always .retry -> bounded attempts then ACK (does not stall stream).
  const e4 = { seq: 4, id: 'm4', kind: 'message.new', keyed: false, failFirst: false };
  // force retry: model via an explicit retry loop
  let poisonAcks = 0;
  let poisonAttempts = 0;
  for (let i = 0; i < (rt.trackerMaxAttempts || 4); i += 1) {
    poisonAttempts += 1;
    const decision = m.tracker.registerFailure(e4.seq);
    if (decision === 'dropAfterRecovery' && rt.retryBudgetBounded) {
      m.tracker.registerSuccess(e4.seq);
      m.lastSeq = Math.max(m.lastSeq, e4.seq);
      m.acks.push(e4.seq);
      m.serverAcked = Math.max(m.serverAcked, e4.seq);
      poisonAcks += 1;
      break;
    }
  }
  const ok = before.lastSeq === 2 && before.serverAcked === 2
    && !e1.failedOnce && after3.lastSeq === 3 && lastOutcome.outcome === 'applied'
    && noAckOnRetry && seq3AcksBeforeReplay === 1
    && m.acks.filter((x) => x === 3).length === 2
    && duplicate.outcome === 'duplicate-acked' && keyUses3 === 1
    && poisonAcks === 1 && poisonAttempts === (rt.trackerMaxAttempts || 4)
    && m.serverAcked === 4 && m.lost.length === 0;
  return {
    ok,
    evidence: [
      `initial ACKed lastSeq=${before.lastSeq}; retry loop: attempts=${after3.attempts}, outcome=${after3.outcome}, ACKs(seq3) before replay=${seq3AcksBeforeReplay}, lastSeq=${after3.lastSeq}, noAckOnRetry=${noAckOnRetry}`,
      `replay after lost ACK => ${duplicate.outcome} (ACKs for seq3 now=${m.acks.filter((x) => x === 3).length}, re-ACK only); MLS key uses for m3=${keyUses3}; poison event: attempts=${poisonAttempts}, ACKs=${poisonAcks}; lost=${m.lost.length}`,
    ],
  };
}

function scenarioRestart(est, apply, signOut, rt, ingest) {
  const f = { apply, realtime: rt, ingest };
  const m = new StreamModel(f);
  m.startLogin({ startWsBeforePhase: !est.ok });
  const e1 = { seq: 1, id: 'm1', kind: 'message.new', keyed: true };
  const e2 = { seq: 2, id: 'm2', kind: 'message.new', keyed: true };
  if (!est.ok) { m.deliver(e1); m.deliver(e2); }
  m.finishLogin();
  if (est.ok) { m.deliver(e1); m.deliver(e2); }
  // Simulate lost ACK for seq 2 at the server: server cursor is 1, client lastSeq 2.
  const serverAckedBeforeRestart = 1;
  // Process restart: fresh client (sinceSeq = 0), handled IDs restored from cache.
  const restoredHandled = new Set(m.handled);
  const keysBefore = { m1: m.keyUses.get('m1') || 0, m2: m.keyUses.get('m2') || 0 };
  const m2 = new StreamModel(f);
  m2.handled = restoredHandled;
  m2.serverAcked = serverAckedBeforeRestart;
  m2.startLogin({ startWsBeforePhase: !est.ok });
  // Unacked events (seq 2 and new seq 3) are replayed when WS connects.
  const e3 = { seq: 3, id: 'm3', kind: 'message.new', keyed: true };
  if (!est.ok) { m2.deliver(e2); m2.deliver(e3); }
  m2.finishLogin();
  if (est.ok) { m2.deliver(e2); m2.deliver(e3); }
  const keysAfter = {
    m1: m2.keyUses.get('m1') || 0,
    m2: m2.keyUses.get('m2') || 0,
    m3: m2.keyUses.get('m3') || 0,
  };
  const ok = ingest.handledPersisted && est.ok
    && m2.lost.length === 0 && m2.applied.length === 2 && m2.acks.length === 2
    && keysBefore.m1 === 1 && keysBefore.m2 === 1
    && keysAfter.m1 === 0 && keysAfter.m2 === 0 && keysAfter.m3 === 1
    && restoredHandled.has('m1') && restoredHandled.has('m2');
  return {
    ok,
    evidence: [
      `WS after signedIn=${est.ok}; handled IDs survive restart=${ingest.handledPersisted}; replay after restart: applied=${m2.applied.length}/2, ACKs=${m2.acks.length}, lost=${m2.lost.length}`,
      `MLS key uses before restart m1=${keysBefore.m1}, m2=${keysBefore.m2}; after replay m1=${keysAfter.m1}, m2=${keysAfter.m2}, m3=${keysAfter.m3} (must be 0/0/1)`,
    ],
  };
}

// ---------------------------------------------------------------------------
// Run
// ---------------------------------------------------------------------------

console.log('NEXUS stage 16.1 Android realtime lifecycle verifier');
console.log(`repo: ${REPO}`);
console.log(`mode: offline source-contract + deterministic policy-model checks (no device/network)`);
console.log('');

const canStart = inspectCanStartCalls();
const establish = inspectEstablish();
const apply = inspectApplyRealtime();
const signOut = inspectSignOut();
const realtime = inspectRealtimeAck();
const mech = inspectCallCenterMechanism();
const ingest = inspectIngest();
const tests = inspectIosTests();

// Make the "signed-out -> .drop" semantics explicit for the models.
const signedOutPolicyCovered = apply.signedOutDrop
  || (apply.noSessionDrop && signOut.syncStop && signOut.syncUnbind);

// ---- Source-contract checks ------------------------------------------------

report(
  'S1',
  'establish order: auth -> attach/bind -> phase=.signedIn -> WS start only after (no WS in sessionDidSignIn)',
  establish.ok,
  [
    `sessionDidSignIn call awaited=${establish.signInCallAwaited}, before phase=${establish.signInBeforePhase}, ready call after phase=${establish.readyCallAfterPhase} (${establish.readyCallName || 'none'})`,
    `WS starts before phase=${establish.wsStartsBeforePhase}, from sessionDidSignIn=${establish.wsStartsFromSignIn}`,
    `sessionDidSignIn: attach-before-bind=${establish.sessionDidSignIn.attachBeforeBind}, drain=${establish.sessionDidSignIn.drainsTeardown}, bridge-guard=${establish.sessionDidSignIn.guardsCryptoBridge}, attached-guard=${establish.sessionDidSignIn.guardsAttached}, startsRealtime=${establish.sessionDidSignIn.startsRealtime}`,
    `ready function: found=${establish.ready.found}, startsRealtime=${establish.ready.startsRealtime}, phase-guard=${establish.ready.guardsPhase}, attached-guard=${establish.ready.guardsAttached}, bound-session-guard=${establish.ready.guardsBoundSession}, returnsBool=${establish.ready.returnsBool}, failure rollback+throw=${establish.ready.onFailureRollsBackAndThrows}`,
    ...establish.evidence,
  ],
);

report(
  'S1b',
  'sessionDidBecomeReady starts the single WS only for the signed-in, attached, bound session; fallback rejects and rolls back',
  establish.ready.found && establish.ready.startsRealtime && establish.ready.guardsPhase
    && establish.ready.guardsAttached && establish.ready.guardsBoundSession
    && establish.ready.returnsBool && establish.ready.onFailureRollsBackAndThrows
    && establish.readyCallAfterPhase && !establish.wsStartsBeforePhase,
  [
    `ready fn=${establish.readyCallName || 'none'}; guards phase/attached/bound=${establish.ready.guardsPhase}/${establish.ready.guardsAttached}/${establish.ready.guardsBoundSession}; ready failure -> rollback+throw=${establish.ready.onFailureRollsBackAndThrows}`,
  ],
);

report(
  'S2',
  'applyRealtime: transitional session -> .retry (not .drop); .signedOut/no session -> .drop; stale generation -> .retry',
  apply.ok && signedOutPolicyCovered,
  [
    `no-session -> .drop=${apply.noSessionDrop}; .signedOut -> .drop=${apply.signedOutDrop}; transitional (.launching) -> retry=${apply.transitionalRetry} / drop=${apply.transitionalDrop}; readiness -> .retry=${apply.readinessRetry}; generation -> .retry=${apply.generationRetry}`,
    `recoverRealtimeEvent gated (phase+ready+generation)=${apply.recoverGuarded}; torn-down self in apply closure -> .retry=${apply.appNilClosureRetry || !apply.found}`,
    ...apply.evidence,
  ],
);

report(
  'S3',
  'signOut stops WS synchronously and before detach; unbind clears session; teardown registered synchronously',
  signOut.ok,
  [
    `signOut @MainActor=${signOut.isMainActor}; sync WS stop=${signOut.syncStop}${signOut.syncStopVia ? ` via ${signOut.syncStopVia}` : ''}; sync unbind=${signOut.syncUnbind}; stop before detach=${signOut.stopBeforeDetach}; detach found=${signOut.detachFound}`,
    `teardown registered outside Task=${signOut.registerOutsideTask}; epoch invalidated=${signOut.epochInvalidated}`,
    ...signOut.evidence,
  ],
);

report(
  'S4',
  'single realtime client: idempotent start, one RealtimeClient site, generation/callbacks cleared by stop, nil-self -> .retry',
  mech.ok,
  [
    `one RealtimeClient construction=${mech.oneClientConstruction}, one startRealtime call site=${mech.oneStartCallSite}; start idempotent=${mech.startIdempotent}, requires ready=${mech.startRequiresReady}; start count=${mech.startCount}, generation bumped start/stop=${mech.startBumpsGeneration}/${mech.generationBumpedInStop}, captured=${mech.generationCaptured}`,
    `stopRealtime nils client & stops transport=${mech.stopRealtimeClears}, sync=${mech.stopIsSync}; unbind stops realtime=${mech.unbindStopsRealtime}, clears session=${mech.unbindClearsSession}; bind stale-session guard=${mech.bound}`,
    `apply closure nil-self -> .retry=${mech.applyNilSelfRetry}, recover nil-self -> false=${mech.recoverNilSelf}`,
    ...mech.evidence,
  ],
);

report(
  'S5',
  'call buttons gated by signedIn + attached + bound (canStartCalls) and used by ChatView/ProfileView',
  canStart.ok,
  [
    `canStartCalls: attached=${canStart.requiresAttached}, signedIn=${canStart.requiresSignedIn}, bound=${canStart.requiresBound}; isCallServiceReady=service.isAttached=${canStart.readyFromService}`,
    `UI call buttons gated: ChatView=${canStart.uiChatButtons}, ProfileView=${canStart.uiProfileButtons}`,
    `canStartCalls = ${canStart.evidence || 'not found'}`,
  ],
);

report(
  'S6',
  'logout/login race: teardown drain before attach, auth epoch after every await + phase commit, sync signOut state',
  establish.establishesDrain && establish.sessionDidSignIn.drainsTeardown
    && establish.epochChecksAfterWiring && establish.commitChecksEpoch
    && signOut.epochInvalidated && signOut.teardownRegisteredSync && signOut.syncStop
    && signOut.registerOutsideTask && signedOutPolicyCovered
    && establish.ready.onFailureRollsBackAndThrows,
  [
    `establish drain=${establish.establishesDrain}; sessionDidSignIn drain=${establish.sessionDidSignIn.drainsTeardown}; requireCurrentAttempt after wiring=${establish.epochChecksAfterWiring}; phase commit checks epoch=${establish.commitChecksEpoch}`,
    `signOut invalidates epoch=${signOut.epochInvalidated}; registers teardown outside Task=${signOut.registerOutsideTask}; sync stop=${signOut.syncStop}; ready failure rollback+throw=${establish.ready.onFailureRollsBackAndThrows}`,
    `signedOut/no-session -> .drop covered=${signedOutPolicyCovered}`,
  ],
);

report(
  'R1',
  'shared RealtimeClient ACK contract: retry never ACKs/advances lastSeq; applied ACKs once after apply; duplicate replay safe; ready frame does not advance; reconnect resumes from lastSeq',
  realtime.ok,
  [
    `retry: no ACK=${realtime.retryNoAck}, no lastSeq advance=${realtime.retryNoAdvance}, recovery+reapply(no ACK)=${realtime.retryRecoversThenReapplies}; bounded drop after ${realtime.trackerMaxAttempts} attempts=${realtime.retryBudgetBounded}`,
    `applied: ACK once=${realtime.appliedAckOnce}, ACK after apply/lastSeq=${realtime.appliedAckAfterApply}; drop: ACK once=${realtime.dropAckOnce}; duplicate: re-ACK without apply/lastSeq=${realtime.duplicateAcksWithoutApply}`,
    `ready frame no advance=${realtime.readyNoAdvance}; reconnect sinceSeq=lastSeq=${realtime.reconnectFromLastSeq}; stop cancels transport=${realtime.stopStopsTransport}; start idempotent=${realtime.startIsIdempotent}; loop aborts on stop=${realtime.loopAbortsOnStop}`,
    ...realtime.evidence,
  ],
);

report(
  'R2',
  'Android immediate-event routing: call.* handled, mls_commit/mls_application/NXEK routed (retry not ACK) with one-shot MLS dedupe',
  ingest.ok,
  [
    `ingestLiveMessage: signedIn guard=${ingest.requiresSignedIn}, handled-ID dedupe before decode=${ingest.dedupeBeforeDecode}, dedupe -> .applied=${ingest.dedupeReturnsApplied}, unresolved -> .retry=${ingest.unresolvedRetry}; handled IDs persist across restart=${ingest.handledPersisted}`,
    `call.* -> handleRealtimeEvent=${ingest.callsRouted}; MLS payload/route -> .retry on unresolved=${ingest.routeMLSRetries}; NXEK classified before chat & never in history=${ingest.nxekRoutedBeforeChat}/${ingest.nxekNeverInHistory}; handler seam=${ingest.nxekHandlerSeam}`,
  ],
);

report(
  'T1',
  'ios/Tests/RealtimeAckContractTests.swift contains the new ACK/retry/replay/MLS-key regression tests using existing seams',
  tests.ok,
  tests.evidence,
);

// ---- Logical scenarios (model) --------------------------------------------

const L1 = scenarioImmediateEvents(establish, apply, realtime, ingest);
report('L1', 'logical: immediate message.new/mls_commit/NXEK/call.invite at WS connect/login are applied, ACKed once, never lost', L1.ok, L1.evidence);

const L2 = scenarioTransitionalRetry(establish, apply, realtime, ingest);
report('L2', 'logical: event in transitional state -> .retry, no ACK/lastSeq, safe redelivery after signedIn, key used once', L2.ok, L2.evidence);

const L3 = scenarioLogoutDuringConnect(establish, apply, signOut, realtime, ingest, mech);
report('L3', 'logical: logout during connect stops WS synchronously, dying session never ACKs, next login receives event', L3.ok, L3.evidence);

const L4 = scenarioFastRelogin(establish, apply, signOut, realtime, ingest, mech);
report('L4', 'logical: fast logout/login drains teardown, epoch prevents stale sign-in, single client, no cross-stop, first event applied', L4.ok, L4.evidence);

const L5 = scenarioReconnect(establish, apply, realtime, ingest);
report('L5', 'logical: reconnect after network loss resumes from lastSeq; retries never ACK prematurely; duplicate replay safe; bounded poison budget; key used once', L5.ok, L5.evidence);

const L6 = scenarioRestart(establish, apply, signOut, realtime, ingest);
report('L6', 'logical: app restart replays unacked events; handled-ID dedupe prevents double MLS key use; no event lost', L6.ok, L6.evidence);

console.log('');
// Print in a stable grouped order (source checks first, then scenarios).
function group(id) {
  if (id.startsWith('S')) return 0;
  if (id.startsWith('R')) return 1;
  if (id.startsWith('T')) return 2;
  return 3;
}
const all = [...passed, ...failed].sort((a, b) => {
  const g = group(a.id) - group(b.id);
  if (g !== 0) return g;
  return a.id.localeCompare(b.id, 'en', { numeric: true });
});
for (const item of all) {
  console.log(`[${item.ok ? 'PASS' : 'FAIL'}] ${item.id} ${item.title}`);
  if (VERBOSE || !item.ok) {
    for (const line of item.evidence) console.log(`       ${line}`);
  }
}
console.log('');
console.log(`summary: ${passed.length} passed, ${failed.length} failed, ${all.length} total`);
console.log(`RESULT: ${failed.length === 0 ? 'PASS' : 'FAIL'}`);
if (missing.length) console.log(`missing (optional) files: ${missing.join(', ')}`);
if (JSON_OUT) {
  console.log(JSON.stringify({
    repo: REPO,
    result: failed.length === 0 ? 'PASS' : 'FAIL',
    passed: all.filter((x) => x.ok).map((x) => x.id),
    failed: all.filter((x) => !x.ok).map((x) => ({ id: x.id, title: x.title, evidence: x.evidence })),
  }, null, 2));
}
process.exit(failed.length === 0 ? 0 : 1);
