#!/usr/bin/env bash
# Integration test: actually runs install.sh end-to-end inside a mount
# namespace, with the system mutated. Requires root + unshare (Linux).
#
#   sudo ./tests/integration-test.sh
#
# Nothing outside the namespace is modified: /etc/homevpn, /etc/wireguard,
# /etc/systemd/system, /etc/sysctl.d, /opt and /usr/local/bin are all
# replaced by fresh tmpfs mounts inside the namespace.
set -uo pipefail

REPO="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
  echo "This test needs root (it uses unshare -m). Try: sudo $0" >&2
  exit 77
fi
if ! unshare -m true 2>/dev/null; then
  echo "unshare -m is not available here; skipping." >&2
  exit 77
fi

STUB="$(mktemp -d)"
trap 'rm -rf "$STUB"' EXIT
mkdir -p "$STUB/bin"

# --- stubs -----------------------------------------------------------------
cat > "$STUB/bin/wg" <<'EOF'
#!/usr/bin/env bash
STATE=/tmp/hv-wg-state
mkdir -p "$STATE"
case "${1:-}" in
  genkey|genpsk) head -c 32 /dev/urandom | base64 ;;
  pubkey)        in="$(cat)"; printf '%s\n' "$(printf '%s' "$in" | sha256sum | cut -c1-43 | tr '0-9' 'A-J')=" ;;
  show)
    [ "${2:-}" = "wg0" ] || exit 0
    case "${3:-}" in
      public-key) echo "SERVERPUB0000000000000000000000000000000000=" ;;
      dump)       printf 'PRIV=	SERVERPUB0000000000000000000000000000000000=	6066	off\n' ;;
      latest-handshakes|peers|endpoints) : ;;
      *) : ;;
    esac
    ;;
  set) : ;;
  *) : ;;
esac
EOF

cat > "$STUB/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> /tmp/hv-systemctl.log
case "${1:-}" in
  is-active|is-enabled) exit 0 ;;
  show) echo 4194304 ;;
  *) exit 0 ;;
esac
EOF

cat > "$STUB/bin/sysctl" <<'EOF'
#!/usr/bin/env bash
echo "sysctl $*" >> /tmp/hv-sysctl.log
exit 0
EOF

printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/bin/modprobe"
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/bin/apt-get"
printf '#!/usr/bin/env bash\necho "[QR]"\n' > "$STUB/bin/qrencode"
cat > "$STUB/bin/ss" <<'EOF'
#!/usr/bin/env bash
echo "UNCONN 0 0 0.0.0.0:6066 0.0.0.0:*"
EOF
chmod +x "$STUB"/bin/*

# --- run the whole scenario inside one mount namespace ---------------------
cat > "$STUB/scenario.sh" <<'SCENARIO'
#!/usr/bin/env bash
set -uo pipefail
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[1;32mok\033[0m   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[1;31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
has()  { if grep -Eq "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1" "no /$3/ in $2"; fi; }
lacks(){ if grep -Eq "$3" "$2" 2>/dev/null; then bad "$1" "$2 has /$3/"; else ok "$1"; fi; }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }

# Redirect everything the installer touches into tmpfs.
mount -t tmpfs none /run
mkdir -p /run/systemd/system /run/lock
mount -t tmpfs none /etc/wireguard
mount -t tmpfs none /etc/homevpn
mount -t tmpfs none /etc/systemd/system
mount -t tmpfs none /etc/sysctl.d
mount -t tmpfs none /opt
mount -t tmpfs none /usr/local/bin
# Pretend forwarding is on (the installer aborts if it is off).
if [ "$(cat /proc/sys/net/ipv4/ip_forward)" != "1" ]; then
  echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
fi

export PATH="$STUB/bin:$PATH"
export DEBIAN_FRONTEND=noninteractive

printf '\n\033[1;36m1. Fresh install (unattended)\033[0m\n'
if out="$("$REPO/install.sh" --yes --port 6066 --endpoint 203.0.113.7 --skip-apt --no-firewall 2>&1)"; then
  ok "install.sh exits 0"
else
  bad "install.sh exits 0" "$(printf '%s' "$out" | tail -12)"
  printf '%s\n' "$out" | tail -25
fi
printf '%s\n' "$out" | grep -q 'HomeVPN .* installed' && ok "prints the success banner" || bad "prints the success banner"

[ -f /etc/homevpn/homevpn.env ] && ok "env file created" || bad "env file created"
[ -f /etc/wireguard/wg0.conf ]  && ok "wg0.conf created"  || bad "wg0.conf created"
[ -x /usr/local/bin/hvctl ]     && ok "hvctl linked"      || bad "hvctl linked"
[ -f /etc/systemd/system/homevpn@.service ] && ok "systemd unit installed" || bad "systemd unit installed"
[ -f /etc/sysctl.d/99-homevpn.conf ] && ok "sysctl drop-in installed" || bad "sysctl drop-in installed"
[ -d /opt/homevpn/scripts ]     && ok "scripts installed to /opt" || bad "scripts installed to /opt"

has "wg0.conf has ListenPort 6066" /etc/wireguard/wg0.conf '^ListenPort = 6066$'
has "wg0.conf has the server address" /etc/wireguard/wg0.conf '^Address = 10\.66\.66\.1/24$'
has "wg0.conf has a PrivateKey"       /etc/wireguard/wg0.conf '^PrivateKey = .+'
has "wg0.conf has NAT rules"          /etc/wireguard/wg0.conf 'MASQUERADE|masquerade'
has "wg0.conf has MTU 1420"           /etc/wireguard/wg0.conf '^MTU = 1420$'
has "env has the endpoint"            /etc/homevpn/homevpn.env '^HV_ENDPOINT="203\.0\.113\.7"$'
has "env has the port"                /etc/homevpn/homevpn.env '^HV_LISTEN_PORT="6066"$'
has "sysctl enables forwarding"       /etc/sysctl.d/99-homevpn.conf '^net\.ipv4\.ip_forward = 1$'
has "unit runs wg-quick"              /etc/systemd/system/homevpn@.service 'ExecStart=/usr/bin/wg-quick up %i'
has "unit caps memory"                /etc/systemd/system/homevpn@.service 'MemoryMax='

eq "env file is mode 600"        "600" "$(stat -c %a /etc/homevpn/homevpn.env)"
eq "wg0.conf is mode 600"        "600" "$(stat -c %a /etc/wireguard/wg0.conf)"
eq "server key is mode 600"      "600" "$(stat -c %a /etc/wireguard/homevpn-server.key)"
eq "state dir is mode 700"       "700" "$(stat -c %a /etc/wireguard)"
grep -q 'systemctl restart homevpn@wg0' /tmp/hv-systemctl.log && ok "service was started" || bad "service was started" "$(cat /tmp/hv-systemctl.log)"

printf '\n\033[1;36m2. Client lifecycle\033[0m\n'
out="$(hvctl add-client phone 2>&1)"
[ -f /etc/wireguard/clients/phone.conf ] && ok "client config written" || bad "client config written" "$out"
has "client has Endpoint"    /etc/wireguard/clients/phone.conf 'Endpoint = 203\.0\.113\.7:6066'
has "client has AllowedIPs"  /etc/wireguard/clients/phone.conf 'AllowedIPs = 0\.0\.0\.0/0'
has "client has a DNS"       /etc/wireguard/clients/phone.conf '^DNS = 1\.1\.1\.1$'
has "client has keepalive"   /etc/wireguard/clients/phone.conf 'PersistentKeepalive = 25'
eq  "client config is mode 600" "600" "$(stat -c %a /etc/wireguard/clients/phone.conf)"
has "peer added to wg0.conf" /etc/wireguard/wg0.conf '^\[Peer\]'

out="$(hvctl add-client laptop 2>&1)"
eq "second client gets .3" "1" "$(grep -c '^AllowedIPs = 10.66.66.3/32' /etc/wireguard/wg0.conf)"
eq "rejects a duplicate name" "1" "$(hvctl add-client phone 2>&1 | grep -c 'already exists')"
eq "rejects a bad name"       "1" "$(hvctl add-client 'bad name' 2>&1 | grep -c 'Invalid client name')"

out="$(hvctl list 2>&1)"
printf '%s' "$out" | grep -q 'phone'  && ok "list shows phone"  || bad "list shows phone"  "$out"
printf '%s' "$out" | grep -q 'laptop' && ok "list shows laptop" || bad "list shows laptop" "$out"

printf '\n\033[1;36m3. Revocation\033[0m\n'
before="$(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf)"
out="$(hvctl remove-client phone 2>&1)"
after="$(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf)"
eq "one peer block fewer" "$((before-1))" "$after"
lacks "phone peer removed from wg0.conf" /etc/wireguard/wg0.conf '10\.66\.66\.2/32'
has   "laptop peer survives"             /etc/wireguard/wg0.conf '10\.66\.66\.3/32'
[ -f /etc/wireguard/clients/phone.conf ] && bad "phone config removed" || ok "phone config removed"
lacks "phone gone from the registry" /etc/wireguard/homevpn-clients.tsv '^phone'
has   "interface section survived"   /etc/wireguard/wg0.conf '^\[Interface\]'
has   "NAT survived"                 /etc/wireguard/wg0.conf 'MASQUERADE|masquerade'

printf '\n\033[1;36m4. Config changes\033[0m\n'
hvctl set-endpoint vpn.example.com >/dev/null 2>&1
has "endpoint updated in env" /etc/homevpn/homevpn.env '^HV_ENDPOINT="vpn\.example\.com"$'
out="$(hvctl add-client tablet 2>&1)"
has "new client uses the new endpoint" /etc/wireguard/clients/tablet.conf 'Endpoint = vpn\.example\.com:6066'

hvctl set-port 443 >/dev/null 2>&1
has "port updated in env"     /etc/homevpn/homevpn.env '^HV_LISTEN_PORT="443"$'
has "ListenPort updated in wg0.conf" /etc/wireguard/wg0.conf '^ListenPort = 443$'

printf '\n\033[1;36m5. Re-running the installer keeps state\033[0m\n'
key_before="$(grep '^PrivateKey' /etc/wireguard/wg0.conf)"
peers_before="$(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf)"
"$REPO/install.sh" --yes --port 6066 --endpoint 198.51.100.9 --skip-apt --no-firewall >/dev/null 2>&1
key_after="$(grep '^PrivateKey' /etc/wireguard/wg0.conf)"
eq "server key survives a re-run"   "$key_before" "$key_after"
eq "peers survive a re-run"         "$peers_before" "$(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf)"
has "existing config wins over new flags" /etc/homevpn/homevpn.env '^HV_ENDPOINT="vpn\.example\.com"$'

printf '\n\033[1;36m6. --reset-config rotates the server key\033[0m\n'
"$REPO/install.sh" --yes --port 6066 --endpoint 203.0.113.7 --reset-config --skip-apt --no-firewall >/dev/null 2>&1
key_reset="$(grep '^PrivateKey' /etc/wireguard/wg0.conf)"
if [ "$key_before" != "$key_reset" ]; then ok "server key rotated"; else bad "server key rotated"; fi
ls /etc/wireguard/wg0.conf.bak.* >/dev/null 2>&1 && ok "old config backed up" || bad "old config backed up"

printf '\n\033[1;36m7. doctor runs\033[0m\n'
out="$(hvctl doctor 2>&1)"
printf '%s' "$out" | grep -q 'HomeVPN doctor' && ok "doctor produces a report" || bad "doctor produces a report" "$out"
printf '%s' "$out" | grep -qE '\[  (pass|FAIL|warn) \]' && ok "doctor uses pass/fail markers" || bad "doctor uses pass/fail markers"

printf '\n\033[1;36m8. status runs\033[0m\n'
out="$(hvctl status 2>&1)"
printf '%s' "$out" | grep -q 'HomeVPN' && ok "status prints a header" || bad "status prints a header" "$out"

printf '\n=====================================\n'
printf '  passed: %d   failed: %d\n' "$PASS" "$FAIL"
printf '=====================================\n\n'
[ "$FAIL" -eq 0 ]
SCENARIO

chmod +x "$STUB/scenario.sh"
export STUB REPO
unshare -m --propagation private bash "$STUB/scenario.sh"
