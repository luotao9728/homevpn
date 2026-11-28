#!/usr/bin/env bash
# HomeVPN installer for Raspberry Pi OS / Debian / Ubuntu.
#
#   sudo ./install.sh                 # install, keep any existing config
#   sudo ./install.sh --yes           # unattended, accept all defaults
#   sudo ./install.sh --port 6066 --endpoint 203.0.113.7
#   sudo ./install.sh --reset-config  # regenerate config + keys from scratch
#
# Safety guarantees:
#   * /etc/homevpn/homevpn.env and /etc/wireguard/wg0.conf are never
#     overwritten unless you pass --reset-config (a timestamped backup is
#     taken either way);
#   * no firewall rules are touched without your consent;
#   * no other WireGuard interface or service is modified;
#   * re-running is safe and is the upgrade path.
set -euo pipefail

# --- locate the repository (works through symlinks) -------------------------
SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
REPO_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-/opt/homevpn}"
HV_VERSION="$(cat "${REPO_DIR}/VERSION" 2>/dev/null || echo unknown)"

# shellcheck source=scripts/lib.sh
. "${REPO_DIR}/scripts/lib.sh"

# Colour codes are defined in lib.sh; declare them so shellcheck sees them.
: "${_c_reset:=}" "${_c_red:=}" "${_c_grn:=}" "${_c_yel:=}" "${_c_blu:=}" "${_c_dim:=}"

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
PORT="$HV_DEFAULT_PORT"
ENDPOINT=""
LAN_CIDR="$HV_DEFAULT_LAN_CIDR"
CLIENT_DNS="__unset__"
MTU=""
RESET_CONFIG=0
DO_FIREWALL="ask"     # ask | 1 | 0
DO_START=1
SKIP_APT=0
PUBLIC_IP=""
ENABLE_WEB="ask"      # ask | 1 | 0
WEB_PORT="6067"
WEB_USER="admin"
WEB_PASSWORD=""

usage() {
  cat <<'EOF'
HomeVPN installer

Usage: sudo ./install.sh [options]

  --port <udp>        WireGuard listen port              (default 6066)
  --endpoint <host>   Public IPv4 or DNS name clients dial
  --lan-cidr <cidr>   Tunnel network, must be /24        (default 10.66.66.0/24)
  --client-dns <ip>   DNS pushed to clients              (default 1.1.1.1)
                      pass "" to push no DNS at all
  --mtu <n>           WireGuard MTU                      (default 1420)
  --reset-config      Regenerate the env file and wg0.conf (rotates server key)
  --open-firewall     Open the UDP port without asking
  --no-firewall       Never touch firewall rules
  --with-web          Install the web admin panel without asking
  --no-web            Do not install the web admin panel
  --web-port <tcp>    Web panel HTTP port                (default 6067)
  --web-user <name>   Web panel username                 (default admin)
  --web-password <pw> Web panel password (default: generated)
  --skip-apt          Assume packages are already installed
  --no-start          Install files only, do not start the service
  -y, --yes           Answer "yes" to every prompt (unattended install)
  -h, --help          This help

Re-running the installer upgrades the scripts and leaves keys, clients and
your edited configuration untouched.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port)          PORT="${2:?--port needs a value}"; shift 2 ;;
    --port=*)        PORT="${1#*=}"; shift ;;
    --endpoint)      ENDPOINT="${2:?--endpoint needs a value}"; shift 2 ;;
    --endpoint=*)    ENDPOINT="${1#*=}"; shift ;;
    --lan-cidr)      LAN_CIDR="${2:?--lan-cidr needs a value}"; shift 2 ;;
    --lan-cidr=*)    LAN_CIDR="${1#*=}"; shift ;;
    --client-dns)    CLIENT_DNS="${2-}"; shift 2 ;;
    --client-dns=*)  CLIENT_DNS="${1#*=}"; shift ;;
    --mtu)           MTU="${2:?--mtu needs a value}"; shift 2 ;;
    --mtu=*)         MTU="${1#*=}"; shift ;;
    --reset-config)  RESET_CONFIG=1; shift ;;
    --with-web)      ENABLE_WEB=1; shift ;;
    --no-web)        ENABLE_WEB=0; shift ;;
    --web-port)      WEB_PORT="${2:?--web-port needs a value}"; shift 2 ;;
    --web-port=*)    WEB_PORT="${1#*=}"; shift ;;
    --web-user)      WEB_USER="${2:?--web-user needs a value}"; shift 2 ;;
    --web-user=*)    WEB_USER="${1#*=}"; shift ;;
    --web-password)  WEB_PASSWORD="${2-}"; shift 2 ;;
    --web-password=*) WEB_PASSWORD="${1#*=}"; shift ;;
    --open-firewall) DO_FIREWALL=1; shift ;;
    --no-firewall)   DO_FIREWALL=0; shift ;;
    --skip-apt)      SKIP_APT=1; shift ;;
    --no-start)      DO_START=0; shift ;;
    -y|--yes)        HV_ASSUME_YES=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               die "Unknown option: $1  (see --help)" ;;
  esac
