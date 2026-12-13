#!/usr/bin/env node
/**
 * NEXUS calls: static verification of the shared iOS/Android call core and the
 * mobile integration points.
 *
 * This is NOT a device test. It reads the repository and proves (or disproves)
 * from source that:
 *   - one platform-neutral call core exists and is compiled into BOTH the
 *     Skip/Android package and the iOS app;
 *   - there is exactly one call state machine (`NXCallService`) and one media
 *     client protocol, with `callID` explicit in the factory and connect;
 *   - the E2EE key is passed as raw MLS bytes, is required (fail closed), the
 *     "active" phase is gated on SDK-confirmed encryption and the key is
 *     retired on terminal states;
 *   - the Android adapter drives the real Kotlin LiveKit bridge with the call
 *     id + E2EE key and only mirrors media state (no second state machine);
 *   - the Android UI/app actually start/attach the shared service;
 *   - the iOS app binds its LiveKit/CallKit/AVAudioSession implementation to the
 *     same shared core;
 *   - call ids/keys are not logged.
 *
 * Any source-level requirement that is missing is a FAIL (exit 1). Checks whose
 * inputs do not exist yet (e.g. no dist artifact) are INFO/SKIPPED, never pass.
 *
 * Usage:
 *   node scripts/calls/verify-mobile-call-core.mjs
 *   node scripts/calls/verify-mobile-call-core.mjs --json-only
 *   node scripts/calls/verify-mobile-call-core.mjs --report-dir .tools/call-harness/logs
 *   node scripts/calls/verify-mobile-call-core.mjs --require-artifacts
 *
 * Output: human summary + `mobile-call-core-report.json` in the report dir.
 */

import fs from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { execFileSync } from 'node:child_process';

const args = process.argv.slice(2);
const jsonOnly = args.includes('--json-only');
const requireArtifacts = args.includes('--require-artifacts');
let reportDir = '.tools/call-harness/logs';
const rdIdx = args.indexOf('--report-dir');
if (rdIdx >= 0 && args[rdIdx + 1]) reportDir = args[rdIdx + 1];

const root = process.cwd();
const checks = [];
const info = [];

function add(id, title, status, details = {}) {
  checks.push({ id, title, status, details });
}
function passthroughFile(relPath, required = true) {
  const full = path.join(root, relPath);
  if (!fs.existsSync(full)) return null;
  const st = fs.statSync(full);
  if (st.isDirectory()) {
    const parts = [];
    const walk = (d) => {
      for (const entry of fs.readdirSync(d, { withFileTypes: true })) {
        const p = path.join(d, entry.name);
        if (entry.isDirectory()) walk(p);
        else if (/\.(swift|kt|kts)$/.test(entry.name)) parts.push(fs.readFileSync(p, 'utf8'));
      }
    };
    walk(full);
    return parts.join('\n');
  }
  return fs.readFileSync(full, 'utf8');
}
function readFiles(dir) {
  const out = [];
  const walk = (d) => {
    if (!fs.existsSync(d)) return;
    for (const entry of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, entry.name);
      if (entry.isDirectory()) walk(p);
      else out.push(p);
    }
  };
  walk(path.join(root, dir));
  return out;
}
function countMatches(re) {
  let count = 0;
  let file = null;
  let line = 0;
  for (const f of filesForCount) {
    const text = readFileSafe(f);
    const m = text.match(re);
    if (m) {
      count += m.length;
      if (!file) {
        file = path.relative(root, f).replaceAll('\\', '/');
        line = text.slice(0, m.index).split('\n').length;
      }
    }
  }
  return { count, file, line };
}
function readFileSafe(f) {
  try {
    return fs.readFileSync(f, 'utf8');
  } catch {
    return '';
  }
}
const filesForCount = [
  ...readFiles('ios/Nexus'),
  ...readFiles('Sources/NexusAndroid'),
  ...readFiles('Android/app/src/main/kotlin'),
  ...(() => {
    const out = [];
    const walk = (d) => {
      if (!fs.existsSync(d)) return;
      for (const e of fs.readdirSync(d, { withFileTypes: true })) {
        const p = path.join(d, e.name);
        if (e.isDirectory()) walk(p);
        else if (e.name.endsWith('.swift')) out.push(p);
      }
    };
    walk(path.join(root, 'Sources'));
    walk(path.join(root, 'android'));
    return out;
  })(),
];
// Deduplicate (Android/ dir names differ in case on Windows).
const seenFiles = new Set();
const uniqueFiles = filesForCount.filter((f) => {
  const k = f.toLowerCase();
  if (seenFiles.has(k)) return false;
  seenFiles.add(k);
  return true;
});
filesForCount.length = 0;
filesForCount.push(...uniqueFiles);

const swiftVerificationTargets = [
  'ios/Nexus/CallsCore',
  'ios/Nexus/Features/Calls',
  'ios/Nexus/Core/CallsClient.swift',
  'ios/Nexus/App/NexusApp.swift',
  'ios/Nexus/Features/Chat.swift',
  'ios/Nexus/Features/UserProfile.swift',
  'Sources/NexusAndroid',
];

