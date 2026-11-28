#!/usr/bin/env bash
# HomeVPN diagnostics: answers "why doesn't my tunnel work?".
#
#   sudo hvctl doctor
#   sudo ./scripts/doctor.sh
#
# Exit code 0 = all good, 1 = at least one hard failure.
set -euo pipefail

SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SELF_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-$(cd -P "${SELF_DIR}/.." && pwd)}"
export INSTALL_DIR

# shellcheck source=lib.sh
. "${SELF_DIR}/lib.sh"
load_env

# Colour codes are defined in lib.sh; declare them so shellcheck sees them.
: "${_c_reset:=}" "${_c_red:=}" "${_c_grn:=}" "${_c_yel:=}" "${_c_blu:=}" "${_c_dim:=}"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

FAIL=0
check_ok()   { printf '%s %s\n' "${_c_grn}[  pass ]${_c_reset}" "$1"; }
check_fail() { printf '%s %s\n' "${_c_red}[  FAIL ]${_c_reset}" "$1"; FAIL=$((FAIL + 1)); [ -n "${2:-}" ] && printf '         hint: %s\n' "$2"; }
check_warn() { printf '%s %s\n' "${_c_yel}[  warn ]${_c_reset}" "$1"; [ -n "${2:-}" ] && printf '         hint: %s\n' "$2"; }
section()    { printf '\n%s\n' "${_c_blu}${1}${_c_reset}"; }

printf '\n%s\n' "${_c_blu}HomeVPN doctor${_c_reset} - ${PRETTY_NAME:-Linux} $(uname -m), kernel $(uname -r)"

# ---------------------------------------------------------------------------
section "1. Software"
if have_cmd wg; then check_ok "wireguard-tools present ($(wg --version 2>/dev/null | head -1))"
else check_fail "wireguard-tools missing" "sudo apt-get install -y wireguard-tools"; fi

if have_cmd wg-quick; then check_ok "wg-quick present"; else check_fail "wg-quick missing" "sudo apt-get install -y wireguard-tools"; fi

if lsmod 2>/dev/null | grep -q '^wireguard'; then
  check_ok "wireguard kernel module loaded"
elif modinfo wireguard >/dev/null 2>&1; then
  check_fail "wireguard module available but not loaded" "sudo modprobe wireguard"
elif zgrep -q 'CONFIG_WIREGUARD=y' "/proc/config.gz" 2>/dev/null; then
  check_ok "wireguard built into the kernel"
else
  check_warn "cannot confirm the wireguard kernel module" "Raspberry Pi OS 6.6+ ships it; run: sudo apt full-upgrade && sudo reboot"
fi

if [ -f "$HV_ENV_FILE" ]; then check_ok "config file ${HV_ENV_FILE}"; else check_fail "no ${HV_ENV_FILE}" "run ./install.sh"; fi
if [ -f "$(wg_conf_path)" ]; then check_ok "tunnel config $(wg_conf_path)"; else check_fail "no $(wg_conf_path)" "run ./install.sh"; fi

# ---------------------------------------------------------------------------
section "2. Service and interface"
if systemctl is-active --quiet "homevpn@${HV_IFACE}"; then
  check_ok "systemd unit homevpn@${HV_IFACE} is active"
else
  check_fail "unit homevpn@${HV_IFACE} is not active" "sudo journalctl -u homevpn@${HV_IFACE} -n 50 --no-pager"
fi

if wg_is_up; then
  check_ok "interface ${HV_IFACE} is up (pubkey $(wg_pubkey))"
else
  check_fail "interface ${HV_IFACE} is down" "sudo hvctl start"
fi

if systemctl is-enabled --quiet "homevpn@${HV_IFACE}" 2>/dev/null; then
  check_ok "starts automatically at boot"
else
  check_warn "not enabled at boot" "sudo systemctl enable homevpn@${HV_IFACE}"
fi

# ---------------------------------------------------------------------------
section "3. Routing / NAT"
if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1" ]; then
  check_ok "net.ipv4.ip_forward = 1"
else
  check_fail "IP forwarding is disabled" "sudo sysctl -w net.ipv4.ip_forward=1"
fi

nat_found=0
if have_cmd nft && nft list ruleset 2>/dev/null | grep -qi masquerade; then nat_found=1; fi
if have_cmd iptables && iptables -t nat -S 2>/dev/null | grep -qi masquerade; then nat_found=1; fi
if [ "$nat_found" = "1" ]; then
  check_ok "masquerade/NAT rule present"
else
  check_fail "no masquerade rule found" "sudo hvctl restart (PostUp recreates it)"
fi

listen_port="${HV_LISTEN_PORT:-6066}"
if have_cmd ss && ss -lun 2>/dev/null | grep -qE "[:.]${listen_port}\b"; then
  check_ok "UDP port ${listen_port} is listening"
else
  check_fail "nothing is listening on UDP ${listen_port}" "check ListenPort in $(wg_conf_path)"