done

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
printf '\n'
printf '  %sHomeVPN installer %s%s\n' "$_c_blu" "$HV_VERSION" "$_c_reset"
printf '  ============================\n\n'

[ "$(id -u)" -eq 0 ] || die "Run as root:  sudo ./install.sh  (or: sudo bash install.sh)"
[ -d /run/systemd/system ] || die "systemd not found. This installer targets Raspberry Pi OS / Debian / Ubuntu."
have_cmd ip || die "iproute2 is missing: sudo apt-get install -y iproute2"
have_cmd awk || die "awk is missing (should be part of the base system)"

. /etc/os-release 2>/dev/null || true
log "Host: ${PRETTY_NAME:-unknown Linux} $(uname -m), kernel $(uname -r)"
if is_raspberry_pi; then
  log "Board: $(tr -d '\0' < /proc/device-tree/model)"
fi

case "$PORT" in ''|*[!0-9]*) die "--port must be numeric (got '${PORT}')" ;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "--port must be between 1 and 65535"
case "$MTU" in
  '') : ;;
  *[!0-9]*) die "--mtu must be numeric (got '${MTU}')" ;;
  *) [ "$MTU" -ge 1280 ] && [ "$MTU" -le 1500 ] || die "--mtu must be 1280-1500" ;;
esac
net_prefix "$LAN_CIDR" >/dev/null   # validates the /24 requirement

# ---------------------------------------------------------------------------
# Packages
# ---------------------------------------------------------------------------
need_pkgs=()
have_cmd wg      || need_pkgs+=(wireguard-tools)
have_cmd iptables || have_cmd nft || need_pkgs+=(iptables)
have_cmd curl    || need_pkgs+=(curl)

if [ "${#need_pkgs[@]}" -gt 0 ]; then
  if [ "$SKIP_APT" -eq 1 ]; then
    die "Missing packages (${need_pkgs[*]}) but --skip-apt was given."
  fi
  log "Installing: ${need_pkgs[*]} qrencode"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends "${need_pkgs[@]}" qrencode
  ok "Packages installed"
else
  ok "Required packages already installed"
fi
have_cmd wg || die "wireguard-tools is still missing after apt-get."
have_cmd qrencode || warn "qrencode unavailable - QR codes will be skipped, .conf files still work."

if ! modprobe wireguard 2>/dev/null; then
  warn "Could not load the 'wireguard' kernel module."
  warn "Raspberry Pi OS 6.6+ has it built in; run 'sudo apt full-upgrade && sudo reboot' if the tunnel will not start."
fi

# ---------------------------------------------------------------------------
# Interactive defaults
# ---------------------------------------------------------------------------
if [ -t 0 ] && [ "${HV_ASSUME_YES:-0}" != "1" ]; then
  printf '\n'
  log "Detecting your public IPv4 ..."
  PUBLIC_IP="$(detect_public_ipv4 || true)"
  if [ -n "$PUBLIC_IP" ]; then
    ok "Looks like ${PUBLIC_IP}"
    ENDPOINT="$(prompt_default "Endpoint that clients dial" "${ENDPOINT:-$PUBLIC_IP}")"
  else
    warn "Could not auto-detect a public IPv4 (offline, or behind CGNAT)."
    ENDPOINT="$(prompt_default "Public IPv4 or hostname for clients" "$ENDPOINT")"
  fi
  PORT="$(prompt_default "WireGuard UDP port (router forward target)" "$PORT")"
  if [ "$CLIENT_DNS" = "__unset__" ]; then
    CLIENT_DNS="$(prompt_default "DNS pushed to clients (empty for none)" "1.1.1.1")"
  fi
