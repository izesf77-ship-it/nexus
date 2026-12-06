#!/usr/bin/env bash
#
# Builds the MLS core for Android.
#
# The crate is the same one iOS links (crates/nexus-crypto): openmls, AES-GCM and
# SHA-2, no platform code. Android needs a .so per ABI instead of a static
# XCFramework, and the NDK supplies the linker, so the only real work here is
# pointing cargo at the right toolchain and dropping the result where Gradle
# looks for it.
#
# Usage:
#   scripts/build-android-rust.sh                 # arm64-v8a, the shipping ABI
#   ABIS=arm64-v8a,x86_64 scripts/build-android-rust.sh   # + emulator
#
# Environment:
#   ANDROID_NDK_HOME / ANDROID_NDK_ROOT  NDK root (one of them must be set)
#   ANDROID_API_LEVEL                    minSdk used for the linker (default 26)
#   JNI_LIBS                             output dir (default Android/app/src/main/jniLibs)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ABIS="${ABIS:-arm64-v8a}"
API="${ANDROID_API_LEVEL:-26}"
JNI_LIBS="${JNI_LIBS:-$ROOT/Android/app/src/main/jniLibs}"
NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"

if [[ -z "$NDK" || ! -d "$NDK" ]]; then
  echo "error: ANDROID_NDK_HOME is not set or does not exist (got '$NDK')" >&2
  exit 1
fi

HOST_TAG=""
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64)  HOST_TAG=darwin-x86_64 ;;   # NDK ships a single darwin bundle
  Darwin-x86_64) HOST_TAG=darwin-x86_64 ;;
  Linux-x86_64)  HOST_TAG=linux-x86_64 ;;
  Linux-aarch64) HOST_TAG=linux-x86_64 ;;    # runs under emulation; NDK has no arm64 host
  *) echo "error: unsupported host $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/$HOST_TAG"
if [[ ! -d "$TOOLCHAIN" ]]; then
  echo "error: NDK toolchain not found at $TOOLCHAIN" >&2
  exit 1
fi

target_for_abi() {
  case "$1" in
    arm64-v8a)   echo "aarch64-linux-android" ;;
    armeabi-v7a) echo "armv7-linux-androideabi" ;;
    x86_64)      echo "x86_64-linux-android" ;;
    x86)         echo "i686-linux-android" ;;
    *) return 1 ;;
  esac
}

# The clang wrapper is named after the *Android* triple, which differs from the
# Rust triple for 32-bit ARM (armv7a-linux-androideabi vs armv7-linux-androideabi).
clang_prefix_for_abi() {
  case "$1" in
    arm64-v8a)   echo "aarch64-linux-android" ;;
    armeabi-v7a) echo "armv7a-linux-androideabi" ;;
    x86_64)      echo "x86_64-linux-android" ;;
    x86)         echo "i686-linux-android" ;;
    *) return 1 ;;
  esac
}

IFS=',' read -r -a ABI_LIST <<< "$ABIS"
TARGETS=()
for abi in "${ABI_LIST[@]}"; do
  t="$(target_for_abi "$abi")" || { echo "error: unknown ABI '$abi'" >&2; exit 1; }
  TARGETS+=("$t")
done

echo "== rustup targets: ${TARGETS[*]}"
rustup target add "${TARGETS[@]}"

for abi in "${ABI_LIST[@]}"; do
  target="$(target_for_abi "$abi")"
  prefix="$(clang_prefix_for_abi "$abi")"
  cc="$TOOLCHAIN/bin/${prefix}${API}-clang"
  cxx="$TOOLCHAIN/bin/${prefix}${API}-clang++"
  if [[ ! -x "$cc" ]]; then
    echo "error: missing NDK compiler $cc" >&2
    exit 1
  fi

  # Cargo reads these through its target env table, and the `cc` crate reads
  # them for any build script that compiles C (none today, but openmls'
  # dependencies are free to grow one).
  upper="$(echo "$target" | tr 'a-z-' 'A-Z_')"
  export "CARGO_TARGET_${upper}_LINKER=$cc"
  export "CC_${target//-/_}=$cc"
  export "CXX_${target//-/_}=$cxx"
  export "AR_${target//-/_}=$TOOLCHAIN/bin/llvm-ar"
  export "RANLIB_${target//-/_}=$TOOLCHAIN/bin/llvm-ranlib"

  echo "== building $target (API $API) -> $abi"
  cargo build --release -p nexus-crypto --target "$target"

  out="$JNI_LIBS/$abi"
  mkdir -p "$out"
  cp "target/$target/release/libnexus_crypto.so" "$out/"
done

echo "== result"
for abi in "${ABI_LIST[@]}"; do
  f="$JNI_LIBS/$abi/libnexus_crypto.so"
  printf '%-12s %8s bytes  ' "$abi" "$(stat -c %s "$f" 2>/dev/null || stat -f %z "$f")"
  file -b "$f" 2>/dev/null || true
done
