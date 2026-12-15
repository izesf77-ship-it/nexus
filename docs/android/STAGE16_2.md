# NEXUS Android — stage 16.2: release launch, compatibility, parity

Commit under test: `cc7c80e` (on top of `638d3e6`, branch `release-alpha`).
Build: 0.3.2 (10), package `com.nexus.messenger.android`.
Artifacts (CI): `nexus-android-0.3.2-build-10-universal.apk`,
`…-arm64-v8a.apk`, `…-x86_64.apk` (+ `SHA256SUMS.txt`, `…-manifest.json`).

This document records what was actually verified from the built APK and
sources, what was fixed, and what still requires a device/emulator or a
follow-up change. It does not claim a launch on a physical device was observed
locally — see §4.

## 1. Why the release APK installed but did not launch

### 1.1 Evidence from the build-9 APK (`638d3e6`)

Inspected `dist/NEXUS-0.3.2-android-arm64.apk` (build 9, 131,117,594 bytes):

| Area | Result |
| --- | --- |
| Manifest | package `com.nexus.messenger.android`, versionCode 9 / 0.3.2, minSdk **28**, targetSdk 37, compileSdk 37.1 |
| Launcher / Application | `nexus.android.MainActivity` (MAIN/LAUNCHER) and `nexus.android.AndroidAppMain`; both present in `classes5.dex` |
| Native libraries | 36 libs, arm64-v8a only |
| 16 KB page alignment | 35/36 libs have `PT_LOAD p_align = 0x4000`; **`libnexus_crypto.so` is `0x1000`** |
| `libNexusAndroid.so` | **282 undefined GLOBAL dynamic symbols** from `NexusCore` (236) and `NexusCallCore` (46), defined by no library in the APK |
| Relocations to those symbols | 173 `R_AARCH64_JUMP_SLOT`, 88 `R_AARCH64_GLOB_DAT`, 64 `R_AARCH64_ABS64` |
| Symbols actually present | compiler-emitted metadata/witness tables for imported Nexus types, but no NexusCore/NexusCallCore implementation symbols |

Examples of unresolved symbols: `NXCallService.shared`, `NXCallService.attach`,
`NXCallService.startCall`, `NXCallText.*`, `NXCallPeer.*`, `NexusDiagnostics.*`,
`TripleTapDetector`, `APIClient.request` / `feedFollowing` / `messages`,
`MLSChat.send` / `edit` / `decodeWithReport`, `NXCallKeyProviderAdapter.init`.

The loader resolves all data relocations (GLOB_DAT/ABS64) and function
relocations when `libNexusAndroid.so` is loaded. The library is first touched in
`AndroidAppMain.onCreate` → `AppDelegate.shared.onInit()` (a Swift call). bionic
therefore aborts the process with `UnsatisfiedLinkError: cannot locate symbol`
before `MainActivity` can draw a frame. This is device-independent: it fails on
any 4 KB or 16 KB device, not only on a particular ABI.

### 1.2 Root cause and the linkage fix

The shared layer (`ios/Nexus/Core`, `ios/Nexus/CallsCore`) is 100 % internal
Swift: there are **0 `public` declarations** in those files (the iOS app
compiles them in one module; Android accesses them via
`-Xfrontend -disable-access-control`). Build 9 had the shared modules declared
as **static library products**. In the Android build the modules were compiled
but their code was never part of the link unit of `libNexusAndroid.so`: the app
`.so` contains only compiler-emitted metadata for the imported types and no
implementation symbols (e.g. `MLSChat.send`, `NexusDiagnostics`,
`NXCallService.attach`, `NXCallText`), while the app's calls to them remain
undefined dynamic symbols. The build "succeeds" because ELF shared libraries
allow undefined symbols; the loader then fails at startup.

The investigation went through three configurations, each checked in CI or
from a built artifact:

1. **Static products (build 9, `638d3e6`).** 282 unresolved Swift symbols.
2. **Plain `.target` dependencies (commit `cc7c80e`, CI run `49406336998`).**
   SwiftPM compiled `NexusCore`/`NexusCallCore` but still did not link them:
   both the arm64-v8a and x86_64 universal APKs had the same 282 unresolved
   symbols and no implementation sentinels. `libNexusAndroid.so` was 9.9 MB and
   the arm64 APK was 131,117,490 bytes, i.e. essentially identical to build 9.
   The Rust 16 KB gate, both APK builds, the universal merge/re-sign and the
   manifest checks all passed in that run; only the audit's linkage checks
   failed.
