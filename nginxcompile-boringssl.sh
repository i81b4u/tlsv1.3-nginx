#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Build nginx with QUIC + BoringSSL
# -----------------------------------------------------------------------------
#
# NOTE:
# For QUIC + BoringSSL:
# - DO NOT use --with-openssl
# - BoringSSL must be prebuilt and linked explicitly
# See: https://nginx.org/en/docs/quic.html

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

TLS_BACKEND="boringssl"

# BoringSSL 0.20261208.0 snapshot
BORINGSSL_REF="${BORINGSSL_REF:-0.20261208.0}"

BORINGSSL_SHA1_PATCH="$SCRIPT_DIR/patches/boringssl-disable-sha1-signatures.patch"
FORTIFY_SOURCE="${FORTIFY_SOURCE:-3}"

# Check the BoringSSL-specific build options.
require_tls_cmds() {
  [[ "$FORTIFY_SOURCE" =~ ^[0-3]$ ]] || die "FORTIFY_SOURCE must be an integer from 0 to 3: $FORTIFY_SOURCE"
}

# Fetch the selected BoringSSL source tree used for this build.
fetch_tls_source() {
  clone_source boringssl https://github.com/google/boringssl.git "$BORINGSSL_REF" 0
}

# Build BoringSSL's crypto and ssl libraries, then nginx links against them
# explicitly through add_tls_configure_args().
build_tls() {
  log "Building BoringSSL"
  cd "$BUILD_ROOT/boringssl"

  apply_patch_file "BoringSSL SHA-1 signature policy patch" "$BORINGSSL_SHA1_PATCH"

  # CMake can drive either generator. Only libcrypto and libssl are needed
  # for nginx, and disabling shared libraries keeps the result self-contained.
  local generator="Unix Makefiles"
  if command -v ninja >/dev/null; then
    generator=Ninja
  fi

  run_logged boringssl-cmake \
    cmake -G "$generator" \
      -DCMAKE_BUILD_TYPE=Release \
      -DBUILD_SHARED_LIBS=OFF \
      -B "$BUILD_ROOT/boringssl/build" \
      -S "$BUILD_ROOT/boringssl"

  run_logged boringssl-build \
    cmake --build "$BUILD_ROOT/boringssl/build" --parallel "$JOBS" --target crypto ssl
}

# Add compiler and linker options that make nginx use the prebuilt BoringSSL
# headers and libraries. BoringSSL is not passed through --with-openssl.
add_tls_configure_args() {
  CONFIGURE_ARGS+=(
    --with-cc=gcc
    --with-cc-opt="-g -O3 -flto=auto -ffat-lto-objects -fstack-protector-strong -Wformat -Werror=format-security -Wp,-D_FORTIFY_SOURCE=$FORTIFY_SOURCE -fPIC -I$BUILD_ROOT/boringssl/include -x c"
    --with-ld-opt="-Wl,-Bsymbolic-functions -flto=auto -ffat-lto-objects -Wl,-z,relro -Wl,-z,now -Wl,--as-needed -pie -L$BUILD_ROOT/boringssl/build -lstdc++"
  )
}

# The common script provides argument parsing, source setup, nginx configure,
# build, install, verification, and final permissions handling.
source "$SCRIPT_DIR/nginx-build-common.sh"

main "$@"
