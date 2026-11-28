#!/usr/bin/env bash
# HomeVPN web panel - privileged bridge.
#
# This is the ONLY script the unprivileged web server is allowed to run as
# root (see the sudoers drop-in written by install.sh). It exposes a fixed,
# strictly validated set of operations and prints plain tab-separated text
# that homevpn-web.py parses. Deliberately no JSON here: every quoting bug in
# shell-generated JSON is a potential injection, and the record format below
# contains nothing that needs escaping.
#
# Usage (root only, via sudo -n):
#   web-helper.sh status
#   web-helper.sh list
#   web-helper.sh add <name> [dns]
#   web-helper.sh remove <name>
#   web-helper.sh conf <name>
#
# Exit codes: 0 ok, 2 usage/validation error, 3 not permitted, 1 runtime error.
set -uo pipefail

SELF_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$(cd -P "${SELF_DIR}/.." && pwd)}"
export INSTALL_DIR

# shellcheck source=lib.sh
. "${SELF_DIR}/lib.sh"
load_env
: "${_c_reset:=}" "${_c_red:=}" "${_c_grn:=}" "${_c_yel:=}" "${_c_blu:=}" "${_c_dim:=}"

# Keep any inherited PATH in front (so a test harness can shadow wg(8) and
# systemctl with stubs) but always fall back to the system directories. In
# production sudo's env_reset replaces PATH with secure_path anyway.
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Only root may use this helper. sudoers already enforces it; this is defence
# in depth in case the file is ever made setuid by mistake.
[ "$(id -u)" -eq 0 ] || { printf 'not permitted\n' >&2; exit 3; }

usage() {
  printf 'usage: web-helper.sh status|list|add|remove|conf ...\n' >&2
  exit 2
}

# Client names are the only user-controlled argument that reaches a shell
# command, so they get the same rule hvctl applies. No slashes, no dots
# sequences, no leading dash: this cannot escape /etc/wireguard/clients.
valid_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]]
}

