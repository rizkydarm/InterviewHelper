#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PINNED_DIR="${REPO_ROOT}/ThirdParty/tinyasr"
source "${PINNED_DIR}/PINNED.env"

OUTPUT_XCFRAMEWORK="${TINYASR_OUTPUT_XCFRAMEWORK:-${REPO_ROOT}/InterviewHelperApp/Vendor/CTinyASR.xcframework}"
WORK_DIR="${TINYASR_WORK_DIR:-${TMPDIR:-/tmp}/tinyasr-xcframework-build}"
VERIFY_ONLY=0
VERIFY_BINARY=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --verify-only)
      VERIFY_ONLY=1
      shift
      ;;
    --verify-binary)
      shift
      if [ "$#" -eq 0 ] || [ -z "$1" ]; then
        echo "--verify-binary requires a binary path" >&2
        exit 2
      fi
      VERIFY_BINARY="$1"
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

REQUIRED_SYMBOLS=(
  _tinyasr_version
  _tinyasr_load
  _tinyasr_load_file
  _tinyasr_free
  _tinyasr_chunk_ms
  _tinyasr_lang_count
  _tinyasr_lang
  _tinyasr_set_threads
  _tinyasr_session_new
  _tinyasr_session_push
  _tinyasr_session_finish
  _tinyasr_session_lang
  _tinyasr_session_free
)

sha256_file() {
  shasum -a 256 "$1" | awk '{print $1}'
}

find_rust_llvm_nm() {
  if command -v rustc >/dev/null 2>&1; then
    local sysroot host candidate
    sysroot="$(rustc --print sysroot 2>/dev/null || true)"
    host="$(rustc -vV 2>/dev/null | awk '/^host:/{print $2}')"
    candidate="${sysroot}/lib/rustlib/${host}/bin/llvm-nm"
    if [ -n "${sysroot}" ] && [ -n "${host}" ] && [ -x "${candidate}" ]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  fi
  return 1
}

verify_library_symbols_and_arch() {
  local lib_path="$1"
  test -f "${lib_path}"

  local archs
  archs="$(lipo -archs "${lib_path}")"
  if [ "${archs}" != "arm64" ]; then
    echo "Expected single arm64 slice in ${lib_path}, got: ${archs}" >&2
    exit 1
  fi

  local members
  members="$(ar t "${lib_path}")"
  if ! printf '%s\n' "${members}" | grep -Eq '\.o$'; then
    echo "Archive ${lib_path} contains no object members." >&2
    exit 1
  fi

  local llvm_nm=""
  if llvm_nm="$(find_rust_llvm_nm)"; then
    local defined_symbols
    defined_symbols="$("${llvm_nm}" --defined-only --extern-only "${lib_path}")"
    for sym in "${REQUIRED_SYMBOLS[@]}"; do
      local bare_sym="${sym#_}"
      if ! printf '%s\n' "${defined_symbols}" | grep -Eq "[[:space:]][Tt][[:space:]]+_?${bare_sym}$"; then
        echo "Missing required exported C symbol in ${lib_path}: ${sym}" >&2
        exit 1
      fi
    done
    echo "Verified arm64 archive and ${#REQUIRED_SYMBOLS[@]} required tinyASR C symbols via Rust llvm-nm."
    return 0
  fi

  if [ "${CI:-}" = "true" ] && [ "${VERIFY_ONLY}" -eq 0 ]; then
    echo "Rust llvm-nm (llvm-tools component) is required for cold CI builds." >&2
    exit 1
  fi

  # Warm-cache / toolchain-absent fallback: verify archive symbol table strings without invoking
  # Apple nm (whose older libLTO cannot parse Rust LLVM bitcode sections in static archives).
  local archive_strings
  archive_strings="$(strings - "${lib_path}")"
  for sym in "${REQUIRED_SYMBOLS[@]}"; do
    local bare_sym="${sym#_}"
    if ! printf '%s\n' "${archive_strings}" | grep -Eq "^_?${bare_sym}$"; then
      echo "Missing required tinyASR C symbol in archive strings (${lib_path}): ${sym}" >&2
      exit 1
    fi
  done
  echo "Verified arm64 archive (.o members + ${#REQUIRED_SYMBOLS[@]} required tinyASR symbols via ar t + strings)."
}

