#!/usr/bin/env bash
# HomeVPN - TLS tunnel (wstunnel) server-side management.
#
# Why this exists
# ---------------
# Plain WireGuard on a fixed UDP port is easy to fingerprint: the handshake is
# a 148-byte UDP packet with a fixed shape, and a sustained UDP flow to one
# foreign IP is exactly what DPI looks for. Wrapping it in TLS + WebSocket makes
# the connection indistinguishable from an ordinary HTTPS session at the
# transport layer, so there is nothing distinctive to match on.
#
# Architecture (server side)
# --------------------------
#
#   client --TLS/WebSocket :443--> wstunnel server (localhost)
#                                        |
#                                        v  UDP 127.0.0.1:51820
#                                   WireGuard wg0 (unchanged)
#
# WireGuard keeps its own key exchange and encryption end to end; wstunnel only
# changes the outer transport. The inner WireGuard listener is moved to a
# loopback-only port so it is no longer reachable from the internet directly.
#
# Usage:
#   tls-tunnel.sh setup [--port 443] [--cert f --key f]
#   tls-tunnel.sh status
#   tls-tunnel.sh teardown
#   tls-tunnel.sh client-config <name>
set -uo pipefail

SELF_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$(cd -P "${SELF_DIR}/.." && pwd)}"
export INSTALL_DIR

# shellcheck source=lib.sh
. "${SELF_DIR}/lib.sh"
load_env
: "${_c_reset:=}" "${_c_red:=}" "${_c_grn:=}" "${_c_yel:=}" "${_c_blu:=}" "${_c_dim:=}"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

TLS_ENV="${HV_ETC_DIR}/tls.env"
TLS_CERT_DIR="${HV_ETC_DIR}/tls"
WS_BIN="/usr/local/bin/wstunnel"
WS_UNIT="homevpn-tunnel"
# Where wstunnel listens for WireGuard's UDP once it is wrapped. Loopback only:
# nothing outside this machine may reach the raw WireGuard port any more.
WG_INNER_PORT=51820
# The MTU the *client* uses inside the tunnel. TLS + WebSocket + TCP headers add
# roughly 80-100 bytes on top of WireGuard's own 60-80, so 1280 is the safe
# default: it is the IPv6 minimum MTU, which every path is required to carry.
INNER_MTU_DEFAULT=1280

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
tls_enabled() { [ -f "$TLS_ENV" ] && grep -q '^HV_TLS_ENABLED=1' "$TLS_ENV" 2>/dev/null; }

tls_get() {
  # tls_get KEY DEFAULT
  local key="$1" def="${2:-}"
  [ -r "$TLS_ENV" ] || { printf '%s' "$def"; return; }
  local v
  v="$(sed -n "s/^${key}=//p" "$TLS_ENV" | head -1 | sed 's/^"//; s/"$//')"
  printf '%s' "${v:-$def}"
}

save_tls_env() {
  install -d -m 0755 "$HV_ETC_DIR"
  local tmp="${TLS_ENV}.tmp.$$"
  ( umask 077; cat > "$tmp" <<EOF
# HomeVPN TLS tunnel (wstunnel) configuration
# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ).
HV_TLS_ENABLED=1
# Public TCP port the wstunnel server listens on (clients dial this).
HV_TLS_PORT=$(tls_get HV_TLS_PORT 443)
# Loopback UDP port where wstunnel hands traffic to WireGuard.
HV_TLS_INNER_UDP=${WG_INNER_PORT}
# SNI the client presents. Should be a domain that looks ordinary.
HV_TLS_SNI=$(tls_get HV_TLS_SNI "")
# Secret path prefix: lets the public 443 reject scanners that do not know it.
HV_TLS_PATH=$(tls_get HV_TLS_PATH "")
# Certificate files. Empty means "use wstunnel's embedded self-signed cert".
HV_TLS_CERT=$(tls_get HV_TLS_CERT "")
HV_TLS_KEY=$(tls_get HV_TLS_KEY "")
# WireGuard MTU for clients behind the TLS wrapper.
HV_TLS_MTU=$(tls_get HV_TLS_MTU "$INNER_MTU_DEFAULT")
EOF
  )
  chmod 0600 "$tmp"
  mv -f "$tmp" "$TLS_ENV"
}

rand_token() { head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 28; }

