#!/usr/bin/env python3
"""Static audit of a NEXUS Android APK (or of a directory of native libraries).

This is the release gate for the failure modes that "installs but does not
launch" tests keep finding. It uses only the Python standard library, so it
runs both in CI and on a developer machine without an Android SDK.

What it verifies
----------------
* Native libraries exist for every expected ABI and no unexpected ABI is
  present, with a complete DT_NEEDED closure inside the APK.
* Every ELF is the machine of its ABI directory.
* Every PT_LOAD segment of every .so is aligned to 16 KB (Android 15+ 16 KB
  page-size devices refuse to load 4 KB-aligned libraries).
* No Swift-mangled symbol (``$s...``) that a library imports is undefined in
  the ABI's set of libraries. This is the check that catches the build 9
  regression where the NexusCore/NexusCallCore shared modules were not linked
  into libNexusAndroid.so and the APK shipped 282 unresolved symbols.
* The shared modules are really linked: either libNexusCore.so and
  libNexusCallCore.so are packaged and DT_NEEDed by libNexusAndroid.so, or
  (the layout the Skip/Swift-6.4 build produces with dynamic products built
  with -enable-testing) their code is embedded in libNexusAndroid.so. In both
  cases implementation sentinels must be present (the shared layer is all
  internal Swift and build 9 met none of this).
* Every ``nexus_*`` symbol imported by any library is exported by
  libnexus_crypto.so, and libNexusAndroid.so links libnexus_crypto.so.
* The entry classes (AndroidAppMain, MainActivity, NexusAndroidRootView) and
  the LiveKit / E2EE dex classes are present in the dex files.
* Optionally (with --aapt2): package id, versionCode/versionName, minSdk,
  targetSdk, launchable activity and the application class in the merged
  manifest.

Usage
-----
    python3 Android/scripts/audit-apk.py APP.apk --expect-abi arm64-v8a --aapt2 "$AAPT2"
    python3 Android/scripts/audit-apk.py APP.apk --expect-abi arm64-v8a --expect-abi x86_64
    python3 Android/scripts/audit-apk.py --so-dir Android/app/src/main/jniLibs/arm64-v8a --abi arm64-v8a

Exit code 0 only when every check passes.
"""

import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile
from collections import Counter, defaultdict

EM_AARCH64 = 183
EM_X86_64 = 62
EM_ARM = 40
ABI_MACHINE = {"arm64-v8a": EM_AARCH64, "x86_64": EM_X86_64, "armeabi-v7a": EM_ARM}
MACHINE_NAME = {EM_AARCH64: "EM_AARCH64", EM_X86_64: "EM_X86_64", EM_ARM: "EM_ARM"}

# Libraries provided by Android itself. Everything else in DT_NEEDED must be
# inside the APK under lib/<abi>/.
SYSTEM_LIBS = {
    "libc.so", "libm.so", "libdl.so", "liblog.so", "libandroid.so", "libz.so",
    "libstdc++.so", "libEGL.so", "libGLESv1_CM.so", "libGLESv2.so",
    "libGLESv3.so", "libOpenSLES.so", "libOpenMAXAL.so", "libmediandk.so",
    "libcamera2ndk.so", "libvulkan.so", "libnativewindow.so", "libaaudio.so",
    "libamidi.so", "libneuralnetworks.so", "libsync.so", "libjnigraphics.so",
    "libwebviewchromium_plat_support.so", "libhidlbase.so", "libutils.so",
    "libcutils.so", "libhardware.so", "libbinder.so", "libui.so", "libgui.so",
    "libnativehelper.so", "libstatssocket.so", "libprocessgroup.so",
    "libbase.so", "libcgrouprc.so",
}

# The minimum set that must exist for every shipped ABI. DT_NEEDED closure
# checks enforce the rest of the runtime and Skip/Foundation libraries.
ESSENTIAL_LIBS = [
    "libNexusAndroid.so",
    "libnexus_crypto.so",
    "libSkipFuse.so",
    "libSkipFuseUI.so",
    "libSkipBridge.so",
    "libSkipAndroidBridge.so",
    "libSwiftJNI.so",
    "libswiftCore.so",
    "libswiftAndroid.so",
    "libswift_Concurrency.so",
    "libswiftDispatch.so",
    "libBlocksRuntime.so",
    "libdispatch.so",
    "libFoundation.so",
    "libFoundationEssentials.so",
    "liblivekit_ffi.so",
    "liblkjingle_peerconnection_so.so",
    "libc++_shared.so",
]

