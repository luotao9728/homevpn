#!/usr/bin/env bash
# HomeVPN management CLI.
#
#   sudo hvctl add-client phone
#   sudo hvctl list
#   sudo hvctl doctor
#
# See "hvctl help" for the full command list.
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
HV_VERSION="$(cat "${INSTALL_DIR}/VERSION" 2>/dev/null || echo dev)"

# shellcheck source=lib.sh
. "${SELF_DIR}/lib.sh"
load_env

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------
usage() {
  cat <<'EOF'
hvctl - HomeVPN management CLI

Client management
  add-client <name> [--dns <ip>]   Create a client; print its config and QR code
  remove-client <name>             Revoke a client (effective immediately)
  list                             List clients with handshake and traffic
  show <name>                      Print a client's stored .conf
  qr <name>                        Print a client's QR code
  export <name> <dir>              Copy a client's .conf into <dir>

Server
  status                           Interface, peers and traffic counters
  doctor                           Diagnose forwarding, NAT, port and handshakes
  start | stop | restart           Control homevpn@<iface>
  set-endpoint <host>              Change the endpoint used for new clients
  set-port <port>                  Change the WireGuard listen port
  update                           git pull + re-run the installer

Web admin panel
  web status                       Show whether the panel is running and where
  web enable [--port <tcp>]        Install and start the panel (default port 6067)
  web disable                      Stop and remove the panel
  web reset-password               Set a new panel password
  web url                          Print the panel URL and username

TLS tunnel (hides WireGuard inside HTTPS)
  tls enable [--port 443] [--sni D] Wrap WireGuard in TLS + WebSocket (wstunnel)
  tls disable                      Go back to plain WireGuard on UDP
  tls status                       Show the TLS tunnel state
  tls client <name>                Print the wstunnel command for one client

Maintenance
  uninstall [--purge]              Remove the service (keeps a tar backup)
  version                          Print the version

Examples
  sudo hvctl add-client phone
  sudo hvctl add-client laptop --dns 8.8.8.8
  sudo hvctl remove-client phone
  sudo hvctl doctor
  sudo hvctl web enable
EOF
}