fi

# ---------------------------------------------------------------------------
section "4. Network / public reachability"
lan_iface="$(detect_lan_iface || true)"
lan_ip="$(detect_lan_ip "${lan_iface:-}" || true)"
public_ip="$(detect_public_ipv4 || true)"

printf '         LAN interface : %s\n' "${lan_iface:-unknown}"
printf '         LAN address   : %s\n' "${lan_ip:-unknown}"
printf '         Public IPv4   : %s\n' "${public_ip:-not detected}"
printf '         Endpoint      : %s:%s/udp\n' "${HV_ENDPOINT:-<auto>}" "$listen_port"

if [ -z "$public_ip" ]; then
  check_warn "could not detect the public IPv4" "no internet access, or HTTPS egress is filtered"
elif is_private_ipv4 "$public_ip"; then
  check_fail "public IPv4 is in a private/CGNAT range (${public_ip})" \
    "port forwarding cannot work behind CGNAT; see docs/02-tailscale-fallback.md"
else
  check_ok "public IPv4 is routable (${public_ip})"
  if [ -n "${HV_ENDPOINT:-}" ] && is_ipv4 "$HV_ENDPOINT" && [ "$HV_ENDPOINT" != "$public_ip" ]; then
    check_warn "configured endpoint (${HV_ENDPOINT}) != detected public IP (${public_ip})" \
      "fix with: sudo hvctl set-endpoint ${public_ip}, then regenerate clients"
  fi
fi

if have_cmd ufw && ufw status 2>/dev/null | grep -qi '^Status: active'; then
  if ufw status 2>/dev/null | grep -q "${listen_port}/udp"; then
    check_ok "ufw allows ${listen_port}/udp"
  else
    check_fail "ufw is active but does not allow ${listen_port}/udp" "sudo ufw allow ${listen_port}/udp"
  fi
fi

# ---------------------------------------------------------------------------
section "5. Peers"
if wg_is_up; then
  peer_count="$(wg show "$HV_IFACE" peers | wc -l)"
  hs_count="$(wg show "$HV_IFACE" latest-handshakes | awk '$2 > 0' | wc -l)"
  if [ "$peer_count" -eq 0 ]; then
    check_warn "no clients configured yet" "sudo hvctl add-client phone"
  else
    check_ok "${peer_count} client(s) configured, ${hs_count} with a handshake"
    if [ "$hs_count" -eq 0 ]; then
      check_warn "no client has ever connected" \
        "router must forward UDP ${listen_port} to ${lan_ip:-this Pi}; also check the client's Endpoint"
    fi
    while IFS=$'\t' read -r pk hs; do
      [ -n "${pk:-}" ] || continue
      if [ "${hs:-0}" -le 0 ]; then
        printf '         %s... never connected\n' "${pk:0:12}"
      else
        printf '         %s... last handshake %s\n' "${pk:0:12}" "$(rel_time "$hs")"
      fi
    done < <(wg show "$HV_IFACE" latest-handshakes)
  fi
fi

# ---------------------------------------------------------------------------
section "6. Port forwarding (needs an outside checker)"
if [ -n "$public_ip" ] && ! is_private_ipv4 "$public_ip"; then
  if have_cmd curl; then
    # A UDP port cannot be probed without a cooperating peer; the honest
    # check is "is the port open on the router", which we cannot see from
    # inside. Report the exact command for the user instead.
    check_warn "UDP reachability cannot be tested from inside your LAN" \
      "run on the Pi: sudo hvctl watch   (shows handshakes as clients connect)"
    printf '         Or from a phone on mobile data:\n'
    printf '           nc -uzv %s %s\n' "$public_ip" "$listen_port"
  fi
else
  check_warn "skipping the port-forward check (no routable public IP detected)"
fi

# ---------------------------------------------------------------------------
section "7. Resource footprint"
mem="$(systemctl show -p MemoryCurrent --value "homevpn@${HV_IFACE}" 2>/dev/null || true)"
case "$mem" in ''|*[!0-9]*) mem=0 ;; esac
if [ "$mem" -gt 0 ]; then
  printf '         service RSS   : %s\n' "$(human_bytes "$mem")"
else
  printf '         service RSS   : n/a (kernel WireGuard keeps state in-kernel)\n'
fi
printf '         tunnel iface  : %s\n' "$(ip -br addr show "$HV_IFACE" 2>/dev/null | tr -s ' ' || echo 'down')"
printf '         table size    : %s\n' "$(wg show "$HV_IFACE" dump 2>/dev/null | wc -l) peer row(s)"

# ---------------------------------------------------------------------------
printf '\n'
if [ "$FAIL" -eq 0 ]; then
  printf '%s\n\n' "${_c_grn}All checks passed.${_c_reset}"
  exit 0
fi
printf '%s\n\n' "${_c_red}${FAIL} check(s) failed - see the hints above.${_c_reset}"
exit 1