fi

if [ -z "$ENDPOINT" ] && [ -n "$PUBLIC_IP" ]; then
  ENDPOINT="$PUBLIC_IP"
fi
if [ -n "$ENDPOINT" ] && ! is_ipv4 "$ENDPOINT"; then
  log "Endpoint is a hostname: ${ENDPOINT}"
fi

# ---------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------
log "Installing into ${INSTALL_DIR}"
install -d -m 0755 "$INSTALL_DIR" \
                   "${INSTALL_DIR}/scripts" \
                   "${INSTALL_DIR}/config" \
                   "${INSTALL_DIR}/systemd" \
                   "${INSTALL_DIR}/docs" \
                   "${INSTALL_DIR}/web"

install -m 0755 "${REPO_DIR}/scripts/lib.sh"         "${INSTALL_DIR}/scripts/lib.sh"
install -m 0755 "${REPO_DIR}/scripts/hvctl.sh"       "${INSTALL_DIR}/scripts/hvctl.sh"
install -m 0755 "${REPO_DIR}/scripts/doctor.sh"      "${INSTALL_DIR}/scripts/doctor.sh"
install -m 0755 "${REPO_DIR}/scripts/web-helper.sh"  "${INSTALL_DIR}/scripts/web-helper.sh"
install -m 0755 "${REPO_DIR}/scripts/tls-tunnel.sh"  "${INSTALL_DIR}/scripts/tls-tunnel.sh"
install -m 0755 "${REPO_DIR}/scripts/install-wstunnel.sh" "${INSTALL_DIR}/scripts/install-wstunnel.sh"
install -m 0755 "${REPO_DIR}/web/homevpn-web.py"     "${INSTALL_DIR}/web/homevpn-web.py"
install -m 0644 "${REPO_DIR}/web/index.html"         "${INSTALL_DIR}/web/index.html"
install -m 0644 "${REPO_DIR}/config/homevpn.env.example" "${INSTALL_DIR}/config/homevpn.env.example"
install -m 0644 "${REPO_DIR}/systemd/homevpn@.service"   "${INSTALL_DIR}/systemd/homevpn@.service"
install -m 0644 "${REPO_DIR}/systemd/homevpn-web.service" "${INSTALL_DIR}/systemd/homevpn-web.service"
install -m 0644 "${REPO_DIR}/VERSION"                    "${INSTALL_DIR}/VERSION"

# Keep the repo around so 'hvctl update' (git pull) works from the checkout.
if [ -d "${REPO_DIR}/.git" ] && [ "$REPO_DIR" != "$INSTALL_DIR" ]; then
  printf '%s\n' "$REPO_DIR" > "${INSTALL_DIR}/.repo-path"
fi

ln -sfn "${INSTALL_DIR}/scripts/hvctl.sh" /usr/local/bin/hvctl
ok "Installed /usr/local/bin/hvctl"

install -m 0644 "${REPO_DIR}/systemd/homevpn@.service" /etc/systemd/system/homevpn@.service
systemctl daemon-reload
ok "Installed systemd unit homevpn@.service"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
install -d -m 0755 "$HV_ETC_DIR"
install -d -m 0700 "$HV_STATE_DIR"

if [ -f "$HV_ENV_FILE" ] && [ "$RESET_CONFIG" -eq 0 ]; then
  load_env
  ok "Keeping existing ${HV_ENV_FILE}"
  log "  port=${HV_LISTEN_PORT}  endpoint=${HV_ENDPOINT:-<auto>}  cidr=${HV_LAN_CIDR}"
  printf '  (Changing these? Press Ctrl-C and re-run with --reset-config,\n'
  printf '   or edit %s and run: sudo hvctl restart)\n' "$HV_ENV_FILE"
else
  if [ -f "$HV_ENV_FILE" ]; then
    cp -a "$HV_ENV_FILE" "${HV_ENV_FILE}.bak.$(date +%Y%m%d%H%M%S)"
    warn "Backed up the previous env file"
  fi
  HV_ENDPOINT="$ENDPOINT"
  HV_LISTEN_PORT="$PORT"
  HV_LAN_CIDR="$LAN_CIDR"
  HV_IFACE="wg0"
  [ -n "$MTU" ] && HV_MTU="$MTU"
  if [ "$CLIENT_DNS" != "__unset__" ]; then HV_CLIENT_DNS="$CLIENT_DNS"; fi
  save_env
  ok "Wrote ${HV_ENV_FILE}"