3. **Dynamic products with exported internals (commit `8dc17cd`, CI run
   `49412044459`).** NexusCore and NexusCallCore are `.library(..., type:
   .dynamic)` again (the layout official Skip multi-module apps use) and are
   compiled with `-Xfrontend -enable-testing`. Because the shared API is
   internal and Swift gives internal declarations hidden visibility in a dylib,
   enabling testing is what raises their effective access (Swift
   `ValueDecl::getEffectiveAccess()`) so the symbols can be resolved; it is the
   same mechanism as Xcode's "Enable Testability". Result in CI: **0 unresolved
   Swift symbols in both ABIs**, arm64 APK 133,196,230 bytes (build 9:
   131,117,594) and x86_64 APK 134,326,290 bytes. Interestingly the Skip/Swift
   6.4 link does not package separate `libNexusCore.so`/`libNexusCallCore.so`
   dylibs: it embeds their code into `libNexusAndroid.so` (still 36 native libs
   per ABI). That is fine for startup/correctness (there is exactly one copy of
   the shared code in the process); the run failed only because the audit still
   demanded separate module dylibs. The audit now accepts and verifies either
   layout (embedded in `libNexusAndroid.so`, or both module dylibs packaged and
   DT_NEEDed). `NexusCore` has the platform-specific `-L` paths for its own
   `libnexus_crypto` link (`Android/link-libs` on Android,
   `target/aarch64-apple-ios/release` for the iOS prebuild). No source or API
   changes are needed.

`Android/scripts/audit-apk.py` guards the result permanently: **no
Swift-mangled symbol may remain undefined**; every imported `nexus_*` symbol
must be exported by `libnexus_crypto.so`, which must be in the
`libNexusAndroid.so` DT_NEEDED closure; and implementation sentinels from both
modules (`MLSChatC4send` / `NexusDiagnostics` / ... and `NXCallServiceC6attach`
/ `NXCallTextO` / ...) must be present — in `libNexusAndroid.so` for the
embedded layout or in `libNexusCore.so` / `libNexusCallCore.so` if those are
packaged. Build 9 and the `cc7c80e` run fail these checks; the run at the
current tree is recorded in §7. The `.tools` copy of the ELF part is
`elfcheck.py`.

### 1.3 Second, device-specific launch blocker (fixed)

`libnexus_crypto.so` was the only 4 KB-aligned library. On an Android 15/16
device running with 16 KB pages, the dynamic linker refuses to load it, and
`libNexusAndroid.so` links it at startup — so the app would also fail to launch
there even after the symbol fix. `scripts/build-android-rust.sh` now passes, for
every ABI:

```
-C link-arg=-Wl,-z,max-page-size=16384
-C link-arg=-Wl,-z,common-page-size=16384
```

NDK r27 defaults to 4 KB; NDK r28 made 16 KB the default. The workflow verifies
every `.so` of both ABIs both right after the Rust build (`--so-dir`) and in the
finished APKs.

To check a device's page size: `adb shell getconf PAGESIZE` (16384 = affected).

### 1.4 Ruled out as the cause

- **Manifest/launcher/Application classes**: present and correct in the merged
  manifest and dex.
- **R8/minification**: `isMinifyEnabled = false`, `isShrinkResources = false`.
- **Signature / package id**: release-signed, package/version consistent.
- **minSdk**: the APK and the generated Skip configuration use **28**, not 26.
  Only the old workflow metadata and `ANDROID_API_LEVEL` env said 26; both now
  say 28. minSdk 28 does not prevent installation on modern devices.
- **arm64-only packaging**: it breaks x86_64 emulators/Chromebooks but not a
  real arm64 phone (it would fail to install, not fail to launch).
- **LiveKit native libraries**: both `liblivekit_ffi.so` and
  `liblkjingle_peerconnection_so.so` are present for arm64 (and available in
  the AARs for x86_64).

## 2. Compatibility

