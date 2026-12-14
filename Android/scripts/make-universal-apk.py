#!/usr/bin/env python3
"""Merge the per-ABI release APKs into one universal (arm64-v8a + x86_64) APK.

Why this exists
---------------
Skip Fuse links one Android ABI per Swift pass and the Rust C ABI
(libnexus_crypto.so) is linked with ``-L``. lld returns the first matching
library in the search path without checking its ELF machine and then fails with
"incompatible with elf_x86_64" instead of skipping it, so one Swift pass cannot
link both ABIs from one Package.swift. The release workflow therefore builds
two ABI-pure APKs (arm64-v8a, x86_64) and this script:

1. starts from the arm64-v8a APK (same dex/resources/manifest),
2. adds every native library under lib/x86_64/ from the x86_64 APK,
3. zipaligns the result,
4. re-signs it with the release keystore from Android/app/keystore.properties
   (the original v2/v3 signature covers the zip and is invalid after step 2),
5. verifies the signature.

The merged APK is validated afterwards by Android/scripts/audit-apk.py
(per-ABI completeness, 16 KB page alignment, no undefined Swift symbols) and
Android/scripts/verify-livekit-apk.sh.

Usage
-----
    python3 Android/scripts/make-universal-apk.py \
        --arm64 /tmp/nexus-arm64.apk --x86_64 /tmp/nexus-x86_64.apk \
        --out /tmp/nexus-universal.apk --build-tools "$ANDROID_HOME/build-tools/37.0.0"
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

SIGNATURE_ENTRY = re.compile(r"^META-INF/(MANIFEST\.MF|.*\.(SF|RSA|DSA|EC))$", re.IGNORECASE)
X86_PREFIX = "lib/x86_64/"


def die(message):
    print("error: %s" % message, file=sys.stderr)
    raise SystemExit(2)


def read_properties(path):
    props = {}
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            props[key.strip()] = value.strip()
    return props


def merge(arm64_apk, x86_64_apk, merged_apk):
    with zipfile.ZipFile(arm64_apk) as za, zipfile.ZipFile(x86_64_apk) as zx:
        arm64_names = za.namelist()
        arm64_libs = [n for n in arm64_names if n.startswith("lib/")]
        stray_arm64 = [n for n in arm64_libs if not n.startswith("lib/arm64-v8a/")]
        if stray_arm64:
            die("arm64 input APK contains non-arm64 native libraries: %s" % ", ".join(stray_arm64[:10]))
        x86_libs = [
            n for n in zx.namelist()
            if n.startswith(X86_PREFIX) and not n.endswith("/")
        ]
        if not x86_libs:
            die("x86_64 input APK contains no lib/x86_64/ entries")
        if any(n.startswith("lib/") and not n.startswith(X86_PREFIX) for n in zx.namelist()):
            print("warning: x86_64 input APK also contains other ABI directories; only lib/x86_64/ is merged",
                  file=sys.stderr)

        with zipfile.ZipFile(merged_apk, "w") as zo:
            for info in za.infolist():
                if info.is_dir():
                    continue
                if SIGNATURE_ENTRY.match(info.filename):
                    # v1 signature block: the merged APK gets a fresh signature.
                    continue
                zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
                zi.compress_type = info.compress_type
                zi.external_attr = info.external_attr
                zi.internal_attr = info.internal_attr
                zi.create_system = info.create_system
                zo.writestr(zi, za.read(info))

            written = set(zo.namelist())
            added = 0
            for info in zx.infolist():
                if info.is_dir() or not info.filename.startswith(X86_PREFIX):
                    continue
                if info.filename in written:
                    die("entry already present in arm64 APK: %s" % info.filename)
                zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
                zi.compress_type = info.compress_type
                zi.external_attr = info.external_attr
                zi.internal_attr = info.internal_attr
                zi.create_system = info.create_system
                zo.writestr(zi, zx.read(info))
                written.add(info.filename)
                added += 1

    with zipfile.ZipFile(merged_apk) as z:
        names = z.namelist()
        if any(n.startswith("lib/arm64-v8a/") is False and n.startswith("lib/x86_64/") is False
               and n.startswith("lib/") for n in names):
            die("merged APK contains an unexpected ABI directory")
        if not any(n.startswith("lib/arm64-v8a/") for n in names):
            die("merged APK lost the arm64-v8a libraries")
        arm64_count = sum(1 for n in names if n.startswith("lib/arm64-v8a/"))
        x86_count = sum(1 for n in names if n.startswith("lib/x86_64/"))
        if arm64_count != len(arm64_libs):
            die("arm64 library count changed during merge")
        if x86_count != len(x86_libs):
            die("x86_64 library count mismatch during merge")
    print("merged: %d arm64-v8a + %d x86_64 native libraries, %d entries total" % (
        arm64_count, x86_count, len(names)))
    return arm64_count, x86_count


def run(cmd, what, capture=True):
    print("+ %s" % " ".join(cmd[:4]) + (" ..." if len(cmd) > 4 else ""))
    proc = subprocess.run(cmd, capture_output=capture, text=True)
    if proc.returncode != 0:
        if capture:
            sys.stderr.write(proc.stdout or "")
            sys.stderr.write(proc.stderr or "")
        die("%s failed with exit code %d" % (what, proc.returncode))
    return proc


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--arm64", required=True, help="arm64-v8a-only release APK")
    p.add_argument("--x86_64", required=True, help="x86_64-only release APK")
    p.add_argument("--out", required=True, help="path for the universal APK")
    p.add_argument("--build-tools", default=None,
                   help="Android build-tools directory containing zipalign and apksigner")
    p.add_argument("--keystore-properties", default="Android/app/keystore.properties",
                   help="release keystore properties written by the CI signing step")
    p.add_argument("--merge-only", action="store_true",
                   help="only merge the zips (skip zipalign/sign; for local testing)")
    args = p.parse_args()

    for path in (args.arm64, args.x86_64):
        if not os.path.isfile(path):
            die("input APK not found: %s" % path)

    workdir = tempfile.mkdtemp(prefix="nexus-universal-")
    try:
        merged = os.path.join(workdir, "merged.apk")
        merge(args.arm64, args.x86_64, merged)

        if args.merge_only:
            shutil.copyfile(merged, args.out)
            print("wrote (unsigned merge): %s" % args.out)
            return 0

        if not args.build_tools:
            die("--build-tools is required (contains zipalign and apksigner)")
        zipalign = os.path.join(args.build_tools, "zipalign")
        apksigner = os.path.join(args.build_tools, "apksigner")
        for tool in (zipalign, apksigner):
            if not os.path.isfile(tool):
                die("missing Android build-tools executable: %s" % tool)

        if not os.path.isfile(args.keystore_properties):
            die("keystore properties not found: %s" % args.keystore_properties)
        props = read_properties(args.keystore_properties)
        for key in ("storeFile", "storePassword", "keyAlias", "keyPassword"):
            if not props.get(key):
                die("%s is missing %s" % (args.keystore_properties, key))
        if not os.path.isfile(props["storeFile"]):
            die("keystore file not found: %s" % props["storeFile"])

        aligned = os.path.join(workdir, "aligned.apk")
        run([zipalign, "-p", "-f", "4", merged, aligned], "zipalign")

        # Re-sign: the old v2/v3 signature does not cover the added x86_64
        # entries and was stripped together with the old APK Signing Block.
        run([
            apksigner, "sign",
            "--ks", props["storeFile"],
            "--ks-key-alias", props["keyAlias"],
            "--ks-pass", "pass:" + props["storePassword"],
            "--key-pass", "pass:" + props["keyPassword"],
            "--v1-signing-enabled", "true",
            "--v2-signing-enabled", "true",
            "--v3-signing-enabled", "true",
            "--out", args.out,
            aligned,
        ], "apksigner sign")

        verify = run([apksigner, "verify", "--verbose", "--print-certs", args.out],
                     "apksigner verify")
        text = (verify.stdout or "") + (verify.stderr or "")
        print(text.strip())
        if "CN=Android Debug" in text:
            die("universal APK is signed with the debug key")
        # zipalign -c verifies alignment after signing (signing preserves it).
        run([zipalign, "-c", "-p", "4", args.out], "zipalign -c")
        print("signed universal APK: %s" % args.out)
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
