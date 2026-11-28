#!/usr/bin/env bash
# smoke-test.sh - exercise the HomeVPN scripts without touching the system.
#
# Everything runs in a throw-away sandbox: no root, no systemd, no kernel
# module, no network. `wg`, `ip`, `systemctl`, `curl` and `qrencode` are
# stubbed so the address allocation, client generation, peer removal and
# config rendering can be tested on any Linux box or in CI.
#
#   ./tests/smoke-test.sh
#
# Exit code 0 = every assertion passed.
set -uo pipefail

REPO_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  \033[1;32mok\033[0m   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  \033[1;31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }
section() { printf '\n\033[1;36m%s\033[0m\n' "$1"; }

assert_eq() {
  local label="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then pass "$label"; else fail "$label" "want [$want] got [$got]"; fi
}
assert_match() {
  local label="$1" pat="$2" got="$3"
  if printf '%s' "$got" | grep -Eq "$pat"; then pass "$label"; else fail "$label" "no /$pat/ in: $got"; fi
}
assert_file_has() {
  if grep -Eq "$3" "$2" 2>/dev/null; then pass "$1"; else fail "$1" "$2 has no /$3/"; fi
}
assert_file_lacks() {
  if grep -Eq "$3" "$2" 2>/dev/null; then fail "$1" "$2 still has /$3/"; else pass "$1"; fi
}

# ---------------------------------------------------------------------------
section "0. Static checks"
# ---------------------------------------------------------------------------
for f in "${REPO_DIR}/install.sh" "${REPO_DIR}"/scripts/*.sh "${REPO_DIR}"/tests/*.sh; do
  if err="$(bash -n "$f" 2>&1)"; then
    pass "bash -n $(basename "$f")"
  else
    fail "bash -n $(basename "$f")" "$(printf '%s' "$err" | head -3)"
  fi
done

if grep -Rqs $'\r' "${REPO_DIR}/install.sh" "${REPO_DIR}/scripts"; then
  fail "no CRLF line endings" "run: git add --renormalize ."
else
  pass "no CRLF line endings"
fi

for f in install.sh scripts/lib.sh scripts/hvctl.sh scripts/doctor.sh tests/smoke-test.sh; do
  if [ -x "${REPO_DIR}/$f" ]; then pass "$f is executable"; else fail "$f is executable" "chmod +x $f"; fi
done

# ---------------------------------------------------------------------------
section "1. Sandbox with stubbed system commands"
# ---------------------------------------------------------------------------
mkdir -p "$WORK/bin" "$WORK/state" "$WORK/etc"
export PATH="$WORK/bin:$PATH"
export HV_STATE_DIR="$WORK/state"
export HV_ETC_DIR="$WORK/etc/homevpn"
export HV_ENV_FILE="$HV_ETC_DIR/homevpn.env"

cat > "$WORK/bin/wg" <<'STUB'
#!/usr/bin/env bash
# Minimal wireguard-tools stand-in.
case "${1:-}" in
  genkey|genpsk) printf '%s\n' "$(head -c 32 /dev/urandom | base64 | tr -d '\n')=" ;;
  pubkey)
    in="$(cat)"
    printf '%s\n' "$(printf '%s' "$in" | sha256sum | cut -c1-43 | tr '0-9' 'A-J')="
    ;;
  show)
    [ "${2:-}" = "wg0" ] || exit 1
    case "${3:-}" in
      public-key)        echo "SERVERPUBKEY000000000000000000000000000000=" ;;
      latest-handshakes) echo "LEGACYPEERKEY000000000000000000000000000000=	0" ;;
      peers)             echo "LEGACYPEERKEY000000000000000000000000000000=" ;;
      endpoints)         echo "LEGACYPEERKEY000000000000000000000000000000=	(none)" ;;
      dump)              printf 'PRIVKEY=	SERVERPUBKEY000000000000000000000000000000=	6066	off\n' ;;
      *)                 : ;;
    esac
    ;;
  *) : ;;
esac
STUB

cat > "$WORK/bin/ip" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"route show default"*)       echo "default via 192.168.1.1 dev eth0 proto dhcp metric 100" ;;
  *"-4 -o addr show dev eth0"*) echo "2: eth0    inet 192.168.1.50/24 brd 192.168.1.255 scope global dynamic eth0" ;;
  *"-br addr show wg0"*)        echo "wg0   UNKNOWN  10.66.66.1/24" ;;
  *) : ;;
esac
STUB

cat > "$WORK/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  is-active|is-enabled) echo active; exit 0 ;;
  show)                 echo 5242880 ;;
  *) exit 0 ;;
esac
STUB

printf '#!/usr/bin/env bash\nprintf %%s 203.0.113.7\n' > "$WORK/bin/curl"
printf '#!/usr/bin/env bash\necho "[QR CODE]"\n'        > "$WORK/bin/qrencode"
chmod +x "$WORK"/bin/*

cat > "$HV_ENV_FILE" <<'EOF'
HV_NAME=homevpn
HV_ENDPOINT=203.0.113.7
HV_LISTEN_PORT=6066
HV_LAN_CIDR=10.66.66.0/24
HV_DNS=1.1.1.1, 8.8.8.8
HV_MTU=1420
HV_KEEPALIVE=25
HV_ALLOWED_IPS=0.0.0.0/0
HV_CLIENT_DNS=1.1.1.1
HV_IFACE=wg0
EOF

# A server config that already contains one peer, so "remove one peer, keep
# the rest byte-for-byte" is really exercised.
cat > "$HV_STATE_DIR/wg0.conf" <<'EOF'
# HomeVPN server configuration
[Interface]
Address = 10.66.66.1/24
ListenPort = 6066
PrivateKey = c2VydmVycHJpdmF0ZWtleWZvcnRlc3RpbmcwMDAwMDA=
MTU = 1420

PostUp   = iptables -t nat -A POSTROUTING -s 10.66.66.0/24 -o eth0 -j MASQUERADE
PreDown  = iptables -t nat -D POSTROUTING -s 10.66.66.0/24 -o eth0 -j MASQUERADE

# client: legacy (added 2024-01-01T00:00:00Z)
[Peer]
PublicKey = LEGACYPEERKEY000000000000000000000000000000=
PresharedKey = LEGACYPSK000000000000000000000000000000=
AllowedIPs = 10.66.66.2/32
EOF

# shellcheck source=../scripts/lib.sh
. "${REPO_DIR}/scripts/lib.sh"
set +e   # lib.sh enables errexit; assertions handle their own failures

# ---------------------------------------------------------------------------
section "2. Address and parsing helpers"
# ---------------------------------------------------------------------------
assert_eq "net_prefix 10.66.66.0/24"    "10.66.66"  "$(net_prefix 10.66.66.0/24)"
assert_eq "net_prefix 192.168.99.0/24"  "192.168.99" "$(net_prefix 192.168.99.0/24)"
if ( net_prefix 10.66.66.0/16 ) >/dev/null 2>&1; then
  fail "net_prefix rejects non-/24"
else
  pass "net_prefix rejects non-/24"
fi

assert_eq "int_to_ip 167838209" "10.1.2.1"   "$(int_to_ip 167838209)"
assert_eq "ip_to_int 10.1.2.1"  "167838209"  "$(ip_to_int 10.1.2.1)"
assert_eq "ip round-trip 172.16.254.3" "172.16.254.3" "$(int_to_ip "$(ip_to_int 172.16.254.3)")"

for ip in 1.1.1.1 203.0.113.7 255.255.255.255; do
  if is_ipv4 "$ip"; then pass "is_ipv4 accepts $ip"; else fail "is_ipv4 accepts $ip"; fi
done
for ip in 256.1.1.1 1.1.1 1.1.1.1.1 abc ""; do
  if is_ipv4 "$ip"; then fail "is_ipv4 rejects '$ip'"; else pass "is_ipv4 rejects '$ip'"; fi
done

if is_private_ipv4 192.168.1.5; then pass "192.168/16 is private"; else fail "192.168/16 is private"; fi
if is_private_ipv4 10.0.0.1;    then pass "10/8 is private";       else fail "10/8 is private"; fi
if is_private_ipv4 172.20.3.4;  then pass "172.16/12 is private";  else fail "172.16/12 is private"; fi
if is_private_ipv4 100.72.1.1;  then pass "100.64/10 is CGNAT";    else fail "100.64/10 is CGNAT"; fi
if is_private_ipv4 203.0.113.7; then fail "203.0.113.7 is public"; else pass "203.0.113.7 is public"; fi
if is_private_ipv4 172.32.0.1;  then fail "172.32.0.1 is public";  else pass "172.32.0.1 is public"; fi

assert_eq "human_bytes 0"       "0 B"      "$(human_bytes 0)"
assert_eq "human_bytes 1024"    "1.00 KiB" "$(human_bytes 1024)"
assert_eq "human_bytes 1048576" "1.00 MiB" "$(human_bytes 1048576)"
assert_eq "human_bytes 5000000" "4.77 MiB" "$(human_bytes 5000000)"
assert_eq "rel_time 0 means never" "never" "$(rel_time 0)"
assert_match "rel_time(now-90) reads as minutes" "1m ago" "$(rel_time $(( $(date +%s) - 90 )))"

# ---------------------------------------------------------------------------
section "2b. wg0.conf value parsing (base64 padding regression)"
# ---------------------------------------------------------------------------
# awk -F' *= *' also splits on the '=' that pads a base64 key, truncating a
# 44-char WireGuard key to 43 and making `wg pubkey` fail with
# "Key is not the correct length or format". Guard against that returning.
cat > "$HV_STATE_DIR/parse.conf" <<'EOF'
# Server public key: IGNORE-ME
[Interface]
Address = 10.66.66.1/24
ListenPort = 6066
PrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=
MTU = 1420

[Peer]
AllowedIPs = 10.66.66.2/32
EOF

k="$(conf_get "$HV_STATE_DIR/parse.conf" PrivateKey)"
assert_eq "conf_get keeps all 44 chars of a key" "44" "${#k}"
assert_eq "conf_get keeps the base64 '=' padding" "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=" "$k"
assert_eq "conf_get does not match comment lines" "6066" "$(conf_get "$HV_STATE_DIR/parse.conf" ListenPort)"
assert_eq "conf_get_all reads AllowedIPs" "10.66.66.2/32" "$(conf_get_all "$HV_STATE_DIR/parse.conf" AllowedIPs)"

printf '[Interface]\nPrivateKey = yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=  \r\n' > "$HV_STATE_DIR/crlf.conf"
crlf_key="$(conf_get "$HV_STATE_DIR/crlf.conf" PrivateKey)"
assert_eq "conf_get strips trailing spaces and CR" "44" "${#crlf_key}"

# End-to-end: the key must survive the round trip through wg pubkey.
# Written to a scratch config so the fixtures used by later sections stay put.
if command -v wg >/dev/null 2>&1; then
  cp "$HV_STATE_DIR/parse.conf" "$HV_STATE_DIR/pubkeycheck.conf"
  derived="$(conf_get "$HV_STATE_DIR/pubkeycheck.conf" PrivateKey | wg pubkey 2>&1)"
  if [ -n "$derived" ] && [ "${#derived}" -eq 44 ]; then
    pass "wg pubkey accepts the stored PrivateKey"
  else
    fail "wg pubkey accepts the stored PrivateKey" "$derived"
  fi
  rm -f "$HV_STATE_DIR/pubkeycheck.conf"
else
  printf '  \033[1;33mskip\033[0m wg pubkey round trip (wg not installed)\n'
fi

# ---------------------------------------------------------------------------
section "3. Address allocation"
# ---------------------------------------------------------------------------
: > "$HV_STATE_DIR/homevpn-clients.tsv"
assert_eq "first client skips .1 and the existing .2" "10.66.66.3" "$(next_client_address 10.66.66)"

printf 'phone\tPUBPHONE=\t10.66.66.3\t2024-01-01T00:00:00Z\n' > "$HV_STATE_DIR/homevpn-clients.tsv"
assert_eq "allocation honours the registry" "10.66.66.4" "$(next_client_address 10.66.66)"

for i in $(seq 2 254); do printf 'c%s\tP%s=\t10.66.66.%s\t2024-01-01T00:00:00Z\n' "$i" "$i" "$i"; done \
  > "$HV_STATE_DIR/homevpn-clients.tsv"
if ( next_client_address 10.66.66 ) >/dev/null 2>&1; then
  fail "an exhausted pool errors out"
else
  pass "an exhausted pool errors out"
fi
: > "$HV_STATE_DIR/homevpn-clients.tsv"

# ---------------------------------------------------------------------------
section "4. Client config rendering"
# ---------------------------------------------------------------------------
conf="$(render_client_config phone "PRIVKEY=" "10.66.66.9" "SRVPUB=" "PSK=" "203.0.113.7" 6066 "1.1.1.1")"
assert_match "renders [Interface]"        '^\[Interface\]'            "$conf"
assert_match "renders Address /32"        'Address = 10.66.66.9/32'    "$conf"
assert_match "renders PrivateKey"         'PrivateKey = PRIVKEY='      "$conf"
assert_match "renders DNS"                'DNS = 1.1.1.1'              "$conf"
assert_match "renders MTU"                'MTU = 1420'                 "$conf"
assert_match "renders [Peer]"             '^\[Peer\]'                  "$conf"
assert_match "renders Endpoint:port"      'Endpoint = 203.0.113.7:6066' "$conf"
assert_match "renders PresharedKey"       'PresharedKey = PSK='        "$conf"
assert_match "renders AllowedIPs"         'AllowedIPs = 0.0.0.0/0'     "$conf"
assert_match "renders keepalive"          'PersistentKeepalive = 25'   "$conf"

conf2="$(render_client_config laptop "PK=" "10.66.66.10" "SP=" "PS=" "vpn.example.com" 443 "")"
if printf '%s' "$conf2" | grep -q '^DNS'; then
  fail "empty DNS omits the DNS line"
else
  pass "empty DNS omits the DNS line"
fi
assert_match "hostname endpoint renders" 'Endpoint = vpn.example.com:443' "$conf2"

# ---------------------------------------------------------------------------
section "5. Client name validation"
# ---------------------------------------------------------------------------
for n in phone laptop-1 my.phone under_score A1; do
  if ( validate_client_name "$n" ) >/dev/null 2>&1; then pass "accepts '$n'"; else fail "accepts '$n'"; fi
done
for n in "bad name" "with/slash" "" "-leading" "$(printf 'x%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33)"; do
  if ( validate_client_name "$n" ) >/dev/null 2>&1; then fail "rejects '${n:0:20}'"; else pass "rejects '${n:0:20}'"; fi
done

# ---------------------------------------------------------------------------
section "6. Peer removal keeps the rest of wg0.conf"
# ---------------------------------------------------------------------------
# The awk program below is byte-identical to the one in cmd_remove_client.
REMOVE_AWK='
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
    if (incomment) {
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
    if (buf == "") { print; next }
    buf = buf $0 "\n"
    if (ispeer && $0 ~ /^[[:space:]]*PublicKey[[:space:]]*=/) {
      v = $0
      sub(/^[^=]*=[[:space:]]*/, "", v)
      gsub(/[[:space:]]/, "", v)
      if (v == key) keep = 0
    }
  }
  END { flush() }