# ---------------------------------------------------------------------------
# status - one key=value per line
# ---------------------------------------------------------------------------
op_status() {
  local up="no" total_rx=0 total_tx=0 peers=0 live=0
  local spub="" pubip="" mem=0 svc="unknown" ifaddr="" dump=""

  if wg_is_up; then
    up="yes"
    spub="$(wg_pubkey 2>/dev/null || true)"
    ifaddr="$(ip -4 -o addr show dev "$HV_IFACE" 2>/dev/null | awk 'NR==1{split($4,a,"/"); print a[1]}' || true)"
    # Capture first, then iterate: feeding a process substitution straight into
    # a while-loop makes a non-zero exit from wg(8) abort the whole function
    # under `set -e`/`pipefail`, producing an empty status report.
    #
    # `wg show dump` prints the INTERFACE as its first line (private key,
    # public key, listen port, fwmark) and one line per peer after that, so the
    # header must be skipped or every count is off by one.
    dump="$(wg show "$HV_IFACE" dump 2>/dev/null || true)"
    if [ -n "$dump" ]; then
      while IFS=$'\t' read -r _pk _ep _psk _aips hs rx tx _rest; do
        [ -n "${_pk:-}" ] || continue
        peers=$((peers + 1))
        case "${rx:-0}" in ''|*[!0-9]*) rx=0 ;; esac
        case "${tx:-0}" in ''|*[!0-9]*) tx=0 ;; esac
        total_rx=$((total_rx + rx))
        total_tx=$((total_tx + tx))
        if [ "${hs:-0}" -gt 0 ] 2>/dev/null; then live=$((live + 1)); fi
      done < <(printf '%s\n' "$dump" | tail -n +2)
    fi
  fi

  svc="$(systemctl is-active "homevpn@${HV_IFACE}" 2>/dev/null || echo unknown)"
  svc="${svc:-unknown}"

  # Memory accounting is deliberately reported in two parts.
  #
  # homevpn@.service is Type=oneshot: it runs `wg-quick up`, then exits. There
  # is no resident userspace process, so MemoryCurrent is "[not set]" - the
  # tunnel's real state (keys, peer table, queues, crypto) lives in the kernel.
  # Reporting a bare "0" or "n/a" hides that distinction, so send both numbers:
  #   mem        = userspace cgroup RSS, or "" when the unit has no processes
  #   kernel_mem = RSS of the kernel's wireguard module references, best effort
  mem="$(systemctl show -p MemoryCurrent --value "homevpn@${HV_IFACE}" 2>/dev/null || true)"
  mem_state="ok"
  case "$mem" in
    ''|'[not set]') mem=""; mem_state="no-process" ;;
    *[!0-9]*)       mem=""; mem_state="unavailable" ;;
  esac

  # Kernel-side footprint: the wireguard module's own code+data size.
  # On Raspberry Pi OS 6.6+ it is built into the kernel (no /sys/module entry
  # until the first interface comes up, and no separate size), so report the
  # core size when it is a loadable module and leave it empty when built in.
  # We deliberately do NOT substitute whole-system Slab numbers here: they
  # have nothing to do with this tunnel and would be actively misleading.
  kernel_mem=""
  if [ -r /sys/module/wireguard/coresize ]; then
    kernel_mem="$(cat /sys/module/wireguard/coresize 2>/dev/null || true)"
    case "$kernel_mem" in ''|*[!0-9]*) kernel_mem="" ;; esac
  fi

  pubip="$(detect_public_ipv4 2>/dev/null || true)"

  # TLS tunnel state, if the optional wstunnel layer is set up.
  local tls_on="no" tls_port=0 tls_inner=0
  local tls_env="${HV_ETC_DIR}/tls.env"
  if [ -r "$tls_env" ] && grep -q '^HV_TLS_ENABLED=1' "$tls_env" 2>/dev/null; then
    tls_on="yes"
    tls_port="$(sed -n 's/^HV_TLS_PORT=//p' "$tls_env" | head -1 | tr -d '"')"
    tls_inner="$(sed -n 's/^HV_TLS_INNER_UDP=//p' "$tls_env" | head -1 | tr -d '"')"
    case "$tls_port"  in ''|*[!0-9]*) tls_port=0 ;; esac
    case "$tls_inner" in ''|*[!0-9]*) tls_inner=0 ;; esac
  fi

  local ver
  ver="$(cat "${INSTALL_DIR}/VERSION" 2>/dev/null || echo dev)"

  printf 'version=%s\n'   "${ver:-dev}"
  printf 'iface=%s\n'     "$HV_IFACE"
  printf 'up=%s\n'        "$up"
  printf 'service=%s\n'   "$svc"
  printf 'listen_port=%s\n' "${HV_LISTEN_PORT:-6066}"
  printf 'endpoint=%s\n'  "${HV_ENDPOINT:-}"
  printf 'tunnel_net=%s\n' "$HV_LAN_CIDR"
  printf 'tunnel_addr=%s\n' "$ifaddr"
  printf 'server_pub=%s\n' "$spub"
  printf 'public_ip=%s\n'  "$pubip"
  printf 'peers=%s\n'      "$peers"
  printf 'active=%s\n'     "$live"
  printf 'rx=%s\n'         "$total_rx"
  printf 'tx=%s\n'         "$total_tx"
  printf 'mem=%s\n'        "$mem"
  printf 'mem_state=%s\n'  "$mem_state"
  printf 'kernel_mem=%s\n' "$kernel_mem"
  printf 'tls=%s\n'        "$tls_on"
  printf 'tls_port=%s\n'   "$tls_port"
  printf 'tls_inner=%s\n'  "$tls_inner"
  printf 'mtu=%s\n'        "$HV_MTU"
  printf 'allowed_ips=%s\n' "$HV_ALLOWED_IPS"
  printf 'client_dns=%s\n' "${HV_CLIENT_DNS:-}"
}