fi
load_env

# ---------------------------------------------------------------------------
# Server key + wg0.conf
# ---------------------------------------------------------------------------
SERVER_CONF="$(wg_conf_path)"

if [ -f "$SERVER_CONF" ] && [ "$RESET_CONFIG" -eq 0 ]; then
  ok "Keeping existing ${SERVER_CONF} and its server key"
else
  if [ -f "$SERVER_CONF" ]; then
    cp -a "$SERVER_CONF" "${SERVER_CONF}.bak.$(date +%Y%m%d%H%M%S)"
    warn "Backed up the previous ${SERVER_CONF}"
  fi

  log "Generating the server keypair"
  ( umask 077; gen_private_key > "$HV_KEY_FILE" )
  chmod 600 "$HV_KEY_FILE"
  SPUB="$(pub_from_priv "$(cat "$HV_KEY_FILE")")"

  PREFIX="$(net_prefix "$HV_LAN_CIDR")"
  LAN_IFACE="$(detect_lan_iface || true)"
  [ -n "$LAN_IFACE" ] || LAN_IFACE="eth0"
  log "NAT egress interface: ${LAN_IFACE}"

  if have_cmd nft && nft list ruleset >/dev/null 2>&1; then FW="nft"; else FW="iptables"; fi

  {
    cat <<EOF
# HomeVPN server configuration
# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ) by install.sh ${HV_VERSION}
#
# Managed by hvctl. Edit by hand if you must, but prefer:
#   sudo hvctl add-client <name>       (adds a peer + writes its .conf)
#   sudo hvctl remove-client <name>    (revokes a peer)
#
# Server public key: ${SPUB}

[Interface]
Address = ${PREFIX}.1/24
ListenPort = ${HV_LISTEN_PORT}
PrivateKey = $(cat "$HV_KEY_FILE")
MTU = ${HV_MTU}

# --- NAT: forward tunnel traffic out of ${LAN_IFACE} to the internet --------
EOF
    if [ "$FW" = "nft" ]; then
      cat <<EOF
PostUp   = nft add table inet homevpn 2>/dev/null || true
PostUp   = nft add chain inet homevpn post '{ type nat hook postrouting priority srcnat; policy accept; }' 2>/dev/null || true
PostUp   = nft add rule inet homevpn post ip saddr ${HV_LAN_CIDR} oifname "${LAN_IFACE}" masquerade 2>/dev/null || true
PostUp   = nft add chain inet homevpn fwd '{ type filter hook forward priority filter; policy accept; }' 2>/dev/null || true
PostUp   = nft add rule inet homevpn fwd iifname "${HV_IFACE}" accept 2>/dev/null || true
PostUp   = nft add rule inet homevpn fwd oifname "${HV_IFACE}" ct state established,related accept 2>/dev/null || true
PreDown  = nft delete table inet homevpn 2>/dev/null || true
EOF
    else
      cat <<EOF
PostUp   = iptables -t nat -C POSTROUTING -s ${HV_LAN_CIDR} -o ${LAN_IFACE} -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s ${HV_LAN_CIDR} -o ${LAN_IFACE} -j MASQUERADE
PostUp   = iptables -C FORWARD -i ${HV_IFACE} -j ACCEPT 2>/dev/null || iptables -A FORWARD -i ${HV_IFACE} -j ACCEPT
PostUp   = iptables -C FORWARD -o ${HV_IFACE} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || iptables -A FORWARD -o ${HV_IFACE} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
PreDown  = iptables -t nat -D POSTROUTING -s ${HV_LAN_CIDR} -o ${LAN_IFACE} -j MASQUERADE 2>/dev/null || true
PreDown  = iptables -D FORWARD -i ${HV_IFACE} -j ACCEPT 2>/dev/null || true
PreDown  = iptables -D FORWARD -o ${HV_IFACE} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
EOF
    fi
    printf '\n# --- clients are appended below by: sudo hvctl add-client <name> ---\n'
  } > "$SERVER_CONF"
  chmod 600 "$SERVER_CONF"
  ok "Wrote ${SERVER_CONF} (NAT via ${FW} on ${LAN_IFACE})"