'

awk -v key="LEGACYPEERKEY000000000000000000000000000000=" "$REMOVE_AWK" \
  "$HV_STATE_DIR/wg0.conf" > "$WORK/removed.conf"

assert_file_has   "removal keeps [Interface]"      "$WORK/removed.conf" '^\[Interface\]'
assert_file_has   "removal keeps Address"          "$WORK/removed.conf" '^Address = 10.66.66.1/24'
assert_file_has   "removal keeps ListenPort"       "$WORK/removed.conf" '^ListenPort = 6066'
assert_file_has   "removal keeps the NAT PostUp"   "$WORK/removed.conf" 'POSTROUTING'
assert_file_lacks "removal drops the peer key"     "$WORK/removed.conf" 'LEGACYPEERKEY'
assert_file_lacks "removal drops its PSK"          "$WORK/removed.conf" 'LEGACYPSK'
assert_file_lacks "removal drops its comment"      "$WORK/removed.conf" '# client: legacy'

awk -v key="NOSUCHKEY=" "$REMOVE_AWK" "$HV_STATE_DIR/wg0.conf" > "$WORK/kept.conf"
if [ "$(md5sum < "$HV_STATE_DIR/wg0.conf")" = "$(md5sum < "$WORK/kept.conf")" ]; then
  pass "removing an unknown key is a no-op"