# ---------------------------------------------------------------------------
# Certificate
# ---------------------------------------------------------------------------
# A self-signed certificate is fine here for one specific reason: the client is
# configured with --tls-verify-certificate off (wstunnel's default), because
# the certificate only provides camouflage, not authentication. Authentication
# comes from WireGuard's own key exchange and from the secret path prefix.
# Anyone intercepting still cannot join the tunnel without the WireGuard keys.
make_selfsigned() {
  local cn="$1" outdir="$2"
  install -d -m 0700 "$outdir"
  have_cmd openssl || die "openssl is required to create a certificate."

  local days=3650
  openssl req -x509 -newkey rsa:2048 -sha256 -days "$days" -nodes \
    -keyout "${outdir}/key.pem" -out "${outdir}/cert.pem" \
    -subj "/CN=${cn}" \
    -addext "subjectAltName=DNS:${cn}" \
    -addext "basicConstraints=critical,CA:FALSE" \
    -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
    -addext "extendedKeyUsage=serverAuth" \
    >/dev/null 2>&1 || die "openssl could not create the certificate."
  chmod 0600 "${outdir}/key.pem" "${outdir}/cert.pem"
}

# ---------------------------------------------------------------------------
# WireGuard: move the listener to loopback so only wstunnel can reach it
# ---------------------------------------------------------------------------
WG_CONF="$(wg_conf_path)"

# Pull the original public port out of wg0.conf.
wg_public_port() {
  local p
  p="$(sed -n 's/^[[:space:]]*ListenPort[[:space:]]*=[[:space:]]*//p' "$WG_CONF" 2>/dev/null | head -1 | tr -d '[:space:]')"
  printf '%s' "${p:-${HV_LISTEN_PORT:-6066}}"
}

# The UDP port WireGuard currently listens on (inner port when TLS is on).
wg_effective_port() {
  if tls_enabled; then printf '%s' "${WG_INNER_PORT}"; else wg_public_port; fi
}

# Rewrite wg0.conf so WireGuard binds 127.0.0.1:<inner> only.
# `wg-quick` has no "bind address" keyword, so this is done with PostUp/PreDown
# plus changing ListenPort. The original port is remembered in /etc/homevpn.
set_wg_inner() {
  local public_port inner="$WG_INNER_PORT"
  public_port="$(wg_public_port)"

  # Remember the original so teardown can restore it.
  install -d -m 0755 "$HV_ETC_DIR"
  [ -f "${HV_ETC_DIR}/wg-public-port" ] || printf '%s\n' "$public_port" > "${HV_ETC_DIR}/wg-public-port"

  # Keep a pristine copy the first time we touch the file.
  [ -f "${WG_CONF}.homevpn-orig" ] || cp -a "$WG_CONF" "${WG_CONF}.homevpn-orig"

  # ListenPort is what wg-quick writes into the kernel's listen socket.
  sed -i "s/^[[:space:]]*ListenPort[[:space:]]*=.*/ListenPort = ${inner}/" "$WG_CONF"

  # WireGuard listens on all addresses by default. Restrict it to loopback by
  # having wg-quick remove the any-address binding and rely on the loopback
  # one. `wg set` cannot change the bind address after the fact, so instead we
  # add a firewall rule that drops the inner port on non-loopback interfaces.
  # That is simpler and survives well; see harden_wg_inner().
  :
}

# Firewall: make sure the inner WireGuard port is unreachable from outside.
harden_wg_inner() {
  local inner="$WG_INNER_PORT"
  # Prefer nftables (Raspberry Pi OS 13 / Debian 13 default).
  if have_cmd nft && nft list ruleset >/dev/null 2>&1; then
    nft list table inet homevpn-guard >/dev/null 2>&1 || {
      nft add table inet homevpn-guard 2>/dev/null || true
      nft add chain inet homevpn-guard input \
        '{ type filter hook input priority -5; policy accept; }' 2>/dev/null || true
      nft add rule inet homevpn-guard input udp dport "$inner" \
        iifname != "lo" drop 2>/dev/null || true
    }
    return 0
  fi
  if have_cmd iptables; then
    iptables -C INPUT -p udp --dport "$inner" ! -i lo -j DROP 2>/dev/null || \
      iptables -A INPUT -p udp --dport "$inner" ! -i lo -j DROP 2>/dev/null || true
    return 0
  fi
  warn "No firewall tool available; the inner WireGuard port is still bound locally by policy only."
}