# ---------------------------------------------------------------------------
# add-client
# ---------------------------------------------------------------------------
cmd_add_client() {
  require_root
  have_cmd wg || die "wireguard-tools is missing: sudo apt-get install -y wireguard-tools"

  local name="" dns=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --dns)   dns="${2:?--dns needs a value}"; shift 2 ;;
      --dns=*) dns="${1#*=}"; shift ;;
      -*)      die "Unknown option: $1" ;;
      *)       [ -z "$name" ] || die "Unexpected argument: $1"; name="$1"; shift ;;
    esac
  done
  [ -n "$name" ] || die "Usage: hvctl add-client <name> [--dns <ip>]"
  validate_client_name "$name"
  lookup_client "$name" >/dev/null && die "Client '$name' already exists (sudo hvctl remove-client $name first)."

  # Endpoint: configured value, else ask the internet.
  local endpoint="${HV_ENDPOINT:-}"
  if [ -z "$endpoint" ]; then
    endpoint="$(detect_public_ipv4 || true)"
    [ -n "$endpoint" ] || die "No endpoint known. Set one:  sudo hvctl set-endpoint <public-ip-or-host>"
    warn "HV_ENDPOINT is empty; using the auto-detected public IPv4 ${endpoint}"
  fi

  local conf_path port prefix addr cpriv cpub psk spub eff_dns
  conf_path="$(wg_conf_path)"
  [ -f "$conf_path" ] || die "Missing ${conf_path}. Run ./install.sh first."

  port="${HV_LISTEN_PORT:-6066}"
  prefix="$(net_prefix "$HV_LAN_CIDR")"
  addr="$(next_client_address "$prefix")"
  # Always pin new clients to the key stored in wg0.conf: that is the key the
  # interface will have after the next restart, even if the running interface
  # was started from an older config.
  spub="$(conf_pubkey)" || die "Cannot read the server key from ${conf_path}.
         The PrivateKey line may be malformed; inspect it with:
           sudo grep '^PrivateKey' ${conf_path}
         To regenerate the server config: sudo ./install.sh --reset-config"

  log "Creating client '${name}' (${addr})"
  cpriv="$(gen_private_key)"
  cpub="$(pub_from_priv "$cpriv")"
  psk="$(gen_preshared_key)"
  eff_dns="${dns:-${HV_CLIENT_DNS:-}}"

  install -d -m 0700 "$HV_CLIENT_DIR"
  local out="${HV_CLIENT_DIR}/${name}.conf"
  ( umask 077
    render_client_config "$name" "$cpriv" "$addr" "$spub" "$psk" "$endpoint" "$port" "$eff_dns" > "$out" )
  chmod 600 "$out"

  # Persist the peer in wg0.conf so it survives restarts.
  printf '\n# client: %s (added %s)\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n' \
    "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$cpub" "$psk" "$addr" >> "$conf_path"
  chmod 600 "$conf_path"

  # Apply to the running interface without touching other peers.
  if wg_is_up; then
    wg set "$HV_IFACE" peer "$cpub" preshared-key <(printf '%s\n' "$psk") allowed-ips "${addr}/32" \
      || die "Failed to add the peer to the running interface."
    ok "Peer added to the live tunnel"
  else
    warn "Interface ${HV_IFACE} is down; the peer will be active after 'sudo hvctl start'"
  fi

  printf '%s\t%s\t%s\t%s\n' "$name" "$cpub" "$addr" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$HV_CLIENTS_FILE"

  printf '\n'
  ok "Client '${name}' created"
  printf '\n'
  printf '  Config file : %s\n' "$out"
  printf '  Tunnel IP   : %s/32\n' "$addr"
  printf '  Endpoint    : %s:%s/udp\n' "$endpoint" "$port"
  printf '  AllowedIPs  : %s\n' "$HV_ALLOWED_IPS"
  printf '\n'

  if have_cmd qrencode; then
    printf '  Scan this with the WireGuard app:\n\n'
    qrencode -t ansiutf8 < "$out"
    printf '\n'
  else
    dim "  Install qrencode for a QR code: sudo apt-get install -y qrencode"
  fi

  printf '  The .conf stays on the Pi at %s\n' "$out"
  printf '  Re-print it later with:  sudo hvctl show %s   /   sudo hvctl qr %s\n' "$name" "$name"
  printf '  Transfer it with:        sudo hvctl export %s /tmp\n\n' "$name"
}

# ---------------------------------------------------------------------------
# remove-client
# ---------------------------------------------------------------------------
cmd_remove_client() {
  require_root
  local name="${1:-}"
  [ -n "$name" ] || die "Usage: hvctl remove-client <name>"
  local row; row="$(lookup_client "$name")" || die "No such client: '$name'"
  local pub addr
  pub="$(printf '%s' "$row" | cut -f2)"
  addr="$(printf '%s' "$row" | cut -f3)"

  if wg_is_up; then
    wg set "$HV_IFACE" peer "$pub" remove 2>/dev/null || true
  fi

  local conf_path; conf_path="$(wg_conf_path)"
  if [ -f "$conf_path" ]; then
    # Remove the [Peer] block whose PublicKey is $pub (plus the "# client:"
    # comment hvctl wrote above it), keeping everything else byte-for-byte.
    awk -v key="$pub" '
      function flush() {
        if (buf != "") { if (keep) printf "%s", buf }
        buf = ""
        keep = 1
        ispeer = 0
        incomment = 0
      }
      /^# client:/ {
        flush()
        buf = $0 "\n"
        incomment = 1
        next
      }
      /^\[/ {
        if (incomment) {                  # the comment belongs to this section
          buf = buf $0 "\n"
          incomment = 0
        } else {
          flush()
          buf = $0 "\n"
        }
        ispeer = ($0 ~ /^\[Peer\]/) ? 1 : 0
        next
      }
      {
        if (buf == "") { print; next }     # preamble before any section
        buf = buf $0 "\n"
        if (ispeer && $0 ~ /^[[:space:]]*PublicKey[[:space:]]*=/) {
          v = $0
          sub(/^[^=]*=[[:space:]]*/, "", v)
          gsub(/[[:space:]]/, "", v)
          if (v == key) keep = 0
        }
      }
      END { flush() }
    ' "$conf_path" > "${conf_path}.tmp"
    mv "${conf_path}.tmp" "$conf_path"
    chmod 600 "$conf_path"
  fi

  awk -F'\t' -v n="$name" '$1 != n' "$HV_CLIENTS_FILE" > "${HV_CLIENTS_FILE}.tmp"
  mv "${HV_CLIENTS_FILE}.tmp" "$HV_CLIENTS_FILE"
  chmod 600 "$HV_CLIENTS_FILE"
  rm -f "${HV_CLIENT_DIR}/${name}.conf"

  ok "Client '${name}' (${addr}) revoked - its key no longer works."
}

