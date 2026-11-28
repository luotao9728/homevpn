#!/usr/bin/env bash
# HomeVPN - shared library for install.sh and hvctl.
# Sourced, never executed directly.
#
# Assumes Bash 4.4+ (Raspberry Pi OS Bookworm ships Bash 5.2) and only
# userland tools that Raspberry Pi OS already provides: iproute2, awk, sed,
# grep, systemd. wireguard-tools is required for key generation and the
# tunnel itself.

set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults. Every value can be overridden from /etc/homevpn/homevpn.env.
# ---------------------------------------------------------------------------
HV_NAME="${HV_NAME:-homevpn}"
HV_DEFAULT_PORT="${HV_DEFAULT_PORT:-6066}"
HV_DEFAULT_LAN_CIDR="${HV_DEFAULT_LAN_CIDR:-10.66.66.0/24}"
HV_DEFAULT_MTU="${HV_DEFAULT_MTU:-1420}"
HV_DEFAULT_KEEPALIVE="${HV_DEFAULT_KEEPALIVE:-25}"
HV_DEFAULT_ALLOWED_IPS="${HV_DEFAULT_ALLOWED_IPS:-0.0.0.0/0}"

HV_STATE_DIR="${HV_STATE_DIR:-/etc/wireguard}"
HV_ETC_DIR="${HV_ETC_DIR:-/etc/homevpn}"
HV_ENV_FILE="${HV_ENV_FILE:-${HV_ETC_DIR}/homevpn.env}"
HV_CLIENTS_FILE="${HV_STATE_DIR}/homevpn-clients.tsv"
# shellcheck disable=SC2034  # used by hvctl.sh / install.sh after sourcing
HV_CLIENT_DIR="${HV_STATE_DIR}/clients"
# shellcheck disable=SC2034
HV_KEY_FILE="${HV_STATE_DIR}/homevpn-server.key"

# Populated by load_env(); defaults keep the scripts usable before install.
HV_ENDPOINT="${HV_ENDPOINT:-}"
HV_LISTEN_PORT="${HV_LISTEN_PORT:-$HV_DEFAULT_PORT}"
HV_LAN_CIDR="${HV_LAN_CIDR:-$HV_DEFAULT_LAN_CIDR}"
HV_DNS="${HV_DNS:-1.1.1.1, 8.8.8.8}"
HV_MTU="${HV_MTU:-$HV_DEFAULT_MTU}"
HV_KEEPALIVE="${HV_KEEPALIVE:-$HV_DEFAULT_KEEPALIVE}"
HV_ALLOWED_IPS="${HV_ALLOWED_IPS:-$HV_DEFAULT_ALLOWED_IPS}"
HV_CLIENT_DNS="${HV_CLIENT_DNS:-1.1.1.1}"
HV_IFACE="${HV_IFACE:-wg0}"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  _c_reset=$'\033[0m'; _c_red=$'\033[1;31m'; _c_grn=$'\033[1;32m'
  _c_yel=$'\033[1;33m'; _c_blu=$'\033[1;36m'; _c_dim=$'\033[2m'
else
  _c_reset=''; _c_red=''; _c_grn=''; _c_yel=''; _c_blu=''; _c_dim=''
fi

log()  { printf '%s %s\n' "${_c_blu}[homevpn]${_c_reset}" "$*"; }
ok()   { printf '%s %s\n' "${_c_grn}[   ok  ]${_c_reset}" "$*"; }
warn() { printf '%s %s\n' "${_c_yel}[ warn  ]${_c_reset}" "$*" >&2; }
err()  { printf '%s %s\n' "${_c_red}[ fail  ]${_c_reset}" "$*" >&2; }
die()  { err "$*"; exit 1; }
dim()  { printf '%s\n' "${_c_dim}$*${_c_reset}"; }