# Classes that must be resolvable by the launcher / first frame.
ENTRY_CLASSES = [
    b"Lnexus/android/AndroidAppMain;",
    b"Lnexus/android/MainActivity;",
    b"Lnexus/android/NexusAndroidRootView;",
    b"Lio/livekit/android/LiveKit;",
    b"Lio/livekit/android/e2ee/BaseKeyProvider;",
]


def fail(errors, message):
    errors.append(message)


# ---------------------------------------------------------------------------
# ELF64 parser (section headers + program headers)
# ---------------------------------------------------------------------------
class ElfInfo:
    def __init__(self, path, data):
        self.path = path
        self.data = data
        self.machine = None
        self.load_aligns = []
        self.needed = []
        self.defined = set()
        self.symtab_defined = set()
        self.undefined = []  # (name, binding) binding 1=GLOBAL 2=WEAK
        self.soname = None
        self._parse()

    def _parse(self):
        data = self.data
        if len(data) < 64 or data[:4] != b"\x7fELF":
            raise ValueError("not an ELF file")
        if data[4] != 2:
            raise ValueError("not ELF64 (32-bit libraries are not shipped)")
        endian = "<" if data[5] == 1 else ">"
        self.machine = struct.unpack_from(endian + "H", data, 18)[0]
        e_phoff = struct.unpack_from(endian + "Q", data, 32)[0]
        e_shoff = struct.unpack_from(endian + "Q", data, 40)[0]
        e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from(
            endian + "HHHHH", data, 54
        )

        # Program headers: PT_LOAD alignment.
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            if off + e_phentsize > len(data):
                raise ValueError("program header out of range")
            p_type, _flags = struct.unpack_from(endian + "II", data, off)
            if p_type == 1:  # PT_LOAD
                p_align = struct.unpack_from(endian + "Q", data, off + 48)[0]
                self.load_aligns.append(p_align)

        if not self.load_aligns:
            raise ValueError("no PT_LOAD segments")

        # Section headers.
        sections = []
        for i in range(e_shnum):
            off = e_shoff + i * e_shentsize
            if off + 64 > len(data):
                raise ValueError("section header out of range")
            (
                sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size,
                sh_link, sh_info, sh_addralign, sh_entsize,
            ) = struct.unpack_from(endian + "IIQQQQIIQQ", data, off)
            sections.append(
                {
                    "name_off": sh_name,
                    "type": sh_type,
                    "offset": sh_offset,
                    "size": sh_size,
                    "link": sh_link,
                    "entsize": sh_entsize,
                }
            )

        def read_cstr(blob, off):
            end = blob.find(b"\x00", off)
            if end < 0:
                end = len(blob)
            return blob[off:end]

        # SHT_DYNAMIC: DT_NEEDED / DT_SONAME, strings via sh_link.
        for sec in sections:
            if sec["type"] == 6:  # SHT_DYNAMIC
                strsec = sections[sec["link"]]
                strtab = data[strsec["offset"]: strsec["offset"] + strsec["size"]]
                step = 16
                for pos in range(sec["offset"], sec["offset"] + sec["size"], step):
                    tag, val = struct.unpack_from(endian + "qQ", data, pos)
                    if tag == 0:
                        break
                    if tag == 1 and val < len(strtab):  # DT_NEEDED
                        self.needed.append(read_cstr(strtab, val).decode("utf-8", "replace"))
                    elif tag == 14 and val < len(strtab):  # DT_SONAME
                        self.soname = read_cstr(strtab, val).decode("utf-8", "replace")

        # SHT_DYNSYM: exported vs imported dynamic symbols.
        for sec in sections:
            if sec["type"] != 11:  # SHT_DYNSYM
                continue
            strsec = sections[sec["link"]]
            strtab = data[strsec["offset"]: strsec["offset"] + strsec["size"]]
            entsize = sec["entsize"] or 24
            for pos in range(sec["offset"], sec["offset"] + sec["size"], entsize):
                st_name, st_info, st_other, st_shndx = struct.unpack_from(
                    endian + "IBBH", data, pos
                )
                binding = st_info >> 4
                name = read_cstr(strtab, st_name).decode("utf-8", "replace") if st_name else ""
                if not name:
                    continue
                if st_shndx != 0:
                    self.defined.add(name)
                else:
                    self.undefined.append((name, binding))
        if not self.defined and not self.undefined:
            raise ValueError("no .dynsym symbols found")

        # SHT_SYMTAB (optional, stripped in some builds): local definitions of
        # statically linked Swift modules are only visible here.
        for sec in sections:
            if sec["type"] != 2:  # SHT_SYMTAB
                continue
            strsec = sections[sec["link"]]
            strtab = data[strsec["offset"]: strsec["offset"] + strsec["size"]]
            entsize = sec["entsize"] or 24
            for pos in range(sec["offset"], sec["offset"] + sec["size"], entsize):
                st_name, _st_info, _st_other, st_shndx = struct.unpack_from(
                    endian + "IBBH", data, pos
                )
                if st_shndx != 0 and st_name:
                    self.symtab_defined.add(
                        read_cstr(strtab, st_name).decode("utf-8", "replace")
                    )