# ---------------------------------------------------------------------------
# list
# ---------------------------------------------------------------------------
cmd_list() {
  have_cmd wg || die "wireguard-tools is missing."
  clients_file_init
  if [ ! -s "$HV_CLIENTS_FILE" ]; then
    warn "No clients yet:  sudo hvctl add-client <name>"
    return 0
  fi

  declare -A LIVE=() EP=()
  if wg_is_up; then
    local pub ep _psk _aips hs rx tx _rest dump
    dump="$(wg show "$HV_IFACE" dump 2>/dev/null || true)"
    if [ -n "$dump" ]; then
      # The first line of `wg show dump` is the interface, not a peer.
      while IFS=$'\t' read -r pub ep _psk _aips hs rx tx _rest; do
        [ -n "${pub:-}" ] || continue
        LIVE["$pub"]="${hs}"$'\t'"${rx}"$'\t'"${tx}"
        EP["$pub"]="$ep"
      done < <(printf '%s\n' "$dump" | tail -n +2)
    fi
  fi

  printf '%-16s %-14s %-13s %-11s %-11s %s\n' NAME "TUNNEL IP" HANDSHAKE RX TX ENDPOINT
  printf '%s\n' '-------------------------------------------------------------------------------------------'
  local total=0 active=0 name addr pub _created hs rx tx ep
  while IFS=$'\t' read -r name addr pub _created; do
    [ -n "${name:-}" ] || continue
    total=$((total + 1)); hs=0; rx=0; tx=0; ep="-"
    if [ -n "${LIVE[$pub]:-}" ]; then
      IFS=$'\t' read -r hs rx tx <<< "${LIVE[$pub]}"
      [ "${hs:-0}" -gt 0 ] && active=$((active + 1))
      ep="${EP[$pub]:--}"
    fi
    printf '%-16s %-14s %-13s %-11s %-11s %s\n' \
      "$name" "$addr" "$(rel_time "$hs")" "$(human_bytes "${rx:-0}")" "$(human_bytes "${tx:-0}")" "${ep:--}"
  done < "$HV_CLIENTS_FILE"
  printf '\n%d client(s), %d active\n' "$total" "$active"
}

# ---------------------------------------------------------------------------
# show / qr / export
# ---------------------------------------------------------------------------
cmd_show() {
  local name="${1:-}"
  [ -n "$name" ] || die "Usage: hvctl show <name>"
  local f="${HV_CLIENT_DIR}/${name}.conf"
  [ -r "$f" ] || die "No stored config for '$name' (revoked, or never created)."
  cat "$f"
}

cmd_qr() {
  local name="${1:-}"
  [ -n "$name" ] || die "Usage: hvctl qr <name>"
  have_cmd qrencode || die "qrencode is not installed: sudo apt-get install -y qrencode"
  local f="${HV_CLIENT_DIR}/${name}.conf"
  [ -r "$f" ] || die "No stored config for '$name'."
  qrencode -t ansiutf8 < "$f"
}

cmd_export() {
  local name="${1:-}" dir="${2:-}"
  [ -n "$name" ] && [ -n "$dir" ] || die "Usage: hvctl export <name> <directory>"
  local f="${HV_CLIENT_DIR}/${name}.conf"
  [ -r "$f" ] || die "No stored config for '$name'."
  install -d -m 0755 "$dir"
  install -m 0600 "$f" "${dir}/${name}.conf"
  ok "Wrote ${dir}/${name}.conf"
}