unharden_wg_inner() {
  local inner="$WG_INNER_PORT"
  if have_cmd nft && nft list ruleset >/dev/null 2>&1; then
    nft delete table inet homevpn-guard 2>/dev/null || true
  fi
  if have_cmd iptables; then
    iptables -D INPUT -p udp --dport "$inner" ! -i lo -j DROP 2>/dev/null || true
  fi
}

restore_wg_public() {
  local orig="${HV_ETC_DIR}/wg-public-port"
  local port
  port="$(cat "$orig" 2>/dev/null || echo "${HV_LISTEN_PORT:-6066}")"
  if [ -f "$WG_CONF" ]; then
    sed -i "s/^[[:space:]]*ListenPort[[:space:]]*=.*/ListenPort = ${port}/" "$WG_CONF"
  fi
  rm -f "$orig"
}

# ---------------------------------------------------------------------------
# wstunnel service
# ---------------------------------------------------------------------------
write_ws_unit() {
  local port sni path cert key
  port="$(tls_get HV_TLS_PORT 443)"
  sni="$(tls_get HV_TLS_SNI "")"
  path="$(tls_get HV_TLS_PATH "")"
  cert="$(tls_get HV_TLS_CERT "")"
  key="$(tls_get HV_TLS_KEY "")"

  local extra=""
  [ -n "$cert" ] && [ -n "$key" ] && extra="--tls-certificate ${cert} --tls-private-key ${key}"
  [ -n "$path" ] && extra="${extra} --restrict-http-upgrade-path-prefix ${path}"

  cat > /etc/systemd/system/${WS_UNIT}.service <<EOF
[Unit]
Description=HomeVPN TLS tunnel (wstunnel on TCP ${port})
Documentation=https://github.com/luotao9728/homevpn
After=network-online.target homevpn@${HV_IFACE}.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
# wstunnel only forwards; it needs no privileges beyond an unprivileged port
# when running on 443 as root. Drop to a dedicated dynamic user anyway so the
# listener cannot be used to touch the filesystem.
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

# Terminate TLS and forward to WireGuard on loopback only.
# --restrict-to keeps this from being an open relay: even with a valid path
# prefix, clients may only reach the local WireGuard socket.
ExecStart=${WS_BIN} server wss://0.0.0.0:${port} \\
    --restrict-to 127.0.0.1:${WG_INNER_PORT} \\
    --log-lvl INFO ${extra}

Restart=always
RestartSec=3s

# Sandbox
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native

MemoryMax=96M
Nice=5
CPUWeight=60

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 /etc/systemd/system/${WS_UNIT}.service
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_setup() {
  local port=443 cert="" key="" sni="" inner_mtu="$INNER_MTU_DEFAULT"
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)   port="${2:?}"; shift 2 ;;
      --port=*) port="${1#*=}"; shift ;;
      --cert)   cert="${2:?}"; shift 2 ;;
      --cert=*) cert="${1#*=}"; shift ;;
      --key)    key="${2:?}"; shift 2 ;;
      --key=*)  key="${1#*=}"; shift ;;
      --sni)    sni="${2:?}"; shift 2 ;;
      --sni=*)  sni="${1#*=}"; shift ;;
      --mtu)    inner_mtu="${2:?}"; shift 2 ;;
      --mtu=*)  inner_mtu="${1#*=}"; shift ;;
      *)        die "Unknown option: $1" ;;
    esac
  done

  [ "$(id -u)" -eq 0 ] || die "Run as root."

  case "$port" in ''|*[!0-9]*) die "--port must be numeric" ;; esac
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "--port must be 1-65535"
  [ -x "$WS_BIN" ] || die "wstunnel is not installed. Run scripts/install-wstunnel.sh first."
  [ -f "$WG_CONF" ] || die "Missing ${WG_CONF}; run ./install.sh first."

  # Values from a previous setup that should survive a re-run. The port and
  # SNI come from the command line/defaults, so only these need carrying over.
  local old_path old_cert old_key old_mtu
  old_path="$(tls_get HV_TLS_PATH "")"
  old_cert="$(tls_get HV_TLS_CERT "")"
  old_key="$(tls_get HV_TLS_KEY "")"
  old_mtu="$(tls_get HV_TLS_MTU "$INNER_MTU_DEFAULT")"

  # Refuse to start on a port something else already holds. Port 443 is the
  # whole point of this exercise and it is very often taken (a webserver, a
  # Home Assistant, a reverse proxy), so fail with a useful message instead of
  # letting systemd loop on "address already in use".
  if have_cmd ss; then
    local holder
    holder="$(ss -ltnp 2>/dev/null | awk -v p=":${port}\$" '$4 ~ p {print; exit}')"
    if [ -n "$holder" ] && ! printf '%s' "$holder" | grep -q 'wstunnel'; then
      err "TCP port ${port} is already in use by another program:"
      printf '  %s\n' "$holder"
      die "Free it, or pick another port: sudo hvctl tls enable --port 8443"
    fi
  fi

  # --- certificate ---------------------------------------------------------
  if [ -z "$cert" ] || [ -z "$key" ]; then
    if [ -n "$old_cert" ] && [ -f "$old_cert" ]; then
      cert="$old_cert"; key="$old_key"
      dim "  Reusing the existing certificate"
    else
      install -d -m 0700 "$TLS_CERT_DIR"
      local cn="${sni:-$(detect_public_ipv4 || echo homevpn.local)}"
      log "Generating a self-signed certificate for ${cn}"
      make_selfsigned "$cn" "$TLS_CERT_DIR"
      cert="${TLS_CERT_DIR}/cert.pem"
      key="${TLS_CERT_DIR}/key.pem"
      ok "Certificate written to ${TLS_CERT_DIR}"
    fi
  else
    [ -r "$cert" ] || die "Certificate not readable: $cert"
    [ -r "$key" ]  || die "Private key not readable: $key"
  fi

  # --- remember settings ---------------------------------------------------
  # Write through a temporary env so save_tls_env picks the new values up.
  install -d -m 0755 "$HV_ETC_DIR"
  {
    printf 'HV_TLS_PORT=%s\n' "$port"
    printf 'HV_TLS_SNI=%s\n'  "$sni"
    printf 'HV_TLS_PATH=%s\n' "${old_path:-$(rand_token)}"
    printf 'HV_TLS_CERT=%s\n' "$cert"
    printf 'HV_TLS_KEY=%s\n'  "$key"
    printf 'HV_TLS_MTU=%s\n'  "${inner_mtu:-$old_mtu}"
  } > "$TLS_ENV"
  chmod 0600 "$TLS_ENV"
  save_tls_env
  ok "Saved ${TLS_ENV}"

  # --- move WireGuard to loopback -----------------------------------------
  log "Moving WireGuard to the loopback inner port ${WG_INNER_PORT}"
  set_wg_inner
  harden_wg_inner
  if wg_is_up; then
    log "Restarting the tunnel with the new listen port"
    systemctl restart "homevpn@${HV_IFACE}" || warn "Tunnel restart reported an error"
    sleep 1
  fi

  # --- start wstunnel ------------------------------------------------------
  write_ws_unit
  systemctl daemon-reload
  systemctl enable --now "$WS_UNIT" >/dev/null 2>&1 || true
  systemctl restart "$WS_UNIT"
  sleep 1
  if systemctl is-active --quiet "$WS_UNIT"; then
    ok "wstunnel is listening on TCP ${port}"
  else
    err "wstunnel failed to start:"
    journalctl -u "$WS_UNIT" -n 20 --no-pager || true
    return 1
  fi

  printf '\n'
  ok "TLS tunnel enabled"
  printf '  Public      : TCP %s/udp? no - TCP %s (HTTPS/WebSocket)\n' "$port" "$port"
  printf '  Inner       : WireGuard on 127.0.0.1:%s/udp\n' "$WG_INNER_PORT"
  printf '  Client MTU  : %s\n' "$(tls_get HV_TLS_MTU)"
  printf '  Path prefix : %s\n' "$(tls_get HV_TLS_PATH)"
  printf '\n'
  printf '  \033[1mRouter:\033[0m forward TCP %s to this Pi (in addition to, or instead of,\n' "$port"
  printf '  the old UDP %s rule). Once clients are switched over you can remove\n' "$(wg_public_port)"
  printf '  the UDP forward - that is the point of this change.\n'
  printf '\n'
}