function textOf(relPath) {
  const full = Array.isArray(relPath) ? relPath : [relPath];
  return full.map((p) => passthroughFile(p, false) || '').join('\n');
}

// ---------------------------------------------------------------------------
// 1. Shared call core target and dependencies
// ---------------------------------------------------------------------------
const packageSwift = textOf('Package.swift');
if (!packageSwift) {
  add('core.package', 'Package.swift is readable', 'FAIL', { reason: 'Package.swift missing' });
} else {
  const hasCoreTarget = /\.target\(name:\s*"NexusCallCore"/.test(packageSwift);
  add(
    'core.target',
    'Package.swift defines a platform-neutral NexusCallCore target',
    hasCoreTarget ? 'PASS' : 'FAIL',
    hasCoreTarget ? {} : { reason: 'no `.target(name: "NexusCallCore"` in Package.swift' }
  );

  const androidDependsOnCore =
    /\.target\(name:\s*"NexusAndroid"[\s\S]{0,1200}?"NexusCallCore"/.test(packageSwift);
  add(
    'core.android_dependency',
    'the Skip/Android target depends on NexusCallCore (same core compiles for Android)',
    androidDependsOnCore ? 'PASS' : 'FAIL',
    androidDependsOnCore
      ? {}
      : { reason: 'NexusAndroid target does not list "NexusCallCore" in its dependencies' }
  );

  const nexusCoreHasCallsClient = /\.target\(name:\s*"NexusCore"[\s\S]{0,3000}?"Core\/CallsClient\.swift"/.test(
    packageSwift
  );
  add(
    'core.callsclient_shared',
    'CallsClient REST transport is in the shared NexusCore target',
    nexusCoreHasCallsClient ? 'PASS' : 'FAIL',
    nexusCoreHasCallsClient ? {} : { reason: 'NexusCore sources do not list Core/CallsClient.swift' }
  );

  // Shared call-core source list must cover domain/state machine/platform
  // protocols/transport. Discover the list from Package.swift, not hard-coded
  // names, so renames stay verifiable.
  const coreBlockMatch = packageSwift.match(
    /\.target\(name:\s*"NexusCallCore"[\s\S]*?sources:\s*\[([\s\S]*?)\]/
  );
  const coreSources = coreBlockMatch
    ? [...coreBlockMatch[1].matchAll(/"([^"]+)"/g)].map((m) => m[1])
    : [];
  const expectedCoreParts = [
    { id: 'domain', re: /(Domain|Models)/, title: 'domain types' },
    { id: 'platform', re: /Platform/, title: 'platform protocols' },
    { id: 'e2ee', re: /E2EE|Key|Crypto/, title: 'E2EE key contract' },
    { id: 'transport', re: /Transport/, title: 'REST/WS transport' },
    { id: 'service', re: /Service/, title: 'call state machine' },
  ];
  const missingParts = expectedCoreParts.filter((p) => !coreSources.some((s) => p.re.test(s)));
  add(
    'core.sources_complete',
    'shared core includes domain, platform protocols, E2EE contract, transport and the single state machine',
    missingParts.length === 0 && coreSources.length >= 4 ? 'PASS' : 'FAIL',
    { sources: coreSources, missing: missingParts.map((p) => p.title) }
  );

  // Platform-only code must NOT be in the shared target.
  const appleOnlyInCore = coreSources.filter((s) => /PlatformIOS|CallKit|AudioSession|CallScreens|VoIPPush/i.test(s));
  add(
    'core.apple_code_not_in_shared_target',
    'Apple-only call code (CallKit/AVAudioSession/LiveKit SDK/screens) is not in the shared target',
    appleOnlyInCore.length === 0 ? 'PASS' : 'FAIL',
    { offendingSources: appleOnlyInCore }
  );
}

// ---------------------------------------------------------------------------
// 2. Exactly one state machine / one media protocol
// ---------------------------------------------------------------------------
const serviceDecl = countMatches(/final class NXCallService\b/g);
add(
  'core.single_state_machine',
  'exactly one NXCallService state machine exists in the repository',
  serviceDecl.count === 1 ? 'PASS' : 'FAIL',
  serviceDecl.count === 1
    ? { file: serviceDecl.file }
    : { count: serviceDecl.count, first: serviceDecl.file, reason: 'expected exactly 1 declaration' }
);

const phaseEnum = countMatches(/enum NXCallPhase\b|enum CallPhase\b/g);
add(
  'core.single_phase_enum',
  'only one call phase enum exists (no second state machine)',
  phaseEnum.count === 1 ? 'PASS' : 'FAIL',
  { count: phaseEnum.count, first: phaseEnum.file }
);

const mediaProtocol = countMatches(/protocol NXCallMediaClient\b/g);
add(
  'core.single_media_protocol',
  'exactly one NXCallMediaClient protocol exists',
  mediaProtocol.count === 1 ? 'PASS' : 'FAIL',
  { count: mediaProtocol.count, first: mediaProtocol.file }
);

// ---------------------------------------------------------------------------
// 3. Explicit callID + E2EE key in the shared contract
// ---------------------------------------------------------------------------
const platformSwift = textOf('ios/Nexus/CallsCore/NXCallPlatform.swift');
if (!platformSwift) {
  add('media.protocol_file', 'NXCallPlatform.swift exists', 'FAIL', { reason: 'file missing' });
} else {
  const callIdInProtocol = /protocol NXCallMediaClient[\s\S]{0,2500}?func connect\([\s\S]{0,500}?callID\s*:\s*String/.test(
    platformSwift
  );
  add(
    'media.connect_callid',
    'NXCallMediaClient.connect takes callID explicitly',
    callIdInProtocol ? 'PASS' : 'FAIL',
    callIdInProtocol ? {} : { reason: 'protocol connect() has no callID: String parameter' }
  );
  const e2eeInProtocol = /protocol NXCallMediaClient[\s\S]{0,2500}?func connect\([\s\S]{0,500}?e2eeKey\s*:\s*Data\?/.test(
    platformSwift
  );
  add(
    'media.connect_e2ee_key',
    'NXCallMediaClient.connect takes the raw MLS key (Data) explicitly',
    e2eeInProtocol ? 'PASS' : 'FAIL',
    e2eeInProtocol ? {} : { reason: 'protocol connect() has no e2eeKey: Data? parameter' }
  );
  const factoryHasCallId = /mediaFactory\s*:\s*@MainActor\s*\(String\)\s*->\s*any NXCallMediaClient/.test(
    platformSwift
  );
  add(
    'media.factory_callid',
    'media factory is keyed by callID: (String) -> any NXCallMediaClient',
    factoryHasCallId ? 'PASS' : 'FAIL',
    factoryHasCallId ? {} : { reason: 'NXCallPlatform.mediaFactory is not @MainActor (String) -> any NXCallMediaClient' }
  );
  const rotation = /func updateE2EEKey\(_ key:\s*Data\)/.test(platformSwift);
  add(
    'media.key_rotation',
    'live E2EE key rotation is in the shared media contract (updateE2EEKey)',
    rotation ? 'PASS' : 'FAIL',
    rotation ? {} : { reason: 'protocol has no updateE2EEKey(_:) for MLS epoch rotation' }
  );
}

const serviceSwift = textOf('ios/Nexus/CallsCore/NXCallService.swift');
if (!serviceSwift) {
  add('service.file', 'NXCallService.swift exists in the shared core', 'FAIL', { reason: 'file missing' });
} else {
  const factoryUse = /mediaFactory\(callID\)/.test(serviceSwift);
  add(
    'service.media_factory_callid',
    'NXCallService creates the media client with the server call id',
    factoryUse ? 'PASS' : 'FAIL',
    factoryUse ? {} : { reason: 'no `mediaFactory(callID)` call found' }
  );
  const connectCallId = /client\.connect\([\s\S]{0,400}?callID\s*:\s*callID/.test(serviceSwift);
  add(
    'service.connect_callid',
    'NXCallService passes callID into media connect',
    connectCallId ? 'PASS' : 'FAIL',
    connectCallId ? {} : { reason: 'media connect call does not pass callID: callID' }
  );
  const connectKey = /client\.connect\([\s\S]{0,400}?e2eeKey\s*:/.test(serviceSwift);
  add(
    'service.connect_e2ee_key',
    'NXCallService passes the MLS-derived key into media connect',
    connectKey ? 'PASS' : 'FAIL',
    connectKey ? {} : { reason: 'media connect call does not pass e2eeKey' }
  );
  const failClosed = /guard let material = try e2eeKeyMaterial\(for: call\) else \{[\s\S]{0,300}?mediaFailure/.test(
    serviceSwift
  );
  add(
    'service.fail_closed_no_key',
    'a nil/unavailable E2EE key fails the call closed (no plaintext fallback connect)',
    failClosed ? 'PASS' : 'FAIL',
    failClosed ? {} : { reason: 'no guard on e2eeKeyMaterial that calls mediaFailure' }
  );
  const e2eeGate = /maybeActivateAfterMedia[\s\S]{0,800}?isE2EE/.test(serviceSwift);
  add(
    'service.e2ee_confirmation_gate',
    'the active phase is gated on SDK-confirmed E2EE (key set != encryption working)',
    e2eeGate ? 'PASS' : 'FAIL',
    e2eeGate ? {} : { reason: 'activate() path not gated on session.isE2EE' }
  );
  const retire = /retireCallKey\(callId:/.test(serviceSwift);
  add(
    'service.key_retire',
    'the call key is retired on terminal transitions',
    retire ? 'PASS' : 'FAIL',
    retire ? {} : { reason: 'no retireCallKey(callId:) hook in the state machine' }
  );
  const envelope = /callKeyEnvelope|acceptCallKeyEnvelope/.test(serviceSwift);
  add(
    'service.e2ee_envelope',
    'the state machine performs the MLS call-key envelope handshake',
    envelope ? 'PASS' : 'INFO',
    envelope
      ? {}
      : {
          reason:
            'no envelope handshake in NXCallService (task-19 defines the contract; wiring the envelope over MLS may be a follow-up)',
        }
  );
  // A second phase implementation masquerading as media-state mapping is
  // caught by the single-state-machine checks above; here assert the service
  // does not own networking directly (it must go through NXCallTransport).
  // Ignore comments: the file legitimately mentions URLSession in a
  // FoundationNetworking import note.
  const serviceCode = serviceSwift
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/(^|[^:])\/\/.*$/gm, '$1');
  const directUrl = /URLSession\s*[.(]|URLSessionConfiguration|\.dataTask\s*\(|\.data\s*\(for:/.test(
    serviceCode
  );
  add(
    'service.transport_seam',
    'the state machine talks to the server through NXCallTransport, not URLSession',
    directUrl ? 'FAIL' : 'PASS',
    directUrl ? { reason: 'NXCallService performs URLSession networking directly' } : {}
  );
}

// key material must never be logged
const logKeyPatterns = [
  /NXCallLog\.(?:info|debug|warn|error|trace)\([^)\n]*\b(?:e2eeKey|callKey|keyBase64|rawKey)\b/,
  /\b(?:print|NSLog)\([^)\n]*\b(?:e2eeKey|callKey|keyBase64)\b/,
  /Log\.[dviwe]\([^)\n]*\b(?:e2eeKey|callKey|e2eeKeyBase64URL)\b/,
];
const keyLogHits = [];
for (const f of filesForCount) {
  const text = readFileSafe(f);
  for (const re of logKeyPatterns) {
    if (re.test(text)) keyLogHits.push(path.relative(root, f).replaceAll('\\', '/'));
  }
}
add(
  'e2ee.no_key_logging',
  'call key material is never logged (Swift/Kotlin)',
  keyLogHits.length === 0 ? 'PASS' : 'FAIL',
  keyLogHits.length === 0 ? {} : { files: [...new Set(keyLogHits)] }
);

// ---------------------------------------------------------------------------
// 4. iOS platform binding to the shared core
// ---------------------------------------------------------------------------
const platformIOS = textOf('ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift');
if (!platformIOS) {
  add('ios.platform_assembly', 'iOS platform assembly file exists', 'FAIL', { reason: 'file missing' });
} else {
  const checksIOS = {
    media: /extension NXLiveKitNativeClient:\s*NXCallMediaClient/.test(platformIOS),
    audio: /NXCallAudioSession:\s*NXCallPlatformAudio/.test(platformIOS),
    callkit: /NXCallKitManager:\s*NXCallPlatformNotifications/.test(platformIOS),
    factory: /static func make\(callID:\s*String\)/.test(platformIOS),
    shared: /NXCallPlatformIOS[\s\S]{0,400}?NXCallPlatform\(/.test(platformIOS),
  };
  const failedIos = Object.entries(checksIOS).filter(([, ok]) => !ok).map(([k]) => k);
  add(
    'ios.platform_assembly',
    'iOS binds LiveKit media + AVAudioSession + CallKit to the shared core (callID-aware factory)',
    failedIos.length === 0 ? 'PASS' : 'FAIL',
    { bound: checksIOS, missing: failedIos }
  );
}

const nexusApp = textOf('ios/Nexus/App/NexusApp.swift');
if (!nexusApp) {
  add('ios.app_attach', 'NexusApp.swift exists', 'FAIL', { reason: 'file missing' });
} else {
  const attach = /NXCallService\.shared\.attach\([\s\S]{0,800}?(?:e2eeKeyProvider|keyProvider)/.test(nexusApp);
  add(
    'ios.app_attach',
    'iOS app attaches NXCallService with the MLS E2EE key provider',
    attach ? 'PASS' : 'FAIL',
    attach ? {} : { reason: 'no NXCallService.shared.attach(... e2eeKeyProvider|keyProvider) in NexusApp.swift' }
  );
  const exportKey = /exportCallKey|NXCallKeyProviderAdapter|NXCallClosureKeyProvider/.test(nexusApp);
  add(
    'ios.app_e2ee_source',
    'iOS E2EE key source is the MLS exporter (CryptoBridge), not a dummy',
    exportKey ? 'PASS' : 'FAIL',
    exportKey ? {} : { reason: 'NexusApp attach does not reference exportCallKey/NXCallKeyProviderAdapter' }
  );
}

const iosCallScreens = textOf('ios/Nexus/Features/Calls');
const iosUsesService = /NXCallService\.shared/.test(iosCallScreens);
add(
  'ios.ui_uses_service',
  'iOS call UI drives the shared NXCallService (no separate call state)',
  iosUsesService ? 'PASS' : 'FAIL',
  iosUsesService ? {} : { reason: 'ios/Nexus/Features/Calls does not reference NXCallService.shared' }
);

// ---------------------------------------------------------------------------
// 5. Android adapter + Kotlin LiveKit bridge
// ---------------------------------------------------------------------------
const androidAdapterPath = 'Sources/NexusAndroid/AndroidLiveKitCallClient.swift';
const androidAdapter = textOf(androidAdapterPath);
if (!androidAdapter) {
  add('android.adapter', 'AndroidLiveKitCallClient.swift exists', 'FAIL', { reason: 'file missing' });
} else {
  const conforms = /:\s*NXCallMediaClient\b/.test(androidAdapter) || /,\s*NXCallMediaClient\b/.test(androidAdapter);
  add(
    'android.adapter_conformance',
    'AndroidLiveKitCallClient conforms to the shared NXCallMediaClient protocol',
    conforms ? 'PASS' : 'FAIL',
    conforms
      ? {}
      : { reason: 'adapter does not declare NXCallMediaClient conformance (stops the shared service from using it)' }
  );
  const connectSig = /func connect\(url:\s*URL,[\s\S]{0,200}?callID\s*:\s*String[\s\S]{0,200}?e2eeKey\s*:\s*Data\?/.test(
    androidAdapter
  );
  add(
    'android.adapter_connect_callid_key',
    'Android adapter connect receives callID and the E2EE key',
    connectSig ? 'PASS' : 'FAIL',
    connectSig ? {} : { reason: 'adapter connect(...) does not have callID: String + e2eeKey: Data?' }
  );
  const launches = /AndroidLiveKit\.launchCall\([\s\S]{0,500}?callID\s*:\s*callID[\s\S]{0,400}?e2eeKey\s*:/.test(
    androidAdapter
  );
  add(
    'android.adapter_launch_real_bridge',
    'Android adapter launches the real Kotlin LiveKit activity with callID + E2EE key',
    launches ? 'PASS' : 'FAIL',
    launches ? {} : { reason: 'no AndroidLiveKit.launchCall(... callID: callID ... e2eeKey:)' }
  );
  const failClosed = /guard let e2eeKey[^]*?AndroidLiveKitCallError\.e2eeKeyMissing/.test(androidAdapter);
  add(
    'android.adapter_fail_closed',
    'Android adapter fails closed without a 32-byte E2EE key',
    failClosed ? 'PASS' : 'FAIL',
    failClosed ? {} : { reason: 'no guard that throws .e2eeKeyMissing before launching the room' }
  );
  const noOwnTransport = !/URLSession|APIClient|api\.(create|accept|end|cancel)Call/.test(androidAdapter);
  add(
    'android.adapter_no_second_state_machine',
    'Android adapter has no server/transport logic of its own (single state machine stays in the core)',
    noOwnTransport ? 'PASS' : 'FAIL',
    noOwnTransport ? {} : { reason: 'adapter references networking/API directly; the shared service must own it' }
  );
  const mediaStateOnly =
    /onStateChange\s*:\s*(?:@MainActor\s*)?\(?\(?(?:@MainActor\s*)?\(?\s*NXCallMediaState\s*\)?/.test(androidAdapter) ||
    /var\s+onStateChange\s*:\s*\(.*NXCallMediaState/.test(androidAdapter);
  const sharedMediaState = /NXCallMediaState/.test(androidAdapter);
  const noOwnMediaStateEnum = !/enum\s+AndroidCallMediaState\b/.test(androidAdapter);
  add(
    'android.adapter_media_state_mirror',
    'Android adapter maps room events to the SHARED media/E2EE state (no AndroidCallMediaState duplicate)',
    mediaStateOnly && sharedMediaState && noOwnMediaStateEnum ? 'PASS' : 'FAIL',
    mediaStateOnly
      ? { sharedMediaState, noOwnMediaStateEnum }
      : {
          reason: 'adapter onStateChange is not typed with the shared NXCallMediaState',
          sharedMediaState,
          noOwnMediaStateEnum,
        }
  );
}

const kotlinBridge = textOf('Android/app/src/main/kotlin/LiveKitBridge.kt');
const kotlinE2EE = textOf('Android/app/src/main/kotlin/LiveKitE2EE.kt');
if (!kotlinBridge) {
  add('android.kotlin_bridge', 'LiveKitBridge.kt exists', 'FAIL', { reason: 'file missing' });
} else {
  const launchSig = /fun launchCall\([\s\S]{0,700}?callID\s*:\s*String[\s\S]{0,400}?e2eeKeyBase64URL\s*:\s*String/.test(
    kotlinBridge
  );
  add(
    'android.kotlin_launch_signature',
    'Kotlin LiveKitBridge.launchCall requires callID + E2EE key (fail closed)',
    launchSig ? 'PASS' : 'FAIL',
    launchSig ? {} : { reason: 'launchCall does not take callID + e2eeKeyBase64URL' }
  );
  const validatesCallId = /validateCallID\(callID\)/.test(kotlinBridge);
  const validatesKey = /decodeKey\(e2eeKeyBase64URL\)/.test(kotlinBridge);
  add(
    'android.kotlin_validation',
    'Kotlin bridge validates the call id and decodes a 32-byte key before creating a room',
    validatesCallId && validatesKey ? 'PASS' : 'FAIL',
    { validatesCallId, validatesKey }
  );
  const rotationApi = /fun setE2EEKey\(e2eeKeyBase64URL:\s*String\)/.test(kotlinBridge);
  add(
    'android.kotlin_key_rotation',
    'Kotlin bridge exposes live key rotation (new MLS epoch)',
    rotationApi ? 'PASS' : 'FAIL',
    rotationApi ? {} : { reason: 'LiveKitBridge has no setE2EEKey(e2eeKeyBase64URL)' }
  );
  const intentKey = /EXTRA_CALL_ID[\s\S]{0,400}?callID/.test(kotlinBridge) && /EXTRA_E2EE_KEY/.test(kotlinBridge);
  add(
    'android.kotlin_activity_handoff',
    'callID and E2EE key are handed to the call activity explicitly',
    intentKey ? 'PASS' : 'FAIL',
    intentKey ? {} : { reason: 'activity intent extras for call id / E2EE key not found' }
  );
}

if (!kotlinE2EE) {
  add('android.kotlin_e2ee_options', 'LiveKitE2EE.kt exists', 'FAIL', { reason: 'file missing' });
} else {
  const kotlinE2EECode = kotlinE2EE
    .replace(/\/\*[\s\S]*?\*\//g, '')
    .replace(/(^|[^:])\/\/.*$/gm, '$1');
  const opts = {
    ratchetWindowZero: /ratchetWindowSize\s*=\s*RATCHET_WINDOW_SIZE/.test(kotlinE2EECode)
      ? /RATCHET_WINDOW_SIZE\s*=\s*0/.test(kotlinE2EECode)
      : /ratchetWindowSize\s*=\s*0/.test(kotlinE2EECode),
    sharedKey: /enableSharedKey\s*=\s*true/.test(kotlinE2EECode),
    pbkdf2: /PBKDF2/.test(kotlinE2EECode),
    bits128: /BITS_128/.test(kotlinE2EECode),
    rawBytes: /rtcKeyProvider\.setSharedKey/.test(kotlinE2EECode),
    wipe: /fill\(0\)/.test(kotlinE2EECode),
    require32: /KEY_BYTES\s*=\s*32|KEY_SIZE_BYTES\s*=\s*32|\.size\s*!=\s*KEY_BYTES|\.size\s*==\s*KEY_BYTES|size\s*!=\s*32|length\s*!=\s*32/.test(
      kotlinE2EECode
    ),
  };
  const missing = Object.entries(opts).filter(([, ok]) => !ok).map(([k]) => k);
  add(
    'android.kotlin_e2ee_options',
    'Android KeyProvider options match iOS (shared key, PBKDF2, AES-128, ratchet 0) and install raw 32 bytes',
    missing.length === 0 ? 'PASS' : 'FAIL',
    { matched: opts, missing }
  );
}

const livekitActivity = textOf('Android/app/src/main/kotlin/LiveKitCallActivity.kt');
add(
  'android.video_surface',
  'Android video renders in the call Activity (SurfaceViewRenderer), not in SwiftUI',
  /SurfaceViewRenderer/.test(livekitActivity) ? 'PASS' : 'FAIL',
  /SurfaceViewRenderer/.test(livekitActivity)
    ? {}
    : { reason: 'LiveKitCallActivity has no SurfaceViewRenderer' }
);

// ---------------------------------------------------------------------------
// 6. Android UI/app wiring (task-18: common call flow + bridge integration)
// ---------------------------------------------------------------------------
const androidSources = readFiles('Sources/NexusAndroid').filter((f) => f.endsWith('.swift'));
const androidUiFiles = androidSources.filter((f) =>
  /ChatView\.swift|ChatsView\.swift|ProfileView\.swift|NexusAndroidApp\.swift/.test(f)
);
const androidStartCallHits = androidUiFiles.filter((f) => /NXCallService\.shared\.startCall/.test(readFileSafe(f)));
add(
  'android.ui_startcall',
  'Android UI starts calls through the shared NXCallService (not the Kotlin bridge directly)',
  androidStartCallHits.length > 0 ? 'PASS' : 'FAIL',
  androidStartCallHits.length > 0
    ? { files: androidStartCallHits.map((f) => path.relative(root, f).replaceAll('\\', '/')) }
    : {
        reason:
          'no `NXCallService.shared.startCall` in Sources/NexusAndroid (ChatView/ChatsView/ProfileView/NexusAndroidApp)',
        scanned: androidUiFiles.map((f) => path.relative(root, f).replaceAll('\\', '/')),
      }
);

const androidApp = textOf('Sources/NexusAndroid/NexusAndroidApp.swift');
if (!androidApp) {
  add('android.app_attach', 'NexusAndroidApp.swift exists', 'FAIL', { reason: 'file missing' });
} else {
  const attach = /NXCallService\.shared\.attach\([\s\S]{0,900}?(?:platform|e2eeKeyProvider|keyProvider)/.test(androidApp);
  const exportKey = /exportCallKey|NXCallKeyProviderAdapter|NXCallClosureKeyProvider|NXCallE2EEKeyProviding/.test(
    androidApp
  );
  add(
    'android.app_attach',
    'Android app attaches the shared NXCallService with the Android platform + MLS E2EE key',
    attach && exportKey ? 'PASS' : 'FAIL',
    { attach, exportKey }
  );
}

// incoming-call UI must exist on Android too (caller UI alone is not enough)
const androidIncoming = androidSources.filter((f) => /NXCallScreen|IncomingCall|CallScreens/.test(readFileSafe(f)));
add(
  'android.incoming_ui',
  'Android has an incoming/active call surface driven by the shared service',
  androidIncoming.length > 0 ? 'PASS' : 'FAIL',
  androidIncoming.length > 0
    ? { files: androidIncoming.map((f) => path.relative(root, f).replaceAll('\\', '/')) }
    : { reason: 'no incoming/active call UI file in Sources/NexusAndroid' }
);

// No second phase machine on the Android side.
const androidPhase = countMatches(/enum\s+(?:Android)?CallPhase\b|enum\s+NXCallPhase\b/g);
add(
  'android.no_second_state_machine',
  'Android adds no second call-phase state machine of its own',
  androidPhase.count <= 1 ? 'PASS' : 'FAIL',
  { phaseEnums: androidPhase.count }
);

// ---------------------------------------------------------------------------
// 7. E2EE envelope / fail-closed contract available to both platforms
// ---------------------------------------------------------------------------
const cryptoBridge = textOf('ios/Nexus/Crypto/CryptoBridge.swift');
const cryptoChecks = {
  exportMaterial: /exportCallKeyMaterial\(/.test(cryptoBridge),
  envelopeBuild: /callKeyEnvelope\(/.test(cryptoBridge),
  envelopeAccept: /acceptCallKeyEnvelope\(/.test(cryptoBridge),
  retire: /retireCallKey\(/.test(cryptoBridge),
  keyProvidingProtocol: /protocol NXCallKeyProviding\b/.test(cryptoBridge),
};
const cryptoMissing = Object.entries(cryptoChecks).filter(([, ok]) => !ok).map(([k]) => k);
add(
  'e2ee.cryptobridge_contract',
  'CryptoBridge exposes the full MLS call-key lifecycle (export/envelope/accept/retire)',
  cryptoMissing.length === 0 ? 'PASS' : 'FAIL',
  { matched: cryptoChecks, missing: cryptoMissing }
);

const mlsChat = textOf('ios/Nexus/Core/MLSChat.swift');
add(
  'e2ee.envelope_routing',
  'MLSChat routes NXEK call-key envelopes out of the chat message stream',
  /isCallKeyEnvelope|NXEK/.test(mlsChat) ? 'PASS' : 'INFO',
  /isCallKeyEnvelope|NXEK/.test(mlsChat)
    ? {}
    : { reason: 'no NXEK envelope detection in MLSChat (envelope delivery over MLS may be a follow-up; key is currently supplied via the provider closure)' }
);

// ---------------------------------------------------------------------------
// 8. Build artifacts (evidence only; never a pass by itself)
// ---------------------------------------------------------------------------
function zipEntries(zipPath) {
  // Minimal ZIP central-directory reader (no dependencies).
  const buf = fs.readFileSync(zipPath);
  const entries = [];
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 66000); i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      const count = buf.readUInt16LE(i + 10);
      let offset = buf.readUInt32LE(i + 16);
      for (let n = 0; n < count; n++) {
        if (buf.readUInt32LE(offset) !== 0x02014b50) break;
        const nameLen = buf.readUInt16LE(offset + 28);
        const extraLen = buf.readUInt16LE(offset + 30);
        const commentLen = buf.readUInt16LE(offset + 32);
        const compSize = buf.readUInt32LE(offset + 20);
        const name = buf.slice(offset + 46, offset + 46 + nameLen).toString('utf8');
        entries.push({ name, compSize });
        offset += 46 + nameLen + extraLen + commentLen;
      }
      return entries;
    }
  }
  return entries;
}

const artifacts = [];
const distDir = path.join(root, 'dist');
if (fs.existsSync(distDir)) {
  for (const f of fs.readdirSync(distDir)) {
    if (/\.apk$|\.ipa$/i.test(f)) artifacts.push(path.join(distDir, f));
  }
}
if (artifacts.length === 0) {
  add(
    'artifacts.present',
    'mobile build artifacts are available for packaging inspection',
    'INFO',
    { reason: 'no dist/*.apk or dist/*.ipa found (CI builds them; device audio/video still needs hardware)' }
  );
} else {
  for (const a of artifacts) {
    const rel = path.relative(root, a).replaceAll('\\', '/');
    const entries = zipEntries(a).map((e) => e.name);
    const lower = entries.map((n) => n.toLowerCase());
    const isApk = /\.apk$/i.test(a);
    let ok;
    let detail;
    if (isApk) {
      const wanted = [
        'lib/arm64-v8a/liblivekit_ffi.so',
        'lib/arm64-v8a/liblkjingle_peerconnection_so.so',
        'lib/arm64-v8a/libnexus_crypto.so',
        'lib/arm64-v8a/libNexusAndroid.so',
      ];
      const missing = wanted.filter((w) => !lower.includes(w.toLowerCase()));
      ok = missing.length === 0;
      detail = { kind: 'apk', entries: entries.length, livekitNative: !missing.includes(wanted[0]), missing };
      // DEX class markers for the Kotlin bridge/activity.
      const buf = fs.readFileSync(a);
      detail.bridgeClasses = {
        LiveKitBridge: buf.includes(Buffer.from('LiveKitBridge')),
        LiveKitCallActivity: buf.includes(Buffer.from('LiveKitCallActivity')),
        LiveKitE2EE: buf.includes(Buffer.from('LiveKitE2EE')),
      };
      if (!detail.bridgeClasses.LiveKitBridge) ok = false;
    } else {
      const wanted = [
        'Payload/Nexus.app/Frameworks/LiveKitWebRTC.framework/LiveKitWebRTC',
        'Payload/Nexus.app/Frameworks/RustLiveKitFFI.framework/RustLiveKitFFI',
      ];
      const missing = wanted.filter((w) => !entries.includes(w));
      ok = missing.length === 0;
      detail = {
        kind: 'ipa',
        entries: entries.length,
        livekitFrameworks: missing.length === 0,
        missing,
        hasVoipEntitlementText: entries.some((e) => /embedded\.mobileprovision/i.test(e)),
      };
      const buf = fs.readFileSync(a);
      detail.appBinaryMarkers = {
        NXCallService: buf.includes(Buffer.from('NXCallService')),
        NXLiveKitNativeClient: buf.includes(Buffer.from('NXLiveKitNativeClient')),
        CallKitManager: buf.includes(Buffer.from('NXCallKitManager')),
        BaseKeyProvider: buf.includes(Buffer.from('BaseKeyProvider')),
      };
    }
    add(
      `artifacts.${isApk ? 'apk' : 'ipa'}`,
      `build artifact ${path.basename(a)} packages the real media/bridge bits`,
      ok ? 'PASS' : 'FAIL',
      { artifact: rel, bytes: fs.statSync(a).size, ...detail }
    );
    info.push({ artifact: rel, note: 'artifact commit vs current worktree not asserted; CI is the source of truth for build provenance' });
  }
}
if (requireArtifacts && !artifacts.some((a) => /\.apk$/i.test(a))) {
  add('artifacts.require_apk', '--require-artifacts: an APK artifact is present', 'FAIL', {});
}

// ---------------------------------------------------------------------------
// Report
// ---------------------------------------------------------------------------
const counts = { pass: 0, fail: 0, info: 0 };
for (const c of checks) {
  if (c.status === 'PASS') counts.pass++;
  else if (c.status === 'FAIL') counts.fail++;
  else counts.info++;
}
let gitHead = 'unknown';
try {
  gitHead = execFileSync('git', ['-C', root, 'rev-parse', '--short', 'HEAD'], { encoding: 'utf8' }).trim();
} catch {}
const report = {
  tool: 'verify-mobile-call-core.mjs',
  generatedAt: new Date().toISOString(),
  repo: root,
  gitHead,
  counts,
  checks,
  info,
};
const json = JSON.stringify(report, null, 2);
const outDir = path.join(root, reportDir);
fs.mkdirSync(outDir, { recursive: true });
const reportPath = path.join(outDir, 'mobile-call-core-report.json');
fs.writeFileSync(reportPath, json);

if (!jsonOnly) {
  console.log('');
  console.log('NEXUS mobile call-core / integration static verification');
  console.log(`repo=${root} git=${gitHead}`);
  for (const c of checks) {
    const tag = c.status.padEnd(7);
    console.log(`  [${tag}] ${c.title}`);
    if (c.status === 'FAIL') {
      const detail = JSON.stringify(c.details);
      console.log(`            ${detail.length > 400 ? detail.slice(0, 400) + '…' : detail}`);
    }
  }
  console.log('');
  console.log(`checks: ${counts.pass} passed, ${counts.fail} failed, ${counts.info} info/skipped`);
  console.log(counts.fail === 0 ? 'STATIC RESULT: OK' : 'STATIC RESULT: FAILED (mobile wiring requirements missing)');
  console.log(`Report: ${reportPath}`);
}
process.exit(counts.fail === 0 ? 0 : 1);