# ---------------------------------------------------------------------------
# status
# ---------------------------------------------------------------------------
cmd_status() {
  printf '\nHomeVPN %s\n' "$HV_VERSION"
  printf '============\n'
  printf 'Interface  : %s\n' "$HV_IFACE"
  printf 'Listen     : %s/udp\n' "${HV_LISTEN_PORT:-6066}"
  printf 'Endpoint   : %s\n' "${HV_ENDPOINT:-<auto-detected when adding clients>}"
  printf 'Tunnel net : %s (server %s.1)\n' "$HV_LAN_CIDR" "$(net_prefix "$HV_LAN_CIDR")"
  printf 'Config     : %s\n' "$HV_ENV_FILE"

  if ! have_cmd wg; then
    warn "wireguard-tools is not installed."
    return 1
  fi
  if ! wg_is_up; then
    printf '\n'
    warn "Interface ${HV_IFACE} is DOWN"
    printf '  Start : sudo hvctl start\n'
    printf '  Logs  : sudo journalctl -u homevpn@%s -n 30 --no-pager\n' "$HV_IFACE"
    return 1
  fi

  printf 'Server pub : %s\n' "$(wg_pubkey)"
  local svc mem
  svc="$(systemctl is-active "homevpn@${HV_IFACE}" 2>/dev/null || echo unknown)"
  mem="$(systemctl show -p MemoryCurrent --value "homevpn@${HV_IFACE}" 2>/dev/null || true)"
  # The unit is oneshot, so "[not set]" is the normal case: there is no
  # resident userspace process to account memory to.
  case "$mem" in ''|'[not set]'|*[!0-9]*) mem="" ;; esac
  printf 'Service    : %s' "$svc"
  if [ -n "$mem" ]; then
    printf ' (%s)' "$(human_bytes "$mem")"
  else
    printf ' (内核态，无用户态进程)'
  fi
  printf '\n\n'

  wg show "$HV_IFACE" dump | awk -F'\t' '
    NR == 1 { next }
    { peers++; if ($5 != 0) live++; rx += $6; tx += $7 }
    END {
      printf "Peers      : %d configured, %d with a recent handshake\n", peers, live
      printf "Traffic    : %s in, %s out\n", human(rx), human(tx)
    }
    function human(b,   u, i) {
      split("B KiB MiB GiB TiB", u, " "); i = 1
      while (b >= 1024 && i < 5) { b /= 1024; i++ }
      return i == 1 ? sprintf("%d %s", b, u[i]) : sprintf("%.2f %s", b, u[i])
    }
  '
  printf '\n'
  cmd_list
}

# ---------------------------------------------------------------------------
# doctor (delegates to scripts/doctor.sh)
# ---------------------------------------------------------------------------
cmd_doctor() {
  have_cmd wg || die "wireguard-tools is missing."
  if [ -x "${SELF_DIR}/doctor.sh" ]; then
    exec "${SELF_DIR}/doctor.sh" "$@"
  fi
  die "doctor.sh not found next to hvctl."
}

# ---------------------------------------------------------------------------
# service control
# ---------------------------------------------------------------------------
cmd_start()   { require_root; systemctl start   "homevpn@${HV_IFACE}"; sleep 1; wg_is_up && ok "Started ${HV_IFACE}"   || die "Start failed: sudo journalctl -u homevpn@${HV_IFACE} -n 30 --no-pager"; }
cmd_stop()    { require_root; systemctl stop    "homevpn@${HV_IFACE}"; ok "Stopped ${HV_IFACE}"; }
cmd_restart() { require_root; systemctl restart "homevpn@${HV_IFACE}"; sleep 1; wg_is_up && ok "Restarted ${HV_IFACE}" || die "Restart failed: sudo journalctl -u homevpn@${HV_IFACE} -n 30 --no-pager"; }