fi

# Derive the server public key now and fail loudly if it cannot be read: an
# empty key here would install "successfully" and then break every later
# 'hvctl add-client' with a confusing error.
SPUB="$(conf_pubkey)"
if [ -z "$SPUB" ] || [ "${#SPUB}" -ne 44 ]; then
  err "Could not derive the server public key from ${SERVER_CONF}."
  err "The PrivateKey line looks malformed. Inspect it with:"
  err "  sudo grep -c '^PrivateKey = ' ${SERVER_CONF}"
  die "Fix or regenerate it with: sudo ./install.sh --reset-config"
fi
printf '%s\n' "$SPUB" > "${HV_STATE_DIR}/homevpn-server.pub"
chmod 644 "${HV_STATE_DIR}/homevpn-server.pub"

# A --reset-config wipes every [Peer] block, so the client registry and the
# stored .conf files no longer match the server. Move them aside instead of
# leaving clients that silently cannot connect.
if [ "$RESET_CONFIG" -eq 1 ] && [ -s "$HV_CLIENTS_FILE" ]; then
  archive="${HV_STATE_DIR}/clients.old.$(date +%Y%m%d%H%M%S)"
  install -d -m 0700 "$archive"
  mv -f "$HV_CLIENTS_FILE" "${archive}/homevpn-clients.tsv"
  [ -d "$HV_CLIENT_DIR" ] && mv -f "$HV_CLIENT_DIR" "${archive}/clients" 2>/dev/null || true
  warn "Existing clients were archived to ${archive}"
  warn "They are no longer valid - recreate them: sudo hvctl add-client <name>"
fi

clients_file_init

# A stale interface left over from a crash would make 'wg-quick up' fail with
# "already exists", so tear it down before (re)starting the service.
if wg_is_up; then
  dim "  Interface ${HV_IFACE} is already up; bringing it down before restart"
  wg-quick down "$HV_IFACE" >/dev/null 2>&1 || ip link del "$HV_IFACE" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Kernel forwarding and congestion control
# ---------------------------------------------------------------------------
log "Enabling IP forwarding"

# BBR makes a large difference on lossy China <-> US paths, but it is only
# available if the kernel has the tcp_bbr module. Writing it unconditionally
# makes `sysctl --system` fail, which used to be swallowed and left the system
# on cubic without anyone noticing. Detect it, load it, and only then ask for it.
BBR_AVAILABLE=0
if modprobe tcp_bbr 2>/dev/null || [ -d /sys/module/tcp_bbr ]; then
  if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    BBR_AVAILABLE=1
  fi