| Item | Value |
| --- | --- |
| package id | `com.nexus.messenger.android` (namespace / entry classes `nexus.android.*`) |
| versionName / versionCode | 0.3.2 / 10 (`Skip.env`) |
| minSdk | **28** (APK manifest; `libs.versions.android.sdk.min`; Rust linked for API 28) |
| targetSdk | 37 |
| compileSdk | 37.1 (AGP 9 `minorApiLevel = 1`; required by Skip AAR metadata) |
| ABIs shipped | **arm64-v8a** and **x86_64** (universal APK + two labelled per-ABI APKs) |
| armeabi-v7a | deliberately not shipped (see below) |
| 16 KB pages | all shipped `.so` must have 16 KB-multiple `PT_LOAD` alignment; verified by `audit-apk.py` |
| Signing | release keystore (certificate subject must contain `CN=Nexus`); universal APK re-signed with the same key; v1+v2+v3 schemes |
| Packaging | `jniLibs.useLegacyPackaging = true` (compressed, extracted at install); `extractNativeLibs = true`; 16 KB `max-page-size` link flag on Rust |
| Native deps | Rust `libnexus_crypto.so` (MLS/E2EE), LiveKit Android 2.32.0 + WebRTC `android-prefixed` 150.7871.10 (arm64 + x86_64 in the AARs), Swift/Skip runtime, AndroidX, JNA |

### minSdk

The real minimum is **28**, confirmed from the built APK
(`uses-sdk minSdkVersion='28'` in the merged manifest) and from the Skip
version catalog that `build.gradle.kts` reads (`libs.versions.android.sdk.min`,
which resolves to 28). The previous workflow wrote `"min_sdk": 26` into the
published manifest JSON and passed `ANDROID_API_LEVEL=26` to the Rust build,
which was only metadata drift; both are now 28. No change to the generated
`libs.versions.android.sdk.min` was needed.

### armeabi-v7a

Not built and not packaged. Reasons:

- Play requires a 64-bit APK; 32-bit-only devices are legacy and out of support
  for a new messenger release.
- Each ABI adds its own copy of the Swift runtime/Skip/Foundation libraries
  (roughly 200 MB uncompressed per ABI per the build comments). Shipping a
  third slice is a product decision, not needed for phones or x86_64 emulators.
- We have not validated the 32-bit Swift Android runtime / LiveKit stack; the
  Rust crate and LiveKit do offer armv7 slices, so it is *possible* later if a
  32-bit requirement appears. 16 KB page alignment is a 64-bit Android 15+
  concern; 32-bit devices stay on 4 KB pages.

The manifest does not restrict to 64-bit; a 32-bit-only device will fail to
install because no matching `lib/armeabi-v7a` exists, which is the intended
"unsupported" behaviour.

### Signature and upgrades

- `apksigner verify --print-certs` is checked for the universal and both
  per-ABI APKs; the debug key is rejected.
- The universal APK is rebuilt by merging `lib/x86_64/*` into the arm64 APK and
  re-signing with the same release keystore, so it remains upgrade-compatible
  with a build-9 install only if build 9 was signed with that same key. If a
  test device has a debug-signed or differently keyed build, uninstall once
  (`adb uninstall com.nexus.messenger.android`) before installing.

## 3. Build pipeline changes

1. **Rust** (`scripts/build-android-rust.sh`): builds `arm64-v8a` and `x86_64`
   by default, API 28, with the 16 KB link flags; stages the first ABI in
   `Android/link-libs/libnexus_crypto.so` for local single-ABI builds.
2. **One ABI per Swift pass.** Skip Fuse links one ABI per `swift build`. lld's
   `searchLibraryBaseName` returns the first existing `libnexus_crypto.so` in
   the `-L` search paths **without checking its ELF machine**, and then fails
   with `incompatible with elf_x86_64`; listing both
   `jniLibs/arm64-v8a` and `jniLibs/x86_64` cannot work. Instead the workflow
   stages the matching Rust `.so` in `Android/link-libs` and runs two passes
   (`SKIP_EXPORT_ARCHS=aarch64`, then `x86_64`). `build.gradle.kts` derives
   `ndk.abiFilters` from `SKIP_EXPORT_ARCHS` so each APK is ABI-pure.
   Release builds default `abiFilters` to both ABIs, but a local universal
   build still needs the two passes (or the separate APKs).