# ---------------------------------------------------------------------------
# settings
# ---------------------------------------------------------------------------
cmd_set_endpoint() {
  require_root
  local ep="${1:-}"
  [ -n "$ep" ] || die "Usage: hvctl set-endpoint <public-ip-or-hostname>"
  [ "$ep" = "${ep//[[:space:]]/}" ] || die "Endpoint must not contain whitespace."
  HV_ENDPOINT="$ep"
  save_env
  ok "Endpoint set to ${ep}"
  dim "  Existing client .conf files keep their old endpoint; regenerate them if needed."
}

cmd_set_port() {
  require_root
  local port="${1:-}"
  [ -n "$port" ] || die "Usage: hvctl set-port <udp-port>"
  case "$port" in ''|*[!0-9]*) die "Port must be numeric." ;; esac
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "Port must be 1-65535."

  HV_LISTEN_PORT="$port"
  save_env
  local conf_path; conf_path="$(wg_conf_path)"
  if [ -f "$conf_path" ]; then
    sed -i "s/^ *ListenPort *=.*/ListenPort = ${port}/" "$conf_path"
  fi
  ok "Listen port set to ${port}/udp"
  warn "Update the router port-forward and regenerate client configs."
  wg_is_up && cmd_restart || true
}

cmd_update() {
  require_root
  local repo="${INSTALL_DIR}"
  [ -r "${INSTALL_DIR}/.repo-path" ] && repo="$(cat "${INSTALL_DIR}/.repo-path")"
  [ -d "${repo}/.git" ] || die "No git checkout found (looked in ${repo}). Re-clone and run ./install.sh."
  log "Updating ${repo}"
  git -C "$repo" pull --ff-only
  "${repo}/install.sh" --yes
}

# ---------------------------------------------------------------------------
# uninstall
# ---------------------------------------------------------------------------
cmd_uninstall() {
  require_root
  local purge=0
  [ "${1:-}" = "--purge" ] && purge=1

  local backup
  backup="/root/homevpn-backup-$(date +%Y%m%d%H%M%S).tar.gz"
  ( umask 077; tar -czf "$backup" -C / etc/homevpn etc/wireguard 2>/dev/null ) || true
  ok "Backup written to ${backup}"

  if [ "$purge" -eq 0 ]; then
    confirm "Remove the HomeVPN service? Config stays in /etc/homevpn and ${HV_STATE_DIR}." n || { log "Aborted."; return 0; }
  else
    confirm "PURGE everything, including all keys and client configs?" n || { log "Aborted."; return 0; }
  fi

  systemctl disable --now "homevpn@${HV_IFACE}" >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/homevpn@.service
  systemctl daemon-reload
  rm -f /usr/local/bin/hvctl
  rm -f /etc/sysctl.d/99-homevpn.conf
  sysctl --system >/dev/null 2>&1 || true

  if [ "$purge" -eq 1 ]; then
    rm -rf "$HV_ETC_DIR" "$HV_STATE_DIR/$HV_IFACE.conf" "$HV_CLIENTS_FILE" \
           "${HV_STATE_DIR}/homevpn-server.key" "${HV_STATE_DIR}/homevpn-server.pub" \
           "$HV_CLIENT_DIR" "$INSTALL_DIR"
    ok "Purged configuration, keys and ${INSTALL_DIR}"
  else
    ok "Service removed; your configuration is untouched."
  fi
}

# ---------------------------------------------------------------------------
# web - administer the optional browser UI
# ---------------------------------------------------------------------------
WEB_ENV_FILE="/etc/homevpn/web.env"
WEB_SERVICE="homevpn-web"

web_port() {
  local p=""
  [ -r "$WEB_ENV_FILE" ] && p="$(sed -n 's/^WEB_PORT=//p' "$WEB_ENV_FILE" | head -1 | tr -d '"')"
  printf '%s' "${p:-6067}"
}

web_url() {
  local lan ifc
  ifc="$(detect_lan_iface || true)"
  lan="$(detect_lan_ip "${ifc:-}" || true)"
  printf 'http://%s:%s/' "${lan:-localhost}" "$(web_port)"
}