def load_elf(path, data, errors):
    try:
        return ElfInfo(path, data)
    except ValueError as exc:
        fail(errors, "%s: cannot parse ELF: %s" % (path, exc))
        return None


# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
def audit_abi_libraries(abi, libs, errors, warnings):
    """libs: {basename: bytes} for one ABI directory."""
    infos = {}
    for name in sorted(libs):
        info = load_elf("lib/%s/%s" % (abi, name), libs[name], errors)
        if info is not None:
            infos[name] = info

    expected_machine = ABI_MACHINE[abi]
    for name, info in sorted(infos.items()):
        if info.machine != expected_machine:
            fail(errors, "lib/%s/%s: ELF machine %s does not match ABI machine %s" % (
                abi, name, MACHINE_NAME.get(info.machine, info.machine),
                MACHINE_NAME.get(expected_machine, expected_machine)))
        bad = sorted({a for a in info.load_aligns if a == 0 or a < 16384 or a % 16384 != 0})
        if bad:
            fail(errors, "lib/%s/%s: PT_LOAD alignment %s is not a 16 KB multiple "
                         "(16 KB-page Android 15+ devices will refuse to load it)" % (
                             abi, name, [hex(a) for a in bad]))
        for need in info.needed:
            if need in SYSTEM_LIBS:
                continue
            if need not in libs:
                fail(errors, "lib/%s/%s: DT_NEEDED %s is missing from lib/%s/" % (
                    abi, name, need, abi))

    missing = [n for n in ESSENTIAL_LIBS if n not in libs]
    if missing:
        fail(errors, "lib/%s/: missing essential libraries: %s" % (abi, ", ".join(missing)))

    # Complete DT_NEEDED closure per library, inside the APK.
    def closure(name, seen=None):
        if seen is None:
            seen = set()
        for need in infos.get(name).needed if name in infos else []:
            if need in SYSTEM_LIBS or need in seen:
                continue
            if need in libs:
                seen.add(need)
                if need in infos:
                    closure(need, seen)
        return seen

    for name in sorted(infos):
        for need in infos[name].needed:
            if need in SYSTEM_LIBS:
                continue
            if need not in libs:
                fail(errors, "lib/%s/%s: unresolved DT_NEEDED %s" % (abi, name, need))

    if "libNexusAndroid.so" in infos:
        cl = closure("libNexusAndroid.so")
        if "libnexus_crypto.so" not in cl:
            fail(errors, "lib/%s/libNexusAndroid.so does not link libnexus_crypto.so in its "
                         "DT_NEEDED closure (NexusCryptoBridge must stay a dependency and "
                         "its module map must keep `link \"nexus_crypto\"`)" % abi)

    # The shared layer is internal Swift. In the working configuration
    # (NexusCore/NexusCallCore as dynamic products with -enable-testing), the
    # Skip/Swift-6.4 Android link embeds their code into libNexusAndroid.so;
    # no separate libNexusCore.so/libNexusCallCore.so is packaged. Accept and
    # verify either layout:
    #   * both module dylibs packaged: the app must DT_NEED them and each
    #     dylib must carry its own implementation symbols; or
    #   * neither packaged: libNexusAndroid.so itself must carry both modules'
    #     implementation symbols.
    # Either way the unresolved-Swift-symbol check below is the hard gate.
    module_sentinels = {
        "NexusCore": ("MLSChatC4send", "NexusDiagnostics", "NXReadReceiptPolicy",
                      "NXSystemIdentity", "RealtimeClientC4stop"),
        "NexusCallCore": ("NXCallServiceC6attach", "NXCallServiceC6shared",
                          "NXCallTextO", "NXCallLogO"),
    }
    dylibs_present = [m for m in module_sentinels if ("lib%s.so" % m) in libs]
    if not dylibs_present:
        shared_layout = "embedded in libNexusAndroid.so"
        targets = [(module, "libNexusAndroid.so") for module in module_sentinels]
    elif len(dylibs_present) == len(module_sentinels):
        shared_layout = "separate module dylibs"
        targets = [(module, "lib%s.so" % module) for module in module_sentinels]
        if "libNexusAndroid.so" in infos:
            cl = closure("libNexusAndroid.so")
            for want in ("libNexusCore.so", "libNexusCallCore.so"):
                if want not in cl:
                    fail(errors, "lib/%s/libNexusAndroid.so does not link %s even though the "
                                 "module dylib is packaged" % (abi, want))
    else:
        shared_layout = "incomplete"
        fail(errors, "lib/%s/: only one of libNexusCore.so/libNexusCallCore.so is packaged; "
                     "the shared modules must be either both dynamic dylibs or both embedded "
                     "in libNexusAndroid.so" % abi)
        targets = []
    for module, libname in targets:
        info = infos.get(libname)
        if info is None:
            continue
        defs = info.symtab_defined or info.defined
        names = module_sentinels[module]
        if not any(name in s for s in defs for name in names):
            fail(errors, "lib/%s/%s has no implementation symbols from %s. The shared module "
                         "is not linked into the app: keep NexusCore/NexusCallCore as .dynamic "
                         "products with -enable-testing." % (abi, libname, module))


    # Any Swift-mangled symbol a library imports must be defined by some
    # library of this ABI (Swift runtime, Foundation, Skip and our modules all
    # live in the APK). Misses here are exactly the build-9 launch crash.
    exports = set()
    for info in infos.values():
        exports |= info.defined
    crypto_exports = infos["libnexus_crypto.so"].defined if "libnexus_crypto.so" in infos else set()

    missing_swift = defaultdict(list)
    missing_nexus = defaultdict(list)
    for name, info in sorted(infos.items()):
        for sym, binding in info.undefined:
            if binding == 2:  # weak references may legally stay unresolved
                continue
            if sym.startswith("$s") or sym.startswith("_$s"):
                if sym not in exports:
                    missing_swift[name].append(sym)
            elif sym.startswith("nexus_"):
                if sym not in crypto_exports:
                    missing_nexus[name].append(sym)
    for name, syms in sorted(missing_swift.items()):
        sample = ", ".join(sorted(set(syms))[:6])
        fail(errors, "lib/%s/%s: %d undefined Swift symbol(s) not defined by any library of this ABI "
                     "(e.g. %s)%s" % (
                         abi, name, len(set(syms)), sample,
                         " ..." if len(set(syms)) > 6 else ""))
    for name, syms in sorted(missing_nexus.items()):
        fail(errors, "lib/%s/%s: nexus_* symbol(s) missing from libnexus_crypto.so: %s" % (
            abi, name, ", ".join(sorted(set(syms)))))

    total_undef_swift = sum(len(v) for v in missing_swift.values())
    print("  [%s] libraries=%d  shared modules=%s  PT_LOAD 16K=%s  unresolved Swift symbols=%d  unresolved nexus_*=%d" % (
        abi, len(infos), shared_layout,
        "OK" if not any(any(a < 16384 or a % 16384 for a in i.load_aligns) for i in infos.values()) else "FAIL",
        len({s for v in missing_swift.values() for s in v}),
        len({s for v in missing_nexus.values() for s in v}),
    ))
    if total_undef_swift:
        warnings.append("%s: %d unresolved Swift symbols (see errors)" % (abi, total_undef_swift))