# ---------------------------------------------------------------------------
# Interaction
# ---------------------------------------------------------------------------
confirm() {
  local prompt="${1:-Continue?}" def="${2:-n}" ans=""
  if [ "${HV_ASSUME_YES:-0}" = "1" ]; then return 0; fi
  if [ ! -t 0 ]; then [ "$def" = "y" ]; return; fi
  if [ "$def" = "y" ]; then
    read -r -p "${prompt} [Y/n] " ans || true; ans="${ans:-y}"
  else
    read -r -p "${prompt} [y/N] " ans || true; ans="${ans:-n}"
  fi
  case "$ans" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

prompt_default() {
  # prompt_default <label> <default>
  local label="$1" def="${2:-}" ans=""
  if [ "${HV_ASSUME_YES:-0}" = "1" ] || [ ! -t 0 ]; then printf '%s' "$def"; return 0; fi
  if [ -n "$def" ]; then
    read -r -p "${label} [${def}]: " ans || true
  else
    read -r -p "${label}: " ans || true
  fi
  printf '%s' "${ans:-$def}"
}

# ---------------------------------------------------------------------------
# Config file handling
# ---------------------------------------------------------------------------
load_env() {
  if [ -r "$HV_ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$HV_ENV_FILE"
  fi
  HV_NAME="${HV_NAME:-homevpn}"
  HV_ENDPOINT="${HV_ENDPOINT:-}"
  HV_LISTEN_PORT="${HV_LISTEN_PORT:-$HV_DEFAULT_PORT}"
  HV_LAN_CIDR="${HV_LAN_CIDR:-$HV_DEFAULT_LAN_CIDR}"
  HV_DNS="${HV_DNS:-1.1.1.1, 8.8.8.8}"
  HV_MTU="${HV_MTU:-$HV_DEFAULT_MTU}"
  HV_KEEPALIVE="${HV_KEEPALIVE:-$HV_DEFAULT_KEEPALIVE}"
  HV_ALLOWED_IPS="${HV_ALLOWED_IPS:-$HV_DEFAULT_ALLOWED_IPS}"
  HV_CLIENT_DNS="${HV_CLIENT_DNS:-}"
  HV_IFACE="${HV_IFACE:-wg0}"
}

# Quote a value for the env file so it survives `. file` byte-for-byte,
# including values with spaces, commas, slashes or glob characters.
env_quote() {
  local v="$1"
  v="${v//\\/\\\\}"      # backslash
  v="${v//\"/\\\"}"      # double quote
  v="${v//\$/\\\$}"      # dollar
  v="${v//\`/\\\`}"      # backtick
  printf '"%s"' "$v"
}

save_env() {
  install -d -m 0755 "$HV_ETC_DIR"
  local tmp="${HV_ENV_FILE}.tmp.$$"
  ( umask 077; cat > "$tmp" <<EOF
# HomeVPN server configuration
# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ) by install.sh / hvctl.
# Edit by hand if you like, then run:  sudo hvctl restart

HV_NAME=$(env_quote "$HV_NAME")
# Public address clients dial: an IPv4 or a DNS name. Empty = auto-detect
# the public IPv4 from the internet whenever a client config is generated.
HV_ENDPOINT=$(env_quote "$HV_ENDPOINT")
HV_LISTEN_PORT=$(env_quote "$HV_LISTEN_PORT")
HV_LAN_CIDR=$(env_quote "$HV_LAN_CIDR")
HV_DNS=$(env_quote "$HV_DNS")
HV_MTU=$(env_quote "$HV_MTU")
HV_KEEPALIVE=$(env_quote "$HV_KEEPALIVE")
# What clients route into the tunnel: "0.0.0.0/0" for a full tunnel,
# "0.0.0.0/0, ::/0" to include IPv6, "192.168.1.0/24" for a split tunnel.
HV_ALLOWED_IPS=$(env_quote "$HV_ALLOWED_IPS")
# DNS pushed to clients. Empty = do not push DNS (client keeps its own).
HV_CLIENT_DNS=$(env_quote "$HV_CLIENT_DNS")
HV_IFACE=$(env_quote "$HV_IFACE")
EOF
  )
  chmod 600 "$tmp"
  mv -f "$tmp" "$HV_ENV_FILE"
}

# ---------------------------------------------------------------------------
# System detection
# ---------------------------------------------------------------------------
is_raspberry_pi() {
  [ -r /proc/device-tree/model ] && tr -d '\0' < /proc/device-tree/model | grep -qi "raspberry pi"
}

detect_lan_iface() {
  ip -4 route show default 2>/dev/null \
    | awk '/^default/ { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i+1); exit } }'
}

detect_lan_ip() {
  local ifc="${1:-}"
  [ -n "$ifc" ] || return 1
  ip -4 -o addr show dev "$ifc" scope global 2>/dev/null \
    | awk 'NR==1 { split($4, a, "/"); print a[1] }'
}

is_ipv4() {
  local ip="$1" oct
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a oct <<< "$ip"
  for oct in "${oct[@]}"; do
    [ "$oct" -ge 0 ] 2>/dev/null && [ "$oct" -le 255 ] || return 1
  done
  return 0
}

# True for 10/8, 172.16/12, 192.168/16, 100.64/10 (CGNAT), 169.254/16.
is_private_ipv4() {
  local ip="$1" a b
  IFS='.' read -r a b _ <<< "$ip"
  case "$a" in
    10|127|0) return 0 ;;
    192) [ "$b" = "168" ] && return 0 ;;
    172) [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 0 ;;
    100) [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 0 ;;   # CGNAT
    169) [ "$b" = "254" ] && return 0 ;;
  esac
  return 1
}

