#!/usr/bin/env bash
# HomeVPN - install / update the wstunnel binary.
#
# wstunnel wraps WireGuard's UDP in a TLS + WebSocket stream, so what crosses
# the border looks like ordinary HTTPS on port 443 instead of WireGuard's
# distinctive UDP handshake. It is a single static Rust binary with no runtime
# dependencies, which is why it is used here rather than a heavier stack.
#
# Usage:
#   install-wstunnel.sh [--version v11.1.0] [--force]
#
# The binary lands in /usr/local/bin/wstunnel and is verified against the
# release's checksums.txt before it is moved into place.
set -euo pipefail

SELF_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$(cd -P "${SELF_DIR}/.." && pwd)}"
# shellcheck source=lib.sh
. "${SELF_DIR}/lib.sh"
load_env
: "${_c_reset:=}" "${_c_red:=}" "${_c_grn:=}" "${_c_yel:=}" "${_c_blu:=}" "${_c_dim:=}"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

TARGET="/usr/local/bin/wstunnel"
PINNED_VERSION="v11.1.0"
WANT_VERSION="$PINNED_VERSION"
FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --version) WANT_VERSION="${2:?--version needs a value}"; shift 2 ;;
    --version=*) WANT_VERSION="${1#*=}"; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help)
      printf 'usage: %s [--version vX.Y.Z] [--force]\n' "${0##*/}"
      exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Run as root (the installer calls this for you)."
have_cmd curl || die "curl is required."
have_cmd tar || die "tar is required."

# Already installed and current?
if [ "$FORCE" -eq 0 ] && [ -x "$TARGET" ]; then
  have_ver="$("$TARGET" --version 2>/dev/null | head -1 || true)"
  case "$have_ver" in
    *"${WANT_VERSION#v}"*)
      ok "wstunnel ${WANT_VERSION} is already installed"
      exit 0
      ;;
  esac
  dim "  Installed wstunnel is: ${have_ver:-unknown}; installing ${WANT_VERSION}"
fi

# --- pick the right asset for this machine ---------------------------------
case "$(uname -m)" in
  aarch64|arm64)  ARCH="arm64" ;;
  armv7l)         ARCH="armv7" ;;
  armv6l)         ARCH="armv6" ;;
  x86_64|amd64)   ARCH="amd64" ;;
  i386|i686)      ARCH="386" ;;
  *)              die "Unsupported architecture: $(uname -m)" ;;
esac

VER_NUM="${WANT_VERSION#v}"
ASSET="wstunnel_${VER_NUM}_linux_${ARCH}.tar.gz"
BASE="https://github.com/erebe/wstunnel/releases/download/${WANT_VERSION}"

log "Installing wstunnel ${WANT_VERSION} (linux/${ARCH})"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
chmod 0755 "$TMP"

log "Downloading ${ASSET}"
curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 \
     -o "${TMP}/${ASSET}" "${BASE}/${ASSET}" \
  || die "Download failed. Check connectivity, or fetch it manually:
         ${BASE}/${ASSET}"

# --- verify the checksum ----------------------------------------------------
# A silently corrupted or swapped binary would run as root, so verify when the
# release publishes checksums. Failure to fetch them is only a warning.
if curl -fsSL --retry 2 --connect-timeout 10 -o "${TMP}/checksums.txt" \
        "${BASE}/checksums.txt" 2>/dev/null; then
  if ( cd "$TMP" && grep -q " ${ASSET}\$" checksums.txt 2>/dev/null ); then
    if ( cd "$TMP" && sha256sum -c --ignore-missing checksums.txt >/dev/null 2>&1 ); then
      ok "Checksum verified"
    else
      die "Checksum mismatch for ${ASSET} - refusing to install."
    fi
  else
    warn "checksums.txt does not list ${ASSET}; skipping verification"
  fi
else
  warn "Could not download checksums.txt; skipping verification"
fi

log "Extracting"
tar -xzf "${TMP}/${ASSET}" -C "$TMP" || die "Could not extract ${ASSET}"
BIN="$TMP/wstunnel"
if [ ! -f "$BIN" ]; then
  # Some releases nest it in a directory; find it.
  BIN="$(find "$TMP" -maxdepth 2 -type f -name wstunnel | head -1 || true)"
fi
[ -n "$BIN" ] && [ -f "$BIN" ] || die "The archive did not contain a wstunnel binary."

install -m 0755 "$BIN" "${TARGET}.new"
mv -f "${TARGET}.new" "$TARGET"
ok "Installed ${TARGET} ($("$TARGET" --version 2>/dev/null | head -1 || echo unknown))"