def check_entry_classes(apk_path, errors):
    found = {c: False for c in ENTRY_CLASSES}
    with zipfile.ZipFile(apk_path) as z:
        dex_names = sorted(n for n in z.namelist() if re.match(r"^classes\d*\.dex$", n))
        if not dex_names:
            fail(errors, "APK contains no classes*.dex")
            return
        for dex in dex_names:
            data = z.read(dex)
            for c in ENTRY_CLASSES:
                if c in data:
                    found[c] = True
    for c, ok in found.items():
        if not ok:
            fail(errors, "dex: entry/required class %s is missing from %s. "
                         "The launcher (MainActivity), Application (AndroidAppMain) and the first "
                         "Swift root view must be present." % (c.decode(), dex_names))


def check_zip_entries(apk_path, errors):
    with zipfile.ZipFile(apk_path) as z:
        names = z.namelist()
        for required in ("AndroidManifest.xml", "resources.arsc"):
            if required not in names:
                fail(errors, "APK is missing %s" % required)
        dups = [n for n, c in Counter(names).items() if c > 1]
        if dups:
            fail(errors, "APK contains duplicate zip entries: %s" % ", ".join(sorted(dups)[:10]))
        return names


def find_aapt2(explicit):
    if explicit:
        return explicit
    for env in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
        root = os.environ.get(env)
        if not root:
            continue
        bt = os.path.join(root, "build-tools")
        if os.path.isdir(bt):
            for ver in sorted(os.listdir(bt), reverse=True):
                cand = os.path.join(bt, ver, "aapt2.exe" if os.name == "nt" else "aapt2")
                if os.path.isfile(cand):
                    return cand
    return shutil.which("aapt2")