fi
# Also accept a kernel with BBR built in (no module, but the algorithm is listed).
if [ "$BBR_AVAILABLE" -eq 0 ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
  BBR_AVAILABLE=1
fi

if [ "$BBR_AVAILABLE" -eq 1 ]; then
  CC_LINE="net.ipv4.tcp_congestion_control = bbr"
  log "BBR congestion control is available"
else
  CC_LINE=""
  warn "BBR is not available in this kernel; leaving congestion control alone."
  warn "Raspberry Pi OS 6.1+ ships it (CONFIG_TCP_CONG_BBR=m). Run"
  warn "  sudo apt full-upgrade && sudo reboot"
  warn "if you want BBR - it helps a lot on lossy transpacific links."
fi

{
  cat <<'EOF'
# HomeVPN: required to route tunnel traffic to the internet.
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
# fq is the queue discipline BBR is designed to work with.
net.core.default_qdisc = fq
# Helps when a path has an MTU black hole (common on PPPoE / mobile networks).
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
EOF
  [ -n "$CC_LINE" ] && printf '%s\n' "$CC_LINE"
} > /etc/sysctl.d/99-homevpn.conf

if sysctl --system >/dev/null 2>&1; then
  ok "sysctl applied (/etc/sysctl.d/99-homevpn.conf)"
else
  warn "sysctl --system reported an error (harmless under some containers)"
fi
if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1" ]; then
  ok "net.ipv4.ip_forward = 1"
else
  die "IPv4 forwarding could not be enabled. Check 'sysctl net.ipv4.ip_forward'."
fi

# Report what actually took effect rather than what we asked for.
ACTIVE_CC="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)"
ACTIVE_QDISC="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)"
if [ "$BBR_AVAILABLE" -eq 1 ]; then
  if [ "$ACTIVE_CC" = "bbr" ]; then
    ok "Congestion control: bbr (qdisc: ${ACTIVE_QDISC})"
  else
    warn "Asked for bbr but the kernel reports '${ACTIVE_CC}'."
    warn "Check: sysctl net.ipv4.tcp_congestion_control"
  fi
else
  dim "  Congestion control left at '${ACTIVE_CC}' (qdisc: ${ACTIVE_QDISC})"
fi

# ---------------------------------------------------------------------------
# Firewall
# ---------------------------------------------------------------------------
open_firewall() {
  local opened=0
  if have_cmd ufw && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    log "ufw is active - allowing ${HV_LISTEN_PORT}/udp"
    ufw allow "${HV_LISTEN_PORT}/udp" comment 'HomeVPN WireGuard' >/dev/null
    # ufw ships DEFAULT_FORWARD_POLICY=DROP, which would break client NAT.
    if ! grep -qs '^DEFAULT_FORWARD_POLICY="ACCEPT"' /etc/default/ufw; then
      sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw 2>/dev/null || true
      warn 'Set DEFAULT_FORWARD_POLICY="ACCEPT" in /etc/default/ufw (needed for NAT)'
    fi
    opened=1
  fi
  if have_cmd firewall-cmd && systemctl is-active -q firewalld 2>/dev/null; then
    log "firewalld is active - allowing ${HV_LISTEN_PORT}/udp"
    firewall-cmd --permanent --add-port="${HV_LISTEN_PORT}/udp" >/dev/null
    firewall-cmd --permanent --add-masquerade >/dev/null
    firewall-cmd --reload >/dev/null
    opened=1
  fi
  if [ "$opened" -eq 0 ]; then
    dim "  No active ufw/firewalld detected; assuming no host firewall."
  fi
  ok "Firewall step complete"
}

case "$DO_FIREWALL" in
  ask)
    if confirm "Open UDP ${HV_LISTEN_PORT} in the host firewall, if one is active?" y; then
      open_firewall
    else
      dim "  Skipped. If you run ufw later: sudo ufw allow ${HV_LISTEN_PORT}/udp"
    fi
    ;;
  1) open_firewall ;;
  0) dim "  Firewall untouched (--no-firewall)." ;;
esac

# ---------------------------------------------------------------------------
# Reachability preview
# ---------------------------------------------------------------------------
LAN_IFACE="$(detect_lan_iface || true)"
LAN_IP="$(detect_lan_ip "${LAN_IFACE:-}" || true)"
PUBLIC_IP="$(detect_public_ipv4 || true)"
printf '\n'
log "Network summary"
printf '  LAN interface : %s\n' "${LAN_IFACE:-unknown}"
printf '  LAN address   : %s\n' "${LAN_IP:-unknown}"
printf '  Public IPv4   : %s\n' "${PUBLIC_IP:-not detected}"
printf '  Endpoint      : %s:%s/udp\n' "${HV_ENDPOINT:-<auto>}" "$HV_LISTEN_PORT"

if [ -n "$PUBLIC_IP" ] && is_private_ipv4 "$PUBLIC_IP"; then
  warn "The detected public address is private/CGNAT. Port forwarding will NOT work."
  warn "Ask your ISP for a public IPv4, or see docs/02-tailscale-fallback.md."
elif [ -n "$PUBLIC_IP" ] && [ -n "$HV_ENDPOINT" ] && [ "$HV_ENDPOINT" != "$PUBLIC_IP" ] && is_ipv4 "$HV_ENDPOINT"; then
  warn "Endpoint (${HV_ENDPOINT}) differs from the detected public IP (${PUBLIC_IP})."
  warn "Double-check before handing client configs out."
fi