detect_public_ipv4() {
  local url out
  have_cmd curl || return 1
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ipv4.icanhazip.com"; do
    out="$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if is_ipv4 "$out"; then printf '%s' "$out"; return 0; fi
  done
  return 1
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "This command needs root. Re-run it with: sudo ${0##*/} $*"
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Address arithmetic (pure bash, no python dependency)
# ---------------------------------------------------------------------------
int_to_ip() {
  local n="$1"
  printf '%d.%d.%d.%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 ))
}

ip_to_int() {
  local a b c d
  IFS='.' read -r a b c d <<< "$1"
  printf '%d' $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

# 10.66.66.0/24 -> 10.66.66   (only /24 is supported, by design)
net_prefix() {
  local cidr="$1" mask
  mask="${cidr##*/}"
  [ "$mask" = "24" ] || die "HV_LAN_CIDR must be a /24 network (got '${cidr}')."
  local a b c
  IFS='.' read -r a b c _ <<< "${cidr%%/*}"
  printf '%s.%s.%s' "$a" "$b" "$c"
}

# ---------------------------------------------------------------------------
# WireGuard helpers
# ---------------------------------------------------------------------------
wg_conf_path() { printf '%s/%s.conf' "$HV_STATE_DIR" "$HV_IFACE"; }

wg_is_up() { wg show "$HV_IFACE" >/dev/null 2>&1; }

# Server public key: from the live interface when up, otherwise from the file.
wg_pubkey() {
  if wg_is_up; then
    wg show "$HV_IFACE" public-key
    return 0
  fi
  conf_pubkey
}

# Read one value out of a wg-quick config file.
#
#   conf_get <file> <Key>
#
# Everything after the FIRST '=' is the value, trimmed of surrounding
# whitespace. This must not be done with awk -F' *= *': that separator also
# matches the '=' padding at the end of a base64 WireGuard key, which silently
# truncates a 44-character key to 43 and makes `wg pubkey` fail with
# "Key is not the correct length or format".
conf_get() {
  local file="$1" key="$2" value
  [ -r "$file" ] || return 1
  value="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$file" \
             | head -n 1 | tr -d '\r')"
  [ -n "$value" ] || return 1
  # Trim trailing spaces and tabs.
  printf '%s' "${value%"${value##*[![:space:]]}"}"
}

# Same, but for keys that may appear once per [Peer] block (AllowedIPs).
conf_get_all() {
  local file="$1" key="$2"
  [ -r "$file" ] || return 1
  sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$file" | tr -d '\r'
}

# Public key derived from the PrivateKey stored in wg0.conf. This is what the
# installer must use right after it writes the file - the interface is not up
# yet, and the key on disk is the one new clients must be pinned to.
conf_pubkey() {
  local cfg; cfg="$(wg_conf_path)"
  [ -r "$cfg" ] || return 1
  local priv
  priv="$(conf_get "$cfg" PrivateKey || true)"
  [ -n "$priv" ] || return 1
  if [ "${#priv}" -ne 44 ]; then
    err "The PrivateKey in ${cfg} looks wrong (${#priv} chars, expected 44)."
    err "Re-generate the server config with:  sudo ./install.sh --reset-config"
    return 1
  fi
  printf '%s' "$priv" | wg pubkey
}

gen_private_key()   { ( umask 077; wg genkey ); }
pub_from_priv()     { printf '%s' "$1" | wg pubkey; }
gen_preshared_key() { ( umask 077; wg genpsk ); }

clients_file_init() {
  install -d -m 0700 "$HV_STATE_DIR"
  if [ ! -f "$HV_CLIENTS_FILE" ]; then
    ( umask 077; : > "$HV_CLIENTS_FILE" )
  fi
  chmod 600 "$HV_CLIENTS_FILE"
}

# next_client_address <prefix> -> 10.66.66.N, skipping addresses already in
# use in the registry *and* in wg0.conf (in case someone hand-edited it).
next_client_address() {
  local prefix="$1" n=2 used
  clients_file_init
  used="$( { cut -f3 "$HV_CLIENTS_FILE" 2>/dev/null || true
             conf_get_all "$(wg_conf_path)" AllowedIPs 2>/dev/null || true
           } | tr ',' '\n' | sed 's#/.*##' | awk -F. 'NF==4 { print $4 }' | sort -n | uniq )"
  while [ "$n" -le 254 ]; do
    if ! printf '%s\n' "$used" | grep -qx -- "$n"; then
      printf '%s.%d' "$prefix" "$n"
      return 0
    fi
    n=$((n + 1))
  done
  die "The ${prefix}.0/24 pool is exhausted; remove unused clients first."
}