else
  fail "removing an unknown key is a no-op" "$(diff "$HV_STATE_DIR/wg0.conf" "$WORK/kept.conf" | head -5)"
fi

# Two peers: only the requested one disappears.
{ cat "$HV_STATE_DIR/wg0.conf"; printf '\n# client: second (added now)\n[Peer]\nPublicKey = SECONDKEY=\nPresharedKey = SECONDPSK=\nAllowedIPs = 10.66.66.3/32\n'; } > "$WORK/two.conf"
awk -v key="SECONDKEY=" "$REMOVE_AWK" "$WORK/two.conf" > "$WORK/two.out"
assert_file_lacks "second peer removed"        "$WORK/two.out" 'SECONDKEY'
assert_file_has   "first peer survives"        "$WORK/two.out" 'LEGACYPEERKEY'
assert_file_has   "interface survives"         "$WORK/two.out" '^\[Interface\]'

# ---------------------------------------------------------------------------
section "7. Registry lookups"
# ---------------------------------------------------------------------------
printf 'phone\tPUBPHONE=\t10.66.66.10\t2024-05-01T00:00:00Z\n' > "$HV_STATE_DIR/homevpn-clients.tsv"
printf 'laptop\tPUPLAPTOP=\t10.66.66.11\t2024-05-02T00:00:00Z\n' >> "$HV_STATE_DIR/homevpn-clients.tsv"