# ---------------------------------------------------------------------------
# Service
# ---------------------------------------------------------------------------
if [ "$DO_START" -eq 1 ]; then
  log "Enabling and starting homevpn@${HV_IFACE}"
  systemctl enable "homevpn@${HV_IFACE}" >/dev/null 2>&1 || true
  systemctl restart "homevpn@${HV_IFACE}"
  sleep 1
  if wg_is_up; then
    ok "Interface ${HV_IFACE} is up"
  else
    err "The tunnel failed to start."
    printf '\n--- journalctl -u homevpn@%s ---\n' "$HV_IFACE"
    journalctl -u "homevpn@${HV_IFACE}" -n 30 --no-pager || true
    die "Installation incomplete - fix the error above and re-run ./install.sh"
  fi
  systemctl is-enabled --quiet "homevpn@${HV_IFACE}" && ok "Enabled at boot"
else
  warn "Service not started (--no-start). Start it with: sudo hvctl start"
fi

# ---------------------------------------------------------------------------
# Memory footprint (the Pi runs other services too)
# ---------------------------------------------------------------------------
MEM_BYTES="$(systemctl show -p MemoryCurrent --value "homevpn@${HV_IFACE}" 2>/dev/null || true)"
case "$MEM_BYTES" in ''|*[!0-9]*) MEM_BYTES=0 ;; esac
if [ "$MEM_BYTES" -gt 0 ]; then
  ok "Service memory: $(( MEM_BYTES / 1024 / 1024 )) MiB (limit: 64 MiB)"
else
  dim "  Kernel WireGuard keeps state in the kernel; the unit itself uses a few MiB."
fi

# ---------------------------------------------------------------------------
# Web admin panel (optional)
# ---------------------------------------------------------------------------
WEB_ETC_DIR="/etc/homevpn"
WEB_ENV_FILE="${WEB_ETC_DIR}/web.env"
WEB_SERVICE_USER="homevpn"
WEB_INSTALLED=0
WEB_GENERATED_PASSWORD=""

install_web_panel() {
  WEB_INSTALLED=1

  # A dedicated, unprivileged account runs the panel. It has no shell and owns
  # nothing except the directory tree it reads.
  if ! id -u "$WEB_SERVICE_USER" >/dev/null 2>&1; then
    log "Creating the ${WEB_SERVICE_USER} system user"
    useradd --system --no-create-home --home-dir /nonexistent \
            --shell /usr/sbin/nologin --comment "HomeVPN web panel" "$WEB_SERVICE_USER" \
      || die "Could not create the ${WEB_SERVICE_USER} user."
    ok "Created user ${WEB_SERVICE_USER}"
  fi

  # --- credentials ---------------------------------------------------------
  install -d -m 0750 "$WEB_ETC_DIR"
  local existing_pw=""
  if [ -f "$WEB_ENV_FILE" ]; then
    existing_pw="$(sed -n 's/^WEB_PASSWORD=//p' "$WEB_ENV_FILE" | head -1 | sed 's/^"//; s/"$//')"
  fi

  local pw="$WEB_PASSWORD"
  if [ -z "$pw" ]; then
    if [ -n "$existing_pw" ]; then
      pw="$existing_pw"
      [ -n "$WEB_USER" ] || WEB_USER="$(sed -n 's/^WEB_USER=//p' "$WEB_ENV_FILE" | head -1 | sed 's/^"//; s/"$//')"
    else
      pw="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)"
      WEB_GENERATED_PASSWORD="$pw"
    fi
  fi
  [ -n "$WEB_USER" ] || WEB_USER="admin"

  local tmp="${WEB_ENV_FILE}.tmp.$$"
  ( umask 077; cat > "$tmp" <<EOF
# HomeVPN web panel configuration
# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ).
# Change the password with:  sudo hvctl web reset-password
WEB_HOST=0.0.0.0
WEB_PORT=${WEB_PORT}
WEB_USER=${WEB_USER}
WEB_PASSWORD=${pw}
# Optional TLS: set both to serve HTTPS instead of HTTP.
WEB_TLS_CERT=
WEB_TLS_KEY=
EOF
  )
  chmod 0640 "$tmp"
  chown root:"$WEB_SERVICE_USER" "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$WEB_ENV_FILE"
  ok "Wrote ${WEB_ENV_FILE}"

  # The panel user must be able to read the credentials but not modify them.
  chgrp "$WEB_SERVICE_USER" "$WEB_ENV_FILE" /etc/homevpn 2>/dev/null || true

  # --- sudoers: allow exactly one helper script ----------------------------
  cat > /etc/sudoers.d/homevpn-web <<EOF
# HomeVPN web panel: the unprivileged service may run exactly this one
# helper, with no password, and nothing else.
${WEB_SERVICE_USER} ALL=(root) NOPASSWD: ${INSTALL_DIR}/scripts/web-helper.sh
EOF
  chmod 0440 /etc/sudoers.d/homevpn-web
  if have_cmd visudo && ! visudo -c -q >/dev/null 2>&1; then
    rm -f /etc/sudoers.d/homevpn-web
    die "The generated sudoers rule failed validation; the panel was not enabled."
  fi
  ok "Installed the sudo rule for the panel helper"

  # qrencode is what renders the downloadable QR codes.
  if ! have_cmd qrencode && [ "$SKIP_APT" -eq 0 ]; then
    apt-get install -y -qq --no-install-recommends qrencode >/dev/null 2>&1 || true
  fi

  # --- systemd -------------------------------------------------------------
  install -m 0644 "${REPO_DIR}/systemd/homevpn-web.service" /etc/systemd/system/homevpn-web.service
  systemctl daemon-reload
  ok "Installed systemd unit homevpn-web"

  # Let the panel user traverse into the install dir and read what it needs.
  chmod 0755 "$INSTALL_DIR" 2>/dev/null || true

  if [ "$DO_START" -eq 1 ]; then
    systemctl enable homevpn-web >/dev/null 2>&1 || true
    systemctl restart homevpn-web
    sleep 1
    if systemctl is-active --quiet homevpn-web; then
      ok "Web panel is running on port ${WEB_PORT}"
    else
      err "The web panel failed to start."
      journalctl -u homevpn-web -n 20 --no-pager || true
    fi
  else
    warn "Web panel installed but not started (--no-start)."
  fi
}