verify_linked_binary() {
  local bin_path="$1"
  test -f "${bin_path}"
  lipo -archs "${bin_path}" | grep -qw arm64

  if otool -L "${bin_path}" | grep -qi "tinyasr"; then
    echo "tinyasr must be statically linked, not referenced as an external dylib (${bin_path})." >&2
    exit 1
  fi

  local llvm_nm=""
  if llvm_nm="$(find_rust_llvm_nm)"; then
    "${llvm_nm}" --defined-only "${bin_path}" | grep -Eq "[[:space:]][Tt][[:space:]]+_?tinyasr_version$"
    echo "Verified _tinyasr_version statically linked into ${bin_path} via Rust llvm-nm."
    return 0
  fi

  if nm -gU "${bin_path}" 2>/dev/null | grep -Eq "[[:space:]][Tt][[:space:]]+_?tinyasr_version$"; then
    echo "Verified _tinyasr_version statically linked into ${bin_path} via nm."
    return 0
  fi

  if strings - "${bin_path}" | grep -Eq "^_?tinyasr_version$"; then
    echo "Verified _tinyasr_version statically linked into ${bin_path} via strings."
    return 0
  fi

  echo "Missing statically linked _tinyasr_version in ${bin_path}." >&2
  exit 1
}

verify_xcframework() {
  local xcf="$1"
  test -d "${xcf}"
  test -f "${xcf}/Info.plist"
  plutil -lint "${xcf}/Info.plist" >/dev/null

  local slice_count
  slice_count="$(/usr/libexec/PlistBuddy -c 'Print :AvailableLibraries' "${xcf}/Info.plist" | grep -c 'Dict {' || true)"
  if [ "${slice_count}" -ne 1 ]; then
    echo "Expected exactly 1 XCFramework slice (macos-arm64), found ${slice_count}." >&2
    exit 1
  fi

  local slice_dir="${xcf}/macos-arm64"
  test -d "${slice_dir}"

  local header_sha
  header_sha="$(sha256_file "${slice_dir}/Headers/tinyasr.h")"
  if [ "${header_sha}" != "${TINYASR_HEADER_SHA256}" ]; then
    echo "XCFramework header SHA-256 mismatch: expected ${TINYASR_HEADER_SHA256}, got ${header_sha}" >&2
    exit 1
  fi

  local modulemap_sha
  modulemap_sha="$(sha256_file "${slice_dir}/Headers/module.modulemap")"
  if [ "${modulemap_sha}" != "${TINYASR_MODULEMAP_SHA256}" ]; then
    echo "XCFramework modulemap SHA-256 mismatch: expected ${TINYASR_MODULEMAP_SHA256}, got ${modulemap_sha}" >&2
    exit 1
  fi

  verify_library_symbols_and_arch "${slice_dir}/libtinyasr.a"
  echo "Verified CTinyASR.xcframework at ${xcf}."
}

if [ -n "${VERIFY_BINARY}" ]; then
  verify_linked_binary "${VERIFY_BINARY}"
  exit 0
fi

if [ "${VERIFY_ONLY}" -eq 1 ]; then
  verify_xcframework "${OUTPUT_XCFRAMEWORK}"
  exit 0
fi

# Verify pinned local contract inputs before building.
LOCAL_HEADER_SHA="$(sha256_file "${PINNED_DIR}/tinyasr.h")"
LOCAL_LOCK_SHA="$(sha256_file "${PINNED_DIR}/Cargo.lock")"
LOCAL_MAP_SHA="$(sha256_file "${PINNED_DIR}/module.modulemap")"

if [ "${LOCAL_HEADER_SHA}" != "${TINYASR_HEADER_SHA256}" ]; then
  echo "Local tinyasr.h SHA-256 mismatch: expected ${TINYASR_HEADER_SHA256}, got ${LOCAL_HEADER_SHA}" >&2
  exit 1
fi
if [ "${LOCAL_LOCK_SHA}" != "${TINYASR_CARGO_LOCK_SHA256}" ]; then
  echo "Local Cargo.lock SHA-256 mismatch: expected ${TINYASR_CARGO_LOCK_SHA256}, got ${LOCAL_LOCK_SHA}" >&2
  exit 1
fi
if [ "${LOCAL_MAP_SHA}" != "${TINYASR_MODULEMAP_SHA256}" ]; then
  echo "Local module.modulemap SHA-256 mismatch: expected ${TINYASR_MODULEMAP_SHA256}, got ${LOCAL_MAP_SHA}" >&2
  exit 1