cmd_web() {
  local sub="${1:-status}"
  [ $# -gt 0 ] && shift || true

  case "$sub" in
    status)
      # Check the unit file, not systemd's view of it: 'list-unit-files'
      # reports nothing when systemd is degraded, which would wrongly say the
      # panel is missing while it is installed and running.
      if [ ! -f /etc/systemd/system/homevpn-web.service ] && [ ! -f "$WEB_ENV_FILE" ]; then
        warn "The web panel is not installed."
        printf '  Enable it with:  sudo hvctl web enable\n'
        return 1
      fi
      local state
      state="$(systemctl is-active "$WEB_SERVICE" 2>/dev/null || echo unknown)"
      printf '\nHomeVPN web panel\n=================\n'
      printf 'State    : %s\n' "$state"
      printf 'URL      : %s\n' "$(web_url)"
      printf 'Port     : %s/tcp\n' "$(web_port)"
      printf 'User     : %s\n' "$(sed -n 's/^WEB_USER=//p' "$WEB_ENV_FILE" 2>/dev/null | head -1 | tr -d '"')"
      printf 'Config   : %s\n' "$WEB_ENV_FILE"
      local mem
      mem="$(systemctl show -p MemoryCurrent --value "$WEB_SERVICE" 2>/dev/null || true)"
      case "$mem" in ''|*[!0-9]*) : ;; *) printf 'Memory   : %s\n' "$(human_bytes "$mem")" ;; esac
      printf '\n'
      ;;

    enable)
      require_root
      local port="6067"
      while [ $# -gt 0 ]; do
        case "$1" in
          --port)   port="${2:?--port needs a value}"; shift 2 ;;
          --port=*) port="${1#*=}"; shift ;;
          *)        die "Unknown option: $1" ;;
        esac
      done
      log "Enabling the web panel on port ${port}"
      # The installer owns all of the wiring (user, credentials, sudo rule,
      # unit); re-running it with --with-web is the supported path.
      local repo="${INSTALL_DIR}"
      [ -r "${INSTALL_DIR}/.repo-path" ] && repo="$(cat "${INSTALL_DIR}/.repo-path")"
      if [ -x "${repo}/install.sh" ]; then
        "${repo}/install.sh" --yes --with-web --web-port "$port" --skip-apt
      else
        die "install.sh not found in ${repo}; re-clone the repo and run sudo ./install.sh --with-web"
      fi
      ;;

    disable)
      require_root
      systemctl disable --now "$WEB_SERVICE" >/dev/null 2>&1 || true
      rm -f /etc/systemd/system/homevpn-web.service /etc/sudoers.d/homevpn-web
      systemctl daemon-reload
      ok "Web panel stopped and disabled (configuration kept in ${WEB_ENV_FILE})"
      dim "  Re-enable with: sudo hvctl web enable"
      ;;

    reset-password)
      require_root
      [ -f "$WEB_ENV_FILE" ] || die "No ${WEB_ENV_FILE}; enable the panel first: sudo hvctl web enable"
      local pw=""
      # Accept a piped password (automation) as well as an interactive prompt.
      if [ -t 0 ]; then
        read -r -s -p "New password (empty = generate one): " pw || true; echo
      else
        IFS= read -r pw || true
      fi
      pw="${pw%$'\r'}"
      if [ -z "$pw" ]; then
        pw="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)"
        printf 'Generated password: %s\n' "$pw"
      fi
      # Rewrite only the WEB_PASSWORD line, preserving everything else.
      local tmp="${WEB_ENV_FILE}.tmp.$$"
      ( umask 077
        awk -v pw="$pw" '
          /^WEB_PASSWORD=/ { print "WEB_PASSWORD=" pw; done=1; next }
          { print }
          END { if (!done) print "WEB_PASSWORD=" pw }
        ' "$WEB_ENV_FILE" > "$tmp" )
      chmod 0640 "$tmp"
      chown root:homevpn "$tmp" 2>/dev/null || true
      mv -f "$tmp" "$WEB_ENV_FILE"
      systemctl restart "$WEB_SERVICE" 2>/dev/null || true
      ok "Password updated and the panel restarted"
      printf '  URL  : %s\n' "$(web_url)"
      printf '  User : %s\n' "$(sed -n 's/^WEB_USER=//p' "$WEB_ENV_FILE" | head -1 | tr -d '"')"
      ;;

    url)
      printf '%s\n' "$(web_url)"
      ;;

    ''|-h|--help|help)
      cat <<'EOF'