def check_manifest(apk_path, aapt2, args, errors):
    try:
        out = subprocess.run(
            [aapt2, "dump", "badging", apk_path],
            capture_output=True, text=True, timeout=180,
        )
    except Exception as exc:  # noqa: BLE001
        fail(errors, "cannot run aapt2 (%s): %s" % (aapt2, exc))
        return
    if out.returncode != 0:
        fail(errors, "aapt2 dump badging failed: %s" % (out.stderr.strip()[:400]))
        return
    text = out.stdout
    m = re.search(r"package: name='([^']+)' versionCode='([^']*)' versionName='([^']*)'", text)
    if not m:
        fail(errors, "cannot parse package line from aapt2 dump badging")
        return
    package, version_code, version_name = m.group(1), m.group(2), m.group(3)
    print("  manifest package=%s versionCode=%s versionName=%s" % (package, version_code, version_name))
    if args.expect_package and package != args.expect_package:
        fail(errors, "package id %s != expected %s" % (package, args.expect_package))
    if args.expect_version_code and version_code != args.expect_version_code:
        fail(errors, "versionCode %s != expected %s" % (version_code, args.expect_version_code))
    if args.expect_version_name and version_name != args.expect_version_name:
        fail(errors, "versionName %s != expected %s" % (version_name, args.expect_version_name))

    min_sdk = re.search(r"(?:minSdkVersion|sdkVersion):'([^']+)'", text)
    target_sdk = re.search(r"targetSdkVersion:'([^']+)'", text)
    launchable = re.search(r"launchable-activity: name='([^']+)'", text)
    min_value = min_sdk.group(1) if min_sdk else "?"
    target_value = target_sdk.group(1) if target_sdk else "?"
    launch_value = launchable.group(1) if launchable else "?"
    print("  manifest minSdk=%s targetSdk=%s launchable-activity=%s" % (min_value, target_value, launch_value))
    if args.expect_min_sdk and min_value != str(args.expect_min_sdk):
        fail(errors, "minSdk %s != expected %s" % (min_value, args.expect_min_sdk))
    if args.expect_target_sdk and target_value != str(args.expect_target_sdk):
        fail(errors, "targetSdk %s != expected %s" % (target_value, args.expect_target_sdk))
    if args.expect_launchable and launch_value != args.expect_launchable:
        fail(errors, "launchable activity %s != expected %s" % (launch_value, args.expect_launchable))

    if args.expect_app_class:
        xml = subprocess.run(
            [aapt2, "dump", "xmltree", "--file", "AndroidManifest.xml", apk_path],
            capture_output=True, text=True, timeout=180,
        )
        if xml.returncode != 0:
            fail(errors, "aapt2 dump xmltree failed: %s" % xml.stderr.strip()[:400])
        elif args.expect_app_class not in xml.stdout:
            fail(errors, "application class %s is not in the merged manifest" % args.expect_app_class)
        else:
            print("  manifest application=%s" % args.expect_app_class)


