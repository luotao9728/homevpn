#!/usr/bin/env bash
# Tests for the TLS (wstunnel) wrapping mode.
#
# Verifies the part that matters and can be tested without a real TLS peer:
# that client configs switch between plain WireGuard and the wrapped profile
# correctly, that the MTU is lowered, and that the helper layer reports the
# mode. The wstunnel binary itself is stubbed.
set -uo pipefail

REPO="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0
# IMPORTANT: these helpers are prefixed because lib.sh (sourced below) defines
# its own ok()/warn()/die(). Redefining ok() after sourcing it silently replaced
# the test counter with the logger, which made every run report "passed: 0".
t_ok() { PASS=$((PASS+1)); printf '  \033[1;32mok\033[0m   %s\n' "$1"; }
t_no() { FAIL=$((FAIL+1)); printf '  \033[1;31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }
eq()   { if [ "$2" = "$3" ]; then t_ok "$1"; else t_no "$1" "want [$2] got [$3]"; fi; }
# No pipe into grep: a pipeline would run the counters in a subshell.
has()  { if grep -q "$2" <<< "$3"; then t_ok "$1"; else t_no "$1" "no /$2/"; fi; }
hasnt(){ if grep -q "$2" <<< "$3"; then t_no "$1" "found /$2/"; else t_ok "$1"; fi; }
section() { printf '\n\033[1;36m%s\033[0m\n' "$1"; }

export HV_STATE_DIR="$WORK/state"
export HV_ETC_DIR="$WORK/etc"
export HV_ENV_FILE="$WORK/etc/homevpn.env"
export INSTALL_DIR="$WORK/opt"
mkdir -p "$HV_STATE_DIR" "$HV_ETC_DIR" "$INSTALL_DIR/scripts"

cp "${REPO}/scripts/lib.sh" "${INSTALL_DIR}/scripts/lib.sh"
# shellcheck disable=SC1091
. "${INSTALL_DIR}/scripts/lib.sh"
set +e

render() {
  ( render_client_config phone "PRIV=" "10.66.66.2" "SPUB=" "PSK=" "203.0.113.7" 6066 "1.1.1.1" )
}

# ---------------------------------------------------------------------------
section "1. Plain mode (no tls.env)"
# ---------------------------------------------------------------------------
out="$(render)"
has   "MTU keeps the configured 1420"        '^MTU = 1420$'                  "$out"
has   "Endpoint is the public address"       '^Endpoint = 203\.0\.113\.7:6066$' "$out"
hasnt "no wstunnel instructions"             'wstunnel'                     "$out"
hasnt "no loopback endpoint"                 '127\.0\.0\.1'                 "$out"

# ---------------------------------------------------------------------------
section "2. TLS mode"
# ---------------------------------------------------------------------------
cat > "$HV_ETC_DIR/tls.env" <<'EOF'
HV_TLS_ENABLED=1
HV_TLS_PORT=443
HV_TLS_INNER_UDP=51820
HV_TLS_SNI=www.example.com
HV_TLS_PATH=secrettoken
HV_TLS_CERT=/etc/homevpn/tls/cert.pem
HV_TLS_KEY=/etc/homevpn/tls/key.pem
HV_TLS_MTU=1280
EOF
out="$(render)"
has   "MTU is lowered to 1280"               '^MTU = 1280$'                 "$out"
has   "Endpoint points at the local client"  '^Endpoint = 127\.0\.0\.1:1270$' "$out"
has   "comments explain the wstunnel step"   'wstunnel client'              "$out"
has   "the wss URL uses the TLS port"        'wss://203\.0\.113\.7:443'     "$out"
has   "SNI override is carried over"         'tls-sni-override www\.example\.com' "$out"
has   "the secret path prefix is carried"    'path-prefix secrettoken'      "$out"
has   "the local UDP listener is 1270"       'udp://1270:127\.0\.0\.1:51820' "$out"
hasnt "the public WireGuard port is gone"    '6066'                         "$out"

# The profile must still be a valid WireGuard config.
has   "still has [Interface]"                '^\[Interface\]$'              "$out"
has   "still has [Peer]"                     '^\[Peer\]$'                   "$out"
has   "still has the private key"            '^PrivateKey = PRIV=$'         "$out"
has   "still has the preshared key"          '^PresharedKey = PSK=$'        "$out"

# ---------------------------------------------------------------------------
section "3. TLS mode edge cases"
# ---------------------------------------------------------------------------
cat > "$HV_ETC_DIR/tls.env" <<'EOF'
HV_TLS_ENABLED=1
HV_TLS_PORT=8443
HV_TLS_MTU=
EOF
out="$(render)"
has "empty HV_TLS_MTU falls back to HV_MTU" '^MTU = 1420$'                 "$out"
has "a custom TLS port is honoured"         'wss://203\.0\.113\.7:8443'   "$out"
hasnt "no SNI line when none is set"        'tls-sni-override'            "$out"

# A disabled tls.env must behave exactly like plain mode.
cat > "$HV_ETC_DIR/tls.env" <<'EOF'
HV_TLS_ENABLED=0
HV_TLS_PORT=443
HV_TLS_MTU=1280
EOF
out="$(render)"
has "HV_TLS_ENABLED=0 means plain mode"     '^Endpoint = 203\.0\.113\.7:6066$' "$out"
has "and keeps the normal MTU"              '^MTU = 1420$'                "$out"

# ---------------------------------------------------------------------------
section "4. Port collision detection"
# ---------------------------------------------------------------------------
# tls-tunnel.sh must refuse to start on a port that is already bound, instead
# of letting systemd loop on EADDRINUSE.
if grep -q 'already in use by another program' "${REPO}/scripts/tls-tunnel.sh"; then
  ok "setup refuses a port that is already taken"
else
  bad "setup refuses a port that is already taken"
fi

# ---------------------------------------------------------------------------
section "5. wstunnel installer safety"
# ---------------------------------------------------------------------------
ws="${REPO}/scripts/install-wstunnel.sh"
if grep -q 'sha256sum -c' "$ws"; then ok "verifies the release checksum"; else bad "verifies the release checksum"; fi
if grep -q 'refusing to install' "$ws"; then ok "aborts on a checksum mismatch"; else bad "aborts on a checksum mismatch"; fi
if grep -q 'aarch64|arm64' "$ws"; then ok "maps arm64 correctly"; else bad "maps arm64 correctly"; fi
if grep -q 'install -m 0755' "$ws"; then ok "installs with a fixed mode"; else bad "installs with a fixed mode"; fi

# ---------------------------------------------------------------------------
section "6. wstunnel unit hardening"
# ---------------------------------------------------------------------------
tt="${REPO}/scripts/tls-tunnel.sh"
has "server is restricted to the local WireGuard socket" 'restrict-to 127\.0\.0\.1' "$(cat "$tt")"
has "runs as a dynamic user"          'DynamicUser=yes'              "$(cat "$tt")"
has "only needs CAP_NET_BIND_SERVICE" 'CAP_NET_BIND_SERVICE'         "$(cat "$tt")"
has "inner WireGuard port is blocked from outside" 'iifname != "lo" drop'    "$(cat "$tt")"
has "an iptables fallback also blocks it"          '! -i lo -j DROP'         "$(cat "$tt")"
has "teardown restores the public port" 'restore_wg_public'          "$(cat "$tt")"

# ---------------------------------------------------------------------------
section "7. BBR detection"
# ---------------------------------------------------------------------------
ins="$(cat "${REPO}/install.sh")"
has "checks tcp_available_congestion_control" 'tcp_available_congestion_control' "$ins"
has "does not blindly write bbr"              'BBR_AVAILABLE'                    "$ins"
has "reports the effective congestion control" 'Congestion control:'             "$ins"
if printf '%s' "$ins" | grep -q 'net.ipv4.tcp_congestion_control = bbr$'; then
  bad "no unconditional bbr line"
else
  ok "no unconditional bbr line"
fi

# ---------------------------------------------------------------------------
printf '\n=====================================\n'
printf '  passed: %d   failed: %d\n' "$PASS" "$FAIL"
printf '=====================================\n\n'
[ "$FAIL" -eq 0 ]