# Registry columns: name <TAB> public-key <TAB> tunnel-ip <TAB> created-utc
lookup_client() {
  local name="$1"
  [ -s "$HV_CLIENTS_FILE" ] || return 1
  awk -F'\t' -v n="$name" '$1==n { print; found=1; exit } END { exit !found }' "$HV_CLIENTS_FILE"
}

validate_client_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$ ]] \
    || die "Invalid client name '$1'. Use 1-32 chars: letters, digits, dot, dash, underscore."
}

# human_bytes <n> -> "12.34 MiB"
human_bytes() {
  awk -v b="${1:-0}" 'BEGIN{
    split("B KiB MiB GiB TiB", u, " "); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i]
  }'
}

# rel_time <unix-ts> -> "3m ago" / "never"
rel_time() {
  local then="${1:-0}" now d
  now="$(date +%s)"
  if [ "$then" -le 0 ]; then printf 'never'; return 0; fi
  d=$(( now - then ))
  if   [ "$d" -lt 0 ];     then printf 'just now'
  elif [ "$d" -lt 60 ];    then printf '%ds ago' "$d"
  elif [ "$d" -lt 3600 ];  then printf '%dm ago' $(( d / 60 ))
  elif [ "$d" -lt 86400 ]; then printf '%dh ago' $(( d / 3600 ))
  else                          printf '%dd ago' $(( d / 86400 ))
  fi
}