3. **Universal APK**: `Android/scripts/make-universal-apk.py` copies all
   `lib/x86_64/*` entries from the x86_64 APK into the arm64 APK (the two inputs
   share dex/resources/manifest), zipaligns, and re-signs with
   `Android/app/keystore.properties` (the release keystore written by the CI
   signing step). Both per-ABI APKs are published as clearly labelled fallbacks.
4. **Gates**:
   - `Android/scripts/audit-apk.py` (stdlib only) — per-ABI essentials,
     DT_NEEDED closure, 16 KB `PT_LOAD`, unresolved Swift / `nexus_*` symbols,
     shared-module implementation symbols in `libNexusAndroid.so`, entry and
     LiveKit dex classes, ABI set, and (via aapt2) package, versionCode/Name,
     minSdk/targetSdk, launcher and Application class.
   - `Android/scripts/verify-livekit-apk.sh` — updated for both ABIs and
     `libNexusAndroid.so`; rejects any unexpected ABI directory.
   - `emulator-smoke` job (ubuntu-latest, KVM) — installs the universal APK on
     an API 34 x86_64 emulator and verifies the first activity actually runs
     (`Android/scripts/emulator-smoke.sh`); uploads logcat/activity dumps.
5. **Artifact names** (CI):
   - `nexus-android-0.3.2-build-10-universal.apk`
   - `nexus-android-0.3.2-build-10-arm64-v8a.apk`
   - `nexus-android-0.3.2-build-10-x86_64.apk`
   - `SHA256SUMS.txt`, `nexus-android-0.3.2-build-10-manifest.json`
     (`abi: arm64-v8a+x86_64`, `min_sdk: 28`, `target_sdk: 37`, native lib
     counts, sha256, size, run id).
   `site/index.html`, `scripts/deploy-site.sh` and `dist/INSTALL.md` still
   reference the earlier arm64-only build names and are updated by whoever
   publishes the artifact.

## 4. Device validation status

No adb, Android SDK, emulator or physical Android device is available in this
workspace. The launch was verified by the CI `emulator-smoke` job on an API 34
x86_64 emulator (run `49424541159`, see §7): the release APK installs, reaches
`MainActivity` as the resumed activity and logs its own startup markers with
no crash or native-loader error. **A physical device, arm64 phone or 16 KB-page
Android 15/16 device has not been tested by this agent.** The 16 KB guarantee
comes from the ELF gate; a real 16 KB device is still the final proof.

Manual procedure for a device (or a locally booted emulator):

```bash
# 1. Inspect the artifact before installing
aapt2 dump badging nexus-android-0.3.2-build-10-universal.apk | head -12
apksigner verify --verbose --print-certs nexus-android-0.3.2-build-10-universal.apk
python3 Android/scripts/audit-apk.py nexus-android-0.3.2-build-10-universal.apk \
  --expect-abi arm64-v8a --expect-abi x86_64 --require-manifest \
  --aapt2 "$ANDROID_HOME/build-tools/37.0.0/aapt2"

# 2. Install and launch
adb install -r nexus-android-0.3.2-build-10-universal.apk
adb logcat -c; adb logcat -b crash -c
adb shell am start -W -n com.nexus.messenger.android/nexus.android.MainActivity
sleep 15

# 3. Positive evidence (process alive, activity resumed, app logs)
adb shell pidof com.nexus.messenger.android
adb shell dumpsys activity activities | grep -E "ResumedActivity|topResumedActivity"
adb logcat -d -v threadtime | grep -E "starting app|starting activity|onInit|onLaunch|nexus.android"

# 4. Failure evidence (must be empty for a healthy launch)
adb logcat -d -v threadtime | grep -E \
  "FATAL EXCEPTION|UnsatisfiedLinkError|dlopen failed|cannot locate symbol|Unable to start activity|AndroidRuntime"
adb logcat -d -b crash -v threadtime
adb logcat -d -b events | grep -E "am_crash|am_anr" | grep com.nexus.messenger.android

# 5. 16 KB-page device only
adb shell getconf PAGESIZE   # 16384 on a 16 KB device
```

Startup markers come from `AndroidAppMain.onCreate` (`starting app`) and
`MainActivity.onCreate` (`starting activity`) via `SkipLogger`; the Swift
delegate logs `onInit`/`onLaunch`. A process that dies in `dlopen` produces
`UnsatisfiedLinkError: cannot locate symbol …` and a `FATAL EXCEPTION` in the
`com.nexus.messenger.android` process, with no `starting activity` marker.