hvctl web - manage the optional web admin panel

  hvctl web status              Show state, URL, username, memory use
  hvctl web enable [--port N]   Install and start the panel (default 6067)
  hvctl web disable             Stop and disable it (keeps the config)
  hvctl web reset-password      Set a new password
  hvctl web url                 Print just the URL
EOF
      ;;
    *)
      die "Unknown 'web' subcommand: ${sub} (try: hvctl web help)"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# tls - wrap WireGuard in a TLS/WebSocket tunnel
# ---------------------------------------------------------------------------
cmd_tls() {
  local sub="${1:-status}"
  [ $# -gt 0 ] && shift || true

  local helper="${INSTALL_DIR}/scripts/tls-tunnel.sh"
  local ws_installer="${INSTALL_DIR}/scripts/install-wstunnel.sh"

  case "$sub" in
    enable|setup|on)
      require_root
      # wstunnel is a static binary; fetch it on first use.
      if [ ! -x /usr/local/bin/wstunnel ]; then
        [ -x "$ws_installer" ] || die "${ws_installer} is missing; re-run ./install.sh"
        "$ws_installer" || die "Could not install wstunnel."
      fi
      [ -x "$helper" ] || die "${helper} is missing; re-run ./install.sh"
      "$helper" setup "$@"
      ;;

    disable|off|teardown)
      require_root
      [ -x "$helper" ] || die "${helper} is missing; re-run ./install.sh"
      "$helper" teardown "$@"
      ;;

    status)
      [ -x "$helper" ] || die "${helper} is missing; re-run ./install.sh"
      "$helper" status "$@"
      ;;

    client)
      [ -x "$helper" ] || die "${helper} is missing; re-run ./install.sh"
      "$helper" client-config "$@"
      ;;

    ''|-h|--help|help)
      cat <<'EOF'
hvctl tls - hide WireGuard inside a TLS/WebSocket tunnel

  tls enable [--port 443] [--sni DOMAIN] [--cert F --key F] [--mtu N]
      Install wstunnel if needed, move WireGuard to loopback, and start the
      TLS listener. Existing clients must be regenerated afterwards.

  tls disable
      Stop the tunnel and restore plain WireGuard on its public UDP port.

  tls status
      Show the listener, inner port, MTU and certificate.

  tls client <name>
      Print the exact wstunnel command a given client must run.

Why: plain WireGuard is a fixed-shape UDP flow to one foreign address, which
is easy for DPI to fingerprint. Wrapped in TLS + WebSocket it looks like an
ordinary HTTPS session. The client MTU is lowered to 1280 because TLS,
WebSocket and TCP headers now sit on top of every WireGuard packet.
EOF
      ;;

    *) die "Unknown 'tls' subcommand: ${sub} (try: hvctl tls help)" ;;
  esac
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
cmd="${1:-}"
[ $# -gt 0 ] && shift || true

case "$cmd" in
  add-client)    cmd_add_client "$@" ;;
  remove-client) cmd_remove_client "$@" ;;
  list|ls)       cmd_list "$@" ;;
  show)          cmd_show "$@" ;;
  qr)            cmd_qr "$@" ;;
  export)        cmd_export "$@" ;;
  status|st)     cmd_status "$@" ;;
  doctor)        cmd_doctor "$@" ;;
  start)         cmd_start "$@" ;;
  stop)          cmd_stop "$@" ;;
  restart)       cmd_restart "$@" ;;
  set-endpoint)  cmd_set_endpoint "$@" ;;
  set-port)      cmd_set_port "$@" ;;
  update)        cmd_update "$@" ;;
  web)           cmd_web "$@" ;;
  tls)           cmd_tls "$@" ;;
  uninstall)     cmd_uninstall "$@" ;;
  version|-V)    printf 'hvctl %s\n' "$HV_VERSION" ;;
  ''|-h|--help|help) usage ;;
  *)
    err "Unknown command: ${cmd}"
    printf '\n'
    usage
    exit 1
    ;;
esac