cmd_status() {
  printf '\nHomeVPN TLS tunnel\n==================\n'
  if ! tls_enabled; then
    printf 'State     : disabled (plain WireGuard on UDP %s)\n' "$(wg_public_port)"
    printf '\nEnable with: sudo hvctl tls enable\n\n'
    return 1
  fi
  printf 'State     : enabled\n'
  printf 'Public    : TCP %s (HTTPS/WebSocket via wstunnel)\n' "$(tls_get HV_TLS_PORT 443)"
  printf 'Inner     : UDP 127.0.0.1:%s (WireGuard)\n' "$WG_INNER_PORT"
  printf 'Client MTU: %s\n' "$(tls_get HV_TLS_MTU)"
  printf 'SNI       : %s\n' "$(tls_get HV_TLS_SNI "(none - uses endpoint host)")"
  printf 'Path      : %s\n' "$(tls_get HV_TLS_PATH "(none)")"
  printf 'Cert      : %s\n' "$(tls_get HV_TLS_CERT "(embedded)")"
  local st
  st="$(systemctl is-active "$WS_UNIT" 2>/dev/null || echo unknown)"
  printf 'Service   : %s\n' "$st"
  if have_cmd ss; then
    printf 'Listening : %s\n' \
      "$(ss -ltn 2>/dev/null | awk -v p="$(tls_get HV_TLS_PORT 443)" 'NR>1 && $4 ~ (":" p "$") {print $4; exit}' || true)"
  fi
  printf '\n'
}