fi

RUSTC_VERSION="$(rustc --version)"
echo "Using ${RUSTC_VERSION}"
if [ "${TINYASR_ALLOW_UNPINNED_RUST:-0}" != "1" ]; then
  if ! printf '%s\n' "${RUSTC_VERSION}" | grep -Fq "rustc ${TINYASR_RUST_TOOLCHAIN} "; then
    echo "Expected pinned Rust toolchain ${TINYASR_RUST_TOOLCHAIN}, got: ${RUSTC_VERSION}" >&2
    exit 1
  fi
fi

mkdir -p "${WORK_DIR}"
SRC_DIR="${WORK_DIR}/src"
HEADERS_STAGE="${WORK_DIR}/headers"

START_SECONDS="$(date +%s)"

if [ ! -d "${SRC_DIR}/.git" ]; then
  rm -rf "${SRC_DIR}"
  git init "${SRC_DIR}" >/dev/null
  git -C "${SRC_DIR}" remote add origin "${TINYASR_REPO}"
fi

if [ "$(git -C "${SRC_DIR}" rev-parse HEAD 2>/dev/null || true)" != "${TINYASR_COMMIT}" ]; then
  git -C "${SRC_DIR}" fetch --depth 1 origin "${TINYASR_COMMIT}"
  git -C "${SRC_DIR}" checkout --force "${TINYASR_COMMIT}"
fi

RESOLVED_COMMIT="$(git -C "${SRC_DIR}" rev-parse HEAD)"
if [ "${RESOLVED_COMMIT}" != "${TINYASR_COMMIT}" ]; then
  echo "Checked out commit ${RESOLVED_COMMIT} does not match pinned ${TINYASR_COMMIT}" >&2
  exit 1
fi

UPSTREAM_HEADER_SHA="$(sha256_file "${SRC_DIR}/include/tinyasr.h")"
if [ "${UPSTREAM_HEADER_SHA}" != "${TINYASR_HEADER_SHA256}" ]; then
  echo "Upstream tinyasr.h SHA-256 mismatch: expected ${TINYASR_HEADER_SHA256}, got ${UPSTREAM_HEADER_SHA}" >&2
  exit 1
fi
cmp -s "${SRC_DIR}/include/tinyasr.h" "${PINNED_DIR}/tinyasr.h"

cp "${PINNED_DIR}/Cargo.lock" "${SRC_DIR}/Cargo.lock"

export MACOSX_DEPLOYMENT_TARGET="${TINYASR_MACOS_DEPLOYMENT_TARGET}"
export SDKROOT="$(xcrun -sdk macosx --show-sdk-path)"
SDK_BUILD="$(xcrun -sdk macosx --show-sdk-build-version)"
echo "Building tinyasr (${TINYASR_COMMIT}) for ${TINYASR_TARGET}, features=${TINYASR_FEATURES}, minos=${MACOSX_DEPLOYMENT_TARGET}, sdk=${SDK_BUILD}"

(
  cd "${SRC_DIR}"
  cargo build \
    --release \
    --locked \
    --target "${TINYASR_TARGET}" \
    --features "${TINYASR_FEATURES}"
)

LIB_PATH="${SRC_DIR}/target/${TINYASR_TARGET}/release/libtinyasr.a"
verify_library_symbols_and_arch "${LIB_PATH}"

rm -rf "${HEADERS_STAGE}"
mkdir -p "${HEADERS_STAGE}"
cp "${PINNED_DIR}/tinyasr.h" "${HEADERS_STAGE}/tinyasr.h"
cp "${PINNED_DIR}/module.modulemap" "${HEADERS_STAGE}/module.modulemap"

mkdir -p "$(dirname "${OUTPUT_XCFRAMEWORK}")"
rm -rf "${OUTPUT_XCFRAMEWORK}"
xcodebuild -create-xcframework \
  -library "${LIB_PATH}" \
  -headers "${HEADERS_STAGE}" \
  -output "${OUTPUT_XCFRAMEWORK}"

verify_xcframework "${OUTPUT_XCFRAMEWORK}"

END_SECONDS="$(date +%s)"
ELAPSED="$((END_SECONDS - START_SECONDS))"
echo "CTinyASR.xcframework built and verified in ${ELAPSED}s."