case "$ENABLE_WEB" in
  ask)
    if [ -t 0 ] && [ "${HV_ASSUME_YES:-0}" != "1" ]; then
      printf '\n'
      log "Web admin panel"
      dim "  A small browser UI to add/remove clients and watch their status."
      dim "  Runs on port ${WEB_PORT} with a username and password."
      if confirm "Install the web admin panel?" y; then
        install_web_panel
      else
        dim "  Skipped. Enable later with: sudo hvctl web enable"
      fi
    else
      # Unattended install: only add the panel when explicitly asked.
      if [ "$ENABLE_WEB" = "1" ]; then install_web_panel; fi
    fi
    ;;
  1) install_web_panel ;;
  0) dim "  Web panel not installed (--no-web)." ;;
esac

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
printf '\n'
ok "HomeVPN ${HV_VERSION} installed."
printf '\n'
printf '  Server public key : %s\n' "$SPUB"
printf '  Configuration     : %s\n' "$HV_ENV_FILE"
printf '  Tunnel config     : %s\n' "$SERVER_CONF"
if [ "$WEB_INSTALLED" -eq 1 ]; then
  printf '  Web panel         : http://%s:%s/  (user: %s)\n' \
    "${LAN_IP:-<this Pi>}" "$WEB_PORT" "$WEB_USER"
fi
printf '\n'
printf '  %sNext steps%s\n' "$_c_blu" "$_c_reset"
printf '  1. On your router, forward UDP %s -> %s (this Pi).\n' "$HV_LISTEN_PORT" "${LAN_IP:-<this Pi>}"
printf "     Give the Pi a DHCP reservation so the rule never goes stale.\n"
if [ "$WEB_INSTALLED" -eq 1 ]; then
  printf '  2. Open the panel:  http://%s:%s/   (user %s)\n' "${LAN_IP:-<this Pi>}" "$WEB_PORT" "$WEB_USER"
  if [ -n "$WEB_GENERATED_PASSWORD" ]; then
    printf '     Generated password: %s\n' "$WEB_GENERATED_PASSWORD"
    printf '     %sWrite it down now - it is also in %s%s\n' "$_c_yel" "$WEB_ENV_FILE" "$_c_reset"
    printf '     Change it later with:  sudo hvctl web reset-password\n'
  else
    printf '     Use your existing password (in %s)\n' "$WEB_ENV_FILE"
  fi
else
  printf '  2. Create a client:      sudo hvctl add-client phone\n'
fi
printf '  3. Scan the QR code with the WireGuard app, then connect.\n'
printf '  4. Verify:               sudo hvctl doctor\n'
printf '\n'