cmd_teardown() {
  [ "$(id -u)" -eq 0 ] || die "Run as root."
  tls_enabled || { warn "TLS tunnel is not enabled."; return 0; }

  systemctl disable --now "$WS_UNIT" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${WS_UNIT}.service"
  systemctl daemon-reload

  unharden_wg_inner
  log "Restoring WireGuard's public UDP port"
  restore_wg_public
  if wg_is_up; then
    systemctl restart "homevpn@${HV_IFACE}" >/dev/null 2>&1 || true
    sleep 1
  fi

  rm -f "$TLS_ENV"
  ok "TLS tunnel disabled; WireGuard listens on UDP $(wg_public_port) again"
  dim "  Certificates were kept in ${TLS_CERT_DIR}"
  dim "  Update client configs: sudo hvctl remove-client <name> && sudo hvctl add-client <name>"
}

# Print the two commands a client has to run.
cmd_client_config() {
  local name="${1:-}"
  [ -n "$name" ] || die "Usage: tls-tunnel.sh client-config <name>"

  local port sni path mtu endpoint
  port="$(tls_get HV_TLS_PORT 443)"
  sni="$(tls_get HV_TLS_SNI "")"
  path="$(tls_get HV_TLS_PATH "")"
  mtu="$(tls_get HV_TLS_MTU "$INNER_MTU_DEFAULT")"
  endpoint="${HV_ENDPOINT:-$(detect_public_ipv4 || true)}"
  [ -n "$endpoint" ] || die "No endpoint known; set one with: sudo hvctl set-endpoint <host>"

  printf '# 1) Start the local wstunnel client (keep it running)\n'
  printf 'wstunnel client -L "udp://%s:127.0.0.1:%s?timeout_sec=0"' 1270 "$WG_INNER_PORT"
  [ -n "$sni" ]  && printf ' \\\n    --tls-sni-override %s' "$sni"
  [ -n "$path" ] && printf ' \\\n    --http-upgrade-path-prefix %s' "$path"
  printf ' \\\n    wss://%s:%s\n\n' "$endpoint" "$port"

  printf '# 2) Use this WireGuard config (Endpoint points at the local client)\n'
  printf '#    MTU is reduced to %s to absorb TLS + WebSocket + TCP overhead.\n\n' "$mtu"
}

# ---------------------------------------------------------------------------
main() {
  local op="${1:-status}"
  [ $# -gt 0 ] && shift || true
  case "$op" in
    setup)          cmd_setup "$@" ;;
    status)         cmd_status "$@" ;;
    teardown)       cmd_teardown "$@" ;;
    client-config)  cmd_client_config "$@" ;;
    *)
      cat <<'EOF'
usage: tls-tunnel.sh <command>

  setup [--port 443] [--sni DOMAIN] [--cert F --key F] [--mtu N]
      Wrap WireGuard in a TLS/WebSocket tunnel and start wstunnel.
  status
      Show whether the TLS tunnel is on and where it listens.
  teardown
      Stop the tunnel and put WireGuard back on its public UDP port.
EOF
      exit 2 ;;
  esac
}

main "$@"