def audit_apk(args):
    errors = []
    warnings = []
    apk_path = args.apk
    if not os.path.isfile(apk_path):
        print("error: APK not found: %s" % apk_path, file=sys.stderr)
        return 2
    size = os.path.getsize(apk_path)
    print("APK: %s (%.1f MiB)" % (apk_path, size / (1024.0 * 1024.0)))

    names = check_zip_entries(apk_path, errors)
    check_entry_classes(apk_path, errors)

    expected_abis = args.expect_abi or []
    with zipfile.ZipFile(apk_path) as z:
        lib_prefix = "lib/"
        abi_entries = defaultdict(dict)
        stray = []
        for n in names:
            if not n.startswith(lib_prefix):
                continue
            parts = n.split("/")
            if len(parts) == 3 and parts[2].endswith(".so") and parts[1]:
                abi_entries[parts[1]][parts[2]] = z.read(n)
            elif not n.endswith("/"):
                stray.append(n)
        if stray:
            fail(errors, "unexpected entries under lib/: %s" % ", ".join(stray[:10]))
        present = set(abi_entries)
        if expected_abis:
            for abi in expected_abis:
                if abi not in present:
                    fail(errors, "expected ABI %s has no native libraries" % abi)
            extra = present - set(expected_abis)
            if extra:
                fail(errors, "unexpected ABI directories: %s (expected %s)" % (
                    ", ".join(sorted(extra)), ", ".join(expected_abis)))
        else:
            expected_abis = sorted(present)
            warnings.append("no --expect-abi given; auditing ABIs present: %s" % ", ".join(expected_abis))
        for abi in expected_abis:
            if abi in abi_entries:
                print("ABI %s: %d libraries" % (abi, len(abi_entries[abi])))
                audit_abi_libraries(abi, abi_entries[abi], errors, warnings)

    aapt2 = find_aapt2(args.aapt2)
    if aapt2:
        check_manifest(apk_path, aapt2, args, errors)
    elif args.require_manifest:
        fail(errors, "aapt2 not found but --require-manifest was passed")
    else:
        warnings.append("aapt2 not found: manifest checks skipped (pass --aapt2 to enable)")

    for w in warnings:
        print("warning: %s" % w)
    if errors:
        print("\nAUDIT FAILED (%d problem(s)):" % len(errors))
        for e in errors:
            print("  - %s" % e)
        return 1
    print("\nAUDIT OK")
    return 0


def audit_so_dir(args):
    errors = []
    abi = args.abi
    machine = ABI_MACHINE[abi]
    files = sorted(f for f in os.listdir(args.so_dir) if f.endswith(".so"))
    if not files:
        print("error: no .so files in %s" % args.so_dir, file=sys.stderr)
        return 2
    print("ELF audit: %s (%s, %d libraries)" % (args.so_dir, abi, len(files)))
    for name in files:
        path = os.path.join(args.so_dir, name)
        with open(path, "rb") as fh:
            data = fh.read()
        info = load_elf(path, data, errors)
        if info is None:
            continue
        if info.machine != machine:
            fail(errors, "%s: ELF machine %s != %s" % (
                name, MACHINE_NAME.get(info.machine, info.machine), MACHINE_NAME[machine]))
        bad = sorted({a for a in info.load_aligns if a == 0 or a < 16384 or a % 16384})
        if bad:
            fail(errors, "%s: PT_LOAD alignment %s is not 16 KB" % (
                name, [hex(a) for a in bad]))
    if errors:
        print("ELF AUDIT FAILED:")
        for e in errors:
            print("  - %s" % e)
        return 1
    print("ELF AUDIT OK")
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("apk", nargs="?", help="APK file to audit")
    p.add_argument("--expect-abi", action="append", default=[],
                   help="ABI that must be present (repeat for universal APKs)")
    p.add_argument("--aapt2", help="path to aapt2 (defaults to ANDROID_HOME / PATH lookup)")
    p.add_argument("--require-manifest", action="store_true",
                   help="fail when aapt2 is unavailable instead of skipping manifest checks")
    p.add_argument("--expect-package", default="com.nexus.messenger.android")
    p.add_argument("--expect-version-code", default=None)
    p.add_argument("--expect-version-name", default=None)
    p.add_argument("--expect-min-sdk", default=28, type=int)
    p.add_argument("--expect-target-sdk", default=37, type=int)
    p.add_argument("--expect-launchable", default="nexus.android.MainActivity")
    p.add_argument("--expect-app-class", default="nexus.android.AndroidAppMain")
    p.add_argument("--so-dir", help="audit ELF alignment/machine of a directory instead of an APK")
    p.add_argument("--abi", choices=sorted(ABI_MACHINE), help="ABI for --so-dir mode")
    args = p.parse_args()

    if args.so_dir:
        if not args.abi:
            p.error("--so-dir requires --abi")
        return audit_so_dir(args)
    if not args.apk:
        p.error("an APK path is required (or use --so-dir)")
    return audit_apk(args)


if __name__ == "__main__":
    sys.exit(main())