## 5. Feature / visual parity audit vs current iOS

Status meanings: **PASS** = real Android implementation is wired to the same
backend/MLS contract; **PARTIAL** = subset or visible limitation; **MISSING** =
no Android equivalent; **BLOCKED** = code exists but cannot be proven in this
environment (no device/credentials), or depends on a missing service/config.
"Android" refers to `Sources/NexusAndroid`/Kotlin at `cc7c80e`.

| Feature | iOS | Android | Status | Notes / key gaps |
| --- | --- | --- | --- | --- |
| Registration (email + code + key) | yes | yes | PASS | `NXOnboardingScreen`, `Session.startRegistration/verifyRegistration/resend` |
| Login (username + recovery key) | yes | yes | PASS | `LoginView`, `Session.signIn`; no password, same key parser |
| OTP / email code | yes | yes | PASS | code entry + resend in onboarding; server-driven expiry |
| Recovery key (login + view/reissue) | yes | partial | PARTIAL | key login and one-time display at registration work; no Settings screen to view/reissue it (iOS has both) |
| Profile (own): view/edit/avatar/QR/invite | yes | yes | PASS | `ProfileView`, `NXProfileEditScreen`, `QRCodeView`, deep links |
| User profile (other users) | yes | no | MISSING | no Android peer-profile screen (`UserProfile.swift` on iOS) |
| Search (users/contacts, feed) | yes | yes | PASS | `NewChatView`, contacts, feed search |
| Chats list (unread/preview/typing) | yes | yes | PASS | `ChatsView` |
| Presence / typing / recording indicators | yes | no | MISSING | iOS shows online/last seen + typing/recording from `/v1/ws/presence`; Android `Session`/UI consume none of it (shared `Realtime` types exist, but no Android handling or header indicator) |
| Direct lazy chat (no empty server chat) | yes | yes | PASS | `draft-<peerID>` in `Session`; server chat/MLS group created on first send/media/call; stage 16 |
| Groups: create + MLS | yes | yes | PASS | `NewChatView`/`NewGroupView`, `Session.createGroup` |
| Groups: member management | yes | no | MISSING | no add/remove/view roster screen (iOS `Groups.swift`); server endpoints exist |
| Text messages | yes | yes | PASS | MLS application messages, replies/quotes, edit, delete, forward |
| Rich text / clickable links in messages | yes | no | MISSING | iOS renders Markdown + linkified URLs (`MessageRichText.swift`); Android `ChatView` draws plain `Text` |
| Media (photos) | yes | yes | PASS | gallery/camera, encrypted NXMF, viewer, captions |
| Stickers | yes | partial | PARTIAL | send via photo picker + `sendSticker`; no local sticker pack browser/manager like iOS `Stickers.swift` |
| Files | yes | yes | PASS | OpenDocument picker, FileProvider, original name/MIME, open externally |
| Voice messages | yes | yes | PASS | record/play via Kotlin MediaRecorder/MediaPlayer, waveform/seek, drag cancel |
| Video + video notes | yes | yes | PASS | CameraX record, gallery video, TextureView player, video-note activities |
| Calls (audio/video, LiveKit + E2EE) | yes | yes (code) | PASS / BLOCKED | shared `NXCallService` + `AndroidLiveKitCallClient` + Kotlin LiveKit; **device media/call validation BLOCKED** (no device/backend LiveKit in this workspace) |
| MLS / E2EE (messages, call keys) | yes | yes (code) | PASS / BLOCKED | same Rust crate and FFI; platform_crypto vectors in CI; real iOS↔Android device proof BLOCKED |
| Reply (quote) | yes | yes | PASS | server sees only `reply_to`; local quote text inside MLS ciphertext |
| Edit | yes | yes | PASS | own sent messages only; same API |
| Delete | yes | yes | PASS | optimistically removed, restored on failure |
| Reactions | yes | partial | PARTIAL | six fixed emoji (iOS has more + "other reaction" picker) |
| Forward | yes | partial | PARTIAL | Android forwards **text only** (and only offers the action for non-empty text); iOS forwards media too |
| Read receipts / delivery status | yes | yes | PASS | sending→sent→delivered→read from server seq/ACK, per-chat read cursor |
| Devices | yes | partial | PARTIAL | list with this-device/trusted/revoked markers; no revoke action (iOS signs and revokes) |
| Settings | yes | partial | PARTIAL | profile edit, devices list, read-only email status, contacts, logout; missing iOS's themes/animations/sound, security center, restrictions, support center, About/Licenses, recovery-key screen, email change, delete account |
| Email change | yes | no | MISSING | Android email screen is read-only and says so; iOS has the two-code flow |
| Privacy (presence: all/contacts/nobody + exceptions) | yes | no | MISSING | shared API supports it; no Android screen/state |
| Block user | yes | no | MISSING | `APIClient.block/unblock` exists; no Android peer profile or block UI |
| Report | yes | partial | PARTIAL | feed post "Пожаловаться" exists; **message report and user report UI missing** (shared `APIClient.report(messageId:)`/`reportUser` exist). A prepared Android message-report change was kept outside the tree (workspace `.tools/stage16_2-message-report.patch`), not applied because of the code freeze |
| Themes / appearance | yes | partial | PARTIAL | chat background presets shared with iOS; no per-chat bubble colours, no theme constructor/import/export, no manual light/dark/animations/sound settings (system theme only) |
| News / feed | yes | yes | PASS | For You/Following, posts, comments, likes, bookmarks, reposts, search, post menus/report |
| In-app diagnostics | yes | yes | PASS | `DiagnosticsScreen`: hidden triple-tap on Chats tab, bounded ring (2000/5 MB/7 d), filters, copy/share export, clear, redaction |
| Export | yes | yes | PASS | diagnostics export via ShareLink (not a full account-data export) |
| Push notifications | not shipped | no | BLOCKED / MISSING | iOS settings explicitly say APNs is not connected yet; Android has no FCM registration (`startPushNotifications` is a no-op) and no google-services config. Server push package exists; credentials/config are external |
| Calls system UI (CallKit equivalent) | CallKit | no | PARTIAL | incoming call is an in-app card/Activity with `showWhenLocked`; no system telephony integration (Android has no CallKit equivalent) |
| Localization | xcstrings (en/es/fr/ja/zh-Hans + ru) | same resources | PASS | `Localizable.xcstrings` bridged through Skip; Android assets present |
| Visual parity | SwiftUI design system | SkipUI/SwiftUI + documented Kotlin/Gradle overrides | PASS (static) | same palette/presets/components via shared `Theme.swift`/`ChatBackground`; visual verification on a device BLOCKED |