row="$(lookup_client phone)"
assert_match "lookup finds phone"           'PUBPHONE=' "$row"
assert_eq    "lookup returns the address"   "10.66.66.10" "$(printf '%s' "$row" | cut -f3)"
if lookup_client nosuch >/dev/null 2>&1; then fail "lookup misses unknown names"; else pass "lookup misses unknown names"; fi

# ---------------------------------------------------------------------------
section "8. env file round-trip"
# ---------------------------------------------------------------------------
HV_LISTEN_PORT=6066
HV_CLIENT_DNS=""
HV_DNS="1.1.1.1, 8.8.8.8"
HV_ALLOWED_IPS="0.0.0.0/0, ::/0"
save_env
assert_file_has "env keeps an empty HV_CLIENT_DNS"  "$HV_ENV_FILE" '^HV_CLIENT_DNS=""$'
assert_file_has "env keeps the listen port"         "$HV_ENV_FILE" '^HV_LISTEN_PORT="6066"$'
assert_file_has "env quotes a comma-separated list" "$HV_ENV_FILE" '^HV_DNS="1\.1\.1\.1, 8\.8\.8\.8"$'
assert_file_has "env keeps AllowedIPs with spaces"  "$HV_ENV_FILE" '^HV_ALLOWED_IPS="0\.0\.0\.0/0, ::/0"$'