# render_client_config <name> <priv> <addr> <server-pub> <psk> <endpoint> <port> <dns>
render_client_config() {
  local name="$1" priv="$2" addr="$3" spub="$4" psk="$5" endpoint="$6" port="$7" dns="${8:-}"

  # TLS mode: WireGuard talks to a local wstunnel client on loopback instead of
  # straight to the internet, and the MTU is lowered to absorb the TLS +
  # WebSocket + TCP headers that now sit on top of the WireGuard packet.
  local tls_on=0 tls_port="" tls_sni="" tls_path="" mtu="$HV_MTU"
  if [ -r "${HV_ETC_DIR:-/etc/homevpn}/tls.env" ] && \
     grep -q '^HV_TLS_ENABLED=1' "${HV_ETC_DIR:-/etc/homevpn}/tls.env" 2>/dev/null; then
    tls_on=1
    tls_port="$(sed -n 's/^HV_TLS_PORT=//p' "${HV_ETC_DIR}/tls.env" | head -1 | tr -d '"')"
    tls_sni="$(sed -n 's/^HV_TLS_SNI=//p'  "${HV_ETC_DIR}/tls.env" | head -1 | tr -d '"')"
    tls_path="$(sed -n 's/^HV_TLS_PATH=//p' "${HV_ETC_DIR}/tls.env" | head -1 | tr -d '"')"
    local tls_mtu
    tls_mtu="$(sed -n 's/^HV_TLS_MTU=//p' "${HV_ETC_DIR}/tls.env" | head -1 | tr -d '"')"
    [ -n "$tls_mtu" ] && mtu="$tls_mtu"
  fi

  cat <<EOF
# ---------------------------------------------------------------------------
# HomeVPN client: ${name}
# Generated $(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
  if [ "$tls_on" -eq 1 ]; then
    cat <<EOF
#
# This profile runs through the TLS tunnel. WireGuard's traffic is wrapped in
# TLS + WebSocket, so start the wstunnel client on this machine FIRST:
#
#   wstunnel client -L "udp://1270:127.0.0.1:51820?timeout_sec=0" \\
EOF
    [ -n "$tls_sni" ]  && printf '#       --tls-sni-override %s \\\n' "$tls_sni"
    [ -n "$tls_path" ] && printf '#       --http-upgrade-path-prefix %s \\\n' "$tls_path"
    printf '#       wss://%s:%s\n' "$endpoint" "${tls_port:-443}"
    cat <<EOF
#
# Then import this file as usual. The Endpoint below points at that local
# client, not at the internet.
# ---------------------------------------------------------------------------
[Interface]
PrivateKey = ${priv}
Address = ${addr}/32
# Lowered from ${HV_MTU} to leave room for TLS + WebSocket + TCP.
MTU = ${mtu}
EOF
  else
    cat <<EOF
# Import with the WireGuard app -> "Import tunnel(s) from file", or place it
# in /etc/wireguard/ on a Linux client and run: wg-quick up ${name}
# ---------------------------------------------------------------------------
[Interface]
PrivateKey = ${priv}
Address = ${addr}/32
MTU = ${mtu}
EOF
  fi

  if [ -n "$dns" ]; then printf 'DNS = %s\n' "$dns"; fi
  cat <<EOF

[Peer]
PublicKey = ${spub}
PresharedKey = ${psk}
EOF
  if [ "$tls_on" -eq 1 ]; then
    cat <<EOF
# Points at the wstunnel client on this machine, which forwards to
# ${endpoint}:${tls_port:-443} over TLS.
Endpoint = 127.0.0.1:1270
EOF
  else
    printf 'Endpoint = %s:%s\n' "$endpoint" "$port"
  fi
  cat <<EOF
AllowedIPs = ${HV_ALLOWED_IPS}
PersistentKeepalive = ${HV_KEEPALIVE}
EOF
}