### High-value parity gaps (not fixed in this stage)

Ranked by user impact and feasibility:

1. **Privacy screen** (presence all/contacts/nobody + allow/deny lists). Backend
   and shared API already implement it; only Android UI/state is missing.
   Recommended next.
2. **Message / user reporting + blocking**. Message report is a small,
   self-contained UI addition (prepared patch); block/report user needs a peer
   profile screen or a long-press action.
3. **Recovery-key view/reissue, device revoke, email change** — security
   settings that exist server-side and on iOS; device revoke needs the account
   seed signature, email change needs the code flow.
4. **Group member management** and **media forwarding**.
5. **Theme constructor + per-chat bubble colours** (iOS `Themes.swift` is large;
   porting it is a stage of its own).
6. **Push (FCM)** — requires Firebase project/config and server credentials;
   blocked outside the client code.

## 6. Tests and checks run in this stage

Run locally (no Android SDK/device):

- `python3 Android/scripts/audit-apk.py dist/NEXUS-0.3.2-android-arm64.apk
  --expect-abi arm64-v8a` → **FAIL as expected**: `libnexus_crypto.so` 4 KB
  alignment, `libNexusAndroid.so` missing NexusCore/NexusCallCore
  implementation symbols, 282 unresolved Swift symbols. This proves the audit
  catches the build-9 launch defect.
- `python3 Android/scripts/make-universal-apk.py --merge-only …` on synthetic
  APKs → merge/entry-preservation/signature-stripping test passes.
- `node scripts/android/verify-lifecycle.mjs` → **16/16 PASS** (stage 16.1
  startup order `attach/bind → signedIn → sessionDidBecomeReady → WS` and
  applyRealtime retry semantics intact; no production lifecycle files changed).
- `bash -n` on the three shell scripts; `python3 -m py_compile` on both Python
  scripts; workflow YAML parses (PyYAML).