# The written file must source cleanly and round-trip exactly.
# shellcheck disable=SC1090
( . "$HV_ENV_FILE"
  [ "$HV_ALLOWED_IPS" = "0.0.0.0/0, ::/0" ] &&
  [ "$HV_DNS" = "1.1.1.1, 8.8.8.8" ] &&
  [ -z "$HV_CLIENT_DNS" ] &&
  [ "$HV_LISTEN_PORT" = "6066" ] ) \
  && pass "env file sources back to the same values" \
  || fail "env file sources back to the same values"

perm="$(stat -c '%a' "$HV_ENV_FILE" 2>/dev/null || stat -f '%Lp' "$HV_ENV_FILE")"
assert_eq "env file is mode 600" "600" "$perm"

# ---------------------------------------------------------------------------
section "9. CLI surface"
# ---------------------------------------------------------------------------
out="$(INSTALL_DIR="$REPO_DIR" bash "${REPO_DIR}/scripts/hvctl.sh" version 2>&1)"
assert_match "hvctl version" "^hvctl " "$out"

out="$(INSTALL_DIR="$REPO_DIR" bash "${REPO_DIR}/scripts/hvctl.sh" help 2>&1)"
assert_match "help lists add-client"    "add-client"    "$out"
assert_match "help lists remove-client" "remove-client" "$out"
assert_match "help lists doctor"        "doctor"        "$out"
assert_match "help lists list"          "list"          "$out"