# ---------------------------------------------------------------------------
# list - one client per line:
#   name <TAB> ip <TAB> pubkey <TAB> handshake <TAB> rx <TAB> tx <TAB> endpoint <TAB> created
# ---------------------------------------------------------------------------
op_list() {
  [ -s "$HV_CLIENTS_FILE" ] || return 0

  # Live state from the kernel, keyed by public key. Captured before the loop
  # for the same reason as op_status.
  declare -A HS=() RX=() TX=() EP=()
  local dump=""
  if wg_is_up; then
    dump="$(wg show "$HV_IFACE" dump 2>/dev/null || true)"
    if [ -n "$dump" ]; then
      while IFS=$'\t' read -r pk ep _psk _aips hs rx tx _rest; do
        [ -n "${pk:-}" ] || continue
        HS["$pk"]="${hs:-0}"; RX["$pk"]="${rx:-0}"; TX["$pk"]="${tx:-0}"
        EP["$pk"]="${ep:-}"
        # The interface header line is skipped by the tail below.
      done < <(printf '%s\n' "$dump" | tail -n +2)
    fi
  fi

  local name pub ip created
  while IFS=$'\t' read -r name pub ip created; do
    [ -n "${name:-}" ] || continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$name" "$ip" "$pub" \
      "${HS[$pub]:-0}" "${RX[$pub]:-0}" "${TX[$pub]:-0}" \
      "${EP[$pub]:-}" "${created:-}"
  done < "$HV_CLIENTS_FILE"
}

# ---------------------------------------------------------------------------
# conf - print the stored client configuration (root-readable only)
# ---------------------------------------------------------------------------
op_conf() {
  local name="${1:-}"
  valid_name "$name" || { printf 'invalid client name\n' >&2; exit 2; }
  local f="${HV_CLIENT_DIR}/${name}.conf"
  [ -r "$f" ] || { printf 'no such client\n' >&2; exit 2; }
  cat "$f"
}

# ---------------------------------------------------------------------------
# add - create a client, print "OK <ip>" then the config after a marker
# ---------------------------------------------------------------------------
op_add() {
  local name="${1:-}" dns="${2:-}"
  valid_name "$name" || { printf 'invalid client name\n' >&2; exit 2; }
  [ -z "$dns" ] || is_ipv4 "$dns" || { printf 'invalid dns\n' >&2; exit 2; }

  local out rc
  if [ -n "$dns" ]; then
    out="$("${INSTALL_DIR}/scripts/hvctl.sh" add-client "$name" --dns "$dns" 2>&1)"; rc=$?
  else
    out="$("${INSTALL_DIR}/scripts/hvctl.sh" add-client "$name" 2>&1)"; rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    # Surface hvctl's message without the colour codes.
    printf '%s\n' "$out" | sed -e 's/\x1b\[[0-9;]*m//g' | tail -n 3 >&2
    exit 1
  fi

  local f="${HV_CLIENT_DIR}/${name}.conf"
  [ -r "$f" ] || { printf 'client config missing\n' >&2; exit 1; }

  local ip
  ip="$(awk -F'\t' -v n="$name" '$1==n {print $3; exit}' "$HV_CLIENTS_FILE")"
  printf 'OK\t%s\n' "$ip"
  printf -- '---CONF---\n'
  cat "$f"
}

# ---------------------------------------------------------------------------
# remove - revoke a client
# ---------------------------------------------------------------------------
op_remove() {
  local name="${1:-}"
  valid_name "$name" || { printf 'invalid client name\n' >&2; exit 2; }

  local out rc
  out="$("${INSTALL_DIR}/scripts/hvctl.sh" remove-client "$name" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" | sed -e 's/\x1b\[[0-9;]*m//g' | tail -n 3 >&2
    exit 1
  fi
  printf 'OK\n'
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
op="${1:-}"
[ $# -gt 0 ] && shift || true

case "$op" in
  status) op_status ;;
  list)   op_list ;;
  conf)   op_conf "$@" ;;
  add)    op_add "$@" ;;
  remove) op_remove "$@" ;;
  *)      usage ;;
esac