- `cargo test -p nexus-crypto --test platform_crypto` / header diff / CI
  workflow gates run in CI, not locally.
- Inspections: APK manifest/dex/ELF/symbols with androguard + pyelftools;
  LiveKit AAR native slices (`livekit-ffi-android-0.13.2.aar` and
  `android-prefixed-150.7871.10.aar` both contain arm64-v8a and x86_64);
  Skip/SwiftPM source review of dynamic/static product linkage and symbol
  visibility.

- Downloaded the CI-built universal APK (run `49417492023`) and verified it
  independently: SHA-256 matches, both ABIs complete (36 libs each), 16 KB
  alignment for every `.so`, 0 unresolved Swift/`nexus_*` symbols, embedded
  shared-module sentinels present, manifest/certificate/dex entry classes as
  above. `audit-apk.py` prints `AUDIT OK` (manifest check skipped locally
  because aapt2 is not installed; CI ran it with aapt2).

CI (run `49406336998` at `cc7c80e`, dispatched after this document's first
draft): see §7 for the recorded result. Gates: Rust 16 KB ELF audit, crypto
vectors, header diff, arm64 + x86_64 APK builds, universal merge/re-sign,
signature/cert checks, `audit-apk.py` on all three APKs, LiveKit verification,
and the x86_64 API 34 emulator launch test.

## 7. CI results and remaining work

- **Run `49406336998`, commit `cc7c80e` (plain-target config): FAILED.** Rust
  16 KB audit, crypto vectors, header diff, prebuild, both APK builds, the
  universal merge/re-sign (certificate CN=Nexus, v3) and the aapt2 manifest
  checks (versionCode 10 / 0.3.2, minSdk 28, targetSdk 37) all passed. The
  Verify APKs step failed because both ABIs' `libNexusAndroid.so` still had the
  282 undefined NexusCore/NexusCallCore symbols (plain targets were compiled
  but not linked); the emulator job was skipped. The audit's minSdk parser was
  also fixed here (`aapt2` prints `minSdkVersion:'28'`).
- **Run `49412044459`, commit `8dc17cd` (dynamic products + -enable-testing):
  FAILED at Verify APKs only.** Result: **0 unresolved Swift symbols in both
  ABIs**, 16 KB alignment OK, manifest OK, 36 native libs per ABI, arm64 APK
  133,196,230 bytes, x86_64 APK 134,326,290 bytes, universal 180.2 MiB. The
  shared modules were embedded in `libNexusAndroid.so` (no separate
  `libNexusCore.so`/`libNexusCallCore.so`), which the audit at that commit
  incorrectly required; the emulator job was therefore skipped.
- **Run `49417492023`, commit `342a350` (audit accepts the embedded layout):
  BUILD JOB SUCCESS, emulator-smoke failed before launch.** All release gates
  passed, with `AUDIT OK` on the universal and both per-ABI APKs:
  `shared modules=embedded in libNexusAndroid.so`, `PT_LOAD 16K=OK`,
  `unresolved Swift symbols=0`, `unresolved nexus_*=0` for arm64-v8a and
  x86_64; `verify-livekit-apk.sh` passed; the Rust ELF audits passed;
  signatures are release (CN=Nexus), and the manifest reports package
  `com.nexus.messenger.android`, versionCode 10 / 0.3.2, minSdk 28, targetSdk
  37, launchable `nexus.android.MainActivity`, application
  `nexus.android.AndroidAppMain`.
  Published artifacts (`nexus-android-apk`):
  - `nexus-android-0.3.2-build-10-universal.apk` — 188,985,639 bytes,
    SHA-256 `a15083fc17a01fcdc3995b235a20b1a33ec4b176cec6ad8470f497492836345e`
  - `nexus-android-0.3.2-build-10-arm64-v8a.apk` — 133,196,314 bytes
    (SHA-256 `84e12049c15d22e28e801340d36657e613776d1226e9a9d3ff3153b9c5aa9f25`)
  - `nexus-android-0.3.2-build-10-x86_64.apk` — 134,326,314 bytes
    (SHA-256 `9cbb64b434fb3b2c1127ebeb4f18a9e719b8f23a0321e0cee919fcbf4e3b7f96`)
  - plus `SHA256SUMS.txt` and `nexus-android-0.3.2-build-10-manifest.json`.
  **Emulator-smoke did not reach the app**: `adb install` succeeded
  (`Performing Streamed Install` / `Success`, ~28 s on the freshly booted
  API 34 x86_64 image), then the script's immediate
  `adb shell pm list packages | grep package:com.nexus.messenger.android`
  check failed and the script exited before `am start`. No logcat/start logs
  were produced (`emulator-smoke-112` contains only `emulator-install.txt`),
  so this run is **not** evidence that the APK fails to launch. The race is
  fixed in `Android/scripts/emulator-smoke.sh` (commit `d9881a0`: poll `pm
  path` for the package before launching, with diagnostics if it never
  appears).