out="$(INSTALL_DIR="$REPO_DIR" bash "${REPO_DIR}/scripts/hvctl.sh" frobnicate 2>&1)"
assert_match "unknown command is reported" "Unknown command" "$out"

out="$(INSTALL_DIR="$REPO_DIR" bash "${REPO_DIR}/install.sh" --help 2>&1)"
assert_match "install --help documents --port"      '\-\-port'     "$out"
assert_match "install --help documents --endpoint"  '\-\-endpoint' "$out"
assert_match "install --help documents 6066"        '6066'         "$out"

out="$(INSTALL_DIR="$REPO_DIR" bash "${REPO_DIR}/install.sh" --bogus 2>&1)"
assert_match "install rejects unknown flags" "Unknown option" "$out"

# ---------------------------------------------------------------------------
section "10. Repository consistency"
# ---------------------------------------------------------------------------
readme="${REPO_DIR}/README.md"
if [ -f "$readme" ]; then
  assert_file_has "README documents port 6066"      "$readme" '6066'
  assert_file_has "README shows git clone"          "$readme" 'git clone'
  assert_file_has "README shows install.sh"         "$readme" 'install\.sh'
  assert_file_has "README shows add-client"         "$readme" 'add-client'
  assert_file_has "README shows hvctl doctor"       "$readme" 'doctor'
else
  fail "README.md exists"
fi

if [ -f "${REPO_DIR}/LICENSE" ]; then pass "LICENSE present"; else fail "LICENSE present"; fi
if [ -f "${REPO_DIR}/VERSION" ]; then pass "VERSION present"; else fail "VERSION present"; fi

# ---------------------------------------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
  section "11. shellcheck"
  for f in "${REPO_DIR}/install.sh" "${REPO_DIR}"/scripts/*.sh; do
    if out="$(shellcheck -S warning -e SC1090,SC1091 "$f" 2>&1)"; then
      pass "shellcheck $(basename "$f")"
    else
      fail "shellcheck $(basename "$f")" "$(printf '%s' "$out" | head -6)"
    fi
  done
else
  section "11. shellcheck"
  printf '  \033[1;33mskip\033[0m shellcheck not installed\n'
fi

# ---------------------------------------------------------------------------
printf '\n=====================================\n'
printf '  passed: %d   failed: %d\n' "$PASS" "$FAIL"
printf '=====================================\n\n'
[ "$FAIL" -eq 0 ]