- **Run `49424541159`, commit `d9881a0` (final): BUILD + EMULATOR SMOKE PASS.**
  The build job reproduced the same green result (`AUDIT OK` on universal and
  both per-ABI APKs; 0 unresolved Swift symbols; 16 KB OK; shared modules
  embedded; Rust ELF audits OK; release cert CN=Nexus; verify-livekit passed).
  Published universal APK: 188,985,639 bytes, SHA-256
  `d362868a5fa47a252e0a71912e40cb4cbe6cc2c4495b7083a41ce1b57022be9e`;
  manifest build 10, commit `d9881a0`, abi `arm64-v8a+x86_64`, native libs
  36+36, minSdk 28, targetSdk 37, compileSdk 37.1.
  **Emulator smoke passed** on the API 34 x86_64 (KVM) emulator:
  `adb install` reported `Performing Streamed Install` / `Success` and the
  package became visible; `am start -W` reported `Status: ok`; process pid
  4493 stayed alive; `dumpsys activity activities` showed
  `topResumedActivity=ActivityRecord{… com.nexus.messenger.android/nexus.android.MainActivity …}`
  (and `ResumedActivity: …MainActivity`); logcat contained
  `nexus.android/NexusAndroid: starting app` (00:21:34.016) and
  `starting activity` (00:21:34.240); the crash buffer was empty (0 bytes) and
  there was no `FATAL EXCEPTION`, `UnsatisfiedLinkError`, `dlopen failed` or
  `cannot locate symbol`. The script printed
  `emulator smoke: PASS - com.nexus.messenger.android/nexus.android.MainActivity resumed, pid 4493 alive, both startup markers present, no crash`.
  The `emulator-smoke-113` artifact holds the logcat, crash buffer, start
  output, activity/window dumps and event buffer.

Independent local verification of the downloaded universal APK from run
`49417492023` (no aapt2 available, so the manifest was read with androguard
and the CI aapt2 checks stand): SHA-256 matches the manifest; both ABI
slices have 36 `.so` files, all PT_LOAD-aligned to 16 KB; 0 unresolved Swift
symbols and 0 unresolved `nexus_*` symbols per ABI; `libNexusAndroid.so`
(17,609,592 bytes arm64 / 17,115,008 bytes x86_64, vs 9,928,840 in build 9)
defines the shared-module implementations (`MLSChatC4send` count 20,
`NXCallServiceC6attach` 2, `NXCallTextO` 18, `NXCallLogO` 9, the
`NexusDiagnostics` type 45) and links `libnexus_crypto.so`; manifest package
`com.nexus.messenger.android`, version 0.3.2 (10), minSdk 28, targetSdk 37,
launcher `nexus.android.MainActivity`, certificate CN=Nexus; dex contains
`MainActivity`, `AndroidAppMain`, `NexusAndroidRootView` and LiveKit's
`BaseKeyProvider`; audit-apk.py prints `AUDIT OK` for the universal APK.

Remaining work:

- If the emulator job cannot boot KVM on the runner, that is the evidence to
  report; install/launch remains device-validated by the procedure in §4.
  The emulator is API 34 x86_64 (4 KB pages), so 16 KB-page devices still need
  a physical Android 15/16 device check (`adb shell getconf PAGESIZE`).
- Update `dist/`, `site/index.html` (download link), `scripts/deploy-site.sh`
  and `dist/INSTALL.md` to the new universal artifact/SHA-256 and manifest.
- Remaining known gaps are the parity table rows marked PARTIAL/MISSING/BLOCKED
  and the device-only validation items in §4 (presence/typing, privacy, block,
  message/user reporting, group member management, media forwarding, peer
  profile, themes, push).
