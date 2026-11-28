#!/usr/bin/env bash
# Integration test for the web panel against the REAL helper and REAL hvctl,
# inside a mount namespace. Stubs only the kernel-facing bits (wg, systemctl,
# curl) so no root, no WireGuard and no systemd are required.
#
#   sudo ./tests/integration-web.sh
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

cat > "$STUB/bin/wg" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  # Exactly 44 chars: 43 base64 characters plus one '=' pad.
  genkey|genpsk) printf '%s=\n' "$(head -c 32 /dev/urandom | base64 | tr -d '\n=' | cut -c1-43)" ;;
  pubkey)        in="$(cat)"; printf '%s=\n' "$(printf '%s' "$in" | sha256sum | cut -c1-43 | tr '0-9' 'A-J')" ;;
  show)
    [ "${2:-}" = "wg0" ] || exit 0
    case "${3:-}" in
      public-key) echo "SERVERPUB0000000000000000000000000000000000=" ;;
      dump)
        # Mimic the real format: line 1 is the INTERFACE (private key, public
        # key, listen port, fwmark - no peer fields), followed by one line per
        # peer. Peer lines come from $FAKE_PEERS_FILE so counts are assertable.
        printf 'PRIV=\tSERVERPUB0000000000000000000000000000000000=\t6066\toff\n'
        if [ -n "${FAKE_PEERS_FILE:-}" ] && [ -r "$FAKE_PEERS_FILE" ]; then
          cat "$FAKE_PEERS_FILE"
        fi
        ;;
      *) : ;;
    esac ;;
  *) : ;;
esac
EOF

cat > "$STUB/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  is-active|is-enabled) exit 0 ;;
  show)
    # Mimic `systemctl show -p MemoryCurrent --value` for a Type=oneshot unit
    # that has already exited: the real tool prints the literal "[not set]".
    # Set FAKE_MEM=value to simulate a unit with a live process instead.
    if [ "${FAKE_MEM:-notset}" = "value" ]; then
      echo 5242880
    else
      echo "[not set]"
    fi
    ;;
  *) exit 0 ;;
esac
EOF

printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/bin/modprobe"
printf '#!/usr/bin/env bash\necho 203.0.113.7\n' > "$STUB/bin/curl"
chmod +x "$STUB"/bin/*

cat > "$STUB/scenario.sh" <<'SCENARIO'
#!/usr/bin/env bash
set -uo pipefail
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[1;32mok\033[0m   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[1;31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
has() { if grep -Eq "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1" "no /$3/ in $2"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }

mount -t tmpfs none /run
mkdir -p /run/systemd/system
mount -t tmpfs none /etc/wireguard
mount -t tmpfs none /etc/homevpn
mount -t tmpfs none /etc/systemd/system
mount -t tmpfs none /etc/sysctl.d
mount -t tmpfs none /opt
mount -t tmpfs none /usr/local/bin

export PATH="$STUB/bin:$PATH"

printf '\n\033[1;36m1. Install with the web panel\033[0m\n'
if out="$("$REPO/install.sh" --yes --with-web --web-port 6067 --endpoint 203.0.113.7 \
          --skip-apt --no-firewall --no-start 2>&1)"; then
  ok "install.sh --with-web exits 0"
else
  bad "install.sh --with-web exits 0" "$(printf '%s' "$out" | tail -8 | tr '\n' ' ')"
  printf '%s\n' "$out" | tail -25
fi

[ -f /etc/homevpn/web.env ]            && ok "web.env written"        || bad "web.env written"
[ -f /usr/local/bin/hvctl ]            && ok "hvctl linked"           || bad "hvctl linked"
[ -x /opt/homevpn/scripts/web-helper.sh ] && ok "helper installed"    || bad "helper installed"
[ -x /opt/homevpn/web/homevpn-web.py ]    && ok "web app installed"   || bad "web app installed"
[ -f /opt/homevpn/web/index.html ]        && ok "index.html installed" || bad "index.html installed"
[ -f /etc/systemd/system/homevpn-web.service ] && ok "web unit installed" || bad "web unit installed"
[ -f /etc/sudoers.d/homevpn-web ]         && ok "sudoers rule written" || bad "sudoers rule written"

has "sudoers grants only the helper" /etc/sudoers.d/homevpn-web 'NOPASSWD: /opt/homevpn/scripts/web-helper\.sh'
has "web.env has a username"         /etc/homevpn/web.env '^WEB_USER='
has "web.env has a password"         /etc/homevpn/web.env '^WEB_PASSWORD=.+'
has "web.env has port 6067"          /etc/homevpn/web.env '^WEB_PORT=6067$'

pw="$(sed -n 's/^WEB_PASSWORD=//p' /etc/homevpn/web.env)"
[ "${#pw}" -ge 16 ] && ok "generated password is >= 16 chars (${#pw})" || bad "generated password length" "$pw"
case "$pw" in */*|*+*|*=*) bad "password avoids base64 punctuation" "$pw" ;; *) ok "password avoids base64 punctuation" ;; esac

eq "web.env is not world-readable" "640" "$(stat -c %a /etc/homevpn/web.env)"

printf '\n\033[1;36m2. Helper operations (what the panel calls)\033[0m\n'
H=/opt/homevpn/scripts/web-helper.sh

out="$("$H" status 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  bad "helper status exits 0" "exit=$rc"
  # Reproduce with a trace so the failing line is visible.
  printf '       trace tail:\n'
  bash -x "$H" status 2>&1 | tail -12 | sed 's/^/         /'
else
  ok "helper status exits 0"
fi
printf '%s' "$out" | grep -q '^up=yes'            && ok "status reports up=yes"      || bad "status reports up=yes" "$(printf '%s' "$out" | head -3)"
printf '%s' "$out" | grep -q '^listen_port=6066'  && ok "status reports the port"    || bad "status reports the port" "$(printf '%s' "$out" | head -3)"
printf '%s' "$out" | grep -q '^server_pub=.\{44\}' && ok "status reports a server key" || bad "status reports a server key" "$(printf '%s' "$out" | head -3)"

# Regression: `wg show dump` starts with the INTERFACE line. With no peers
# configured, that header must not be counted as a peer - this is what made the
# panel report "4 clients" while only 3 users existed.
eq "peers is 0 when no peer exists (header skipped)" "0" \
   "$(printf '%s' "$out" | sed -n 's/^peers=//p')"
eq "active is 0 when no peer is live" "0" \
   "$(printf '%s' "$out" | sed -n 's/^active=//p')"
eq "rx/tx stay 0 (header carries no counters)" "0 0" \
   "$(printf '%s' "$out" | sed -n 's/^rx=//p; s/^tx=//p' | tr '\n' ' ' | sed 's/ *$//')"

# Memory: a oneshot unit has no resident process, so MemoryCurrent is
# "[not set]". That must be reported as an empty value plus mem_state, never
# as a fake zero, or the UI cannot explain why there is nothing to show.
eq "mem is empty (not 0) for a oneshot unit" "" "$(printf '%s' "$out" | sed -n 's/^mem=//p')"
eq "mem_state says no-process" "no-process" "$(printf '%s' "$out" | sed -n 's/^mem_state=//p')"

out_mem="$(FAKE_MEM=value "$H" status 2>&1)"
eq "mem is reported when the unit has a process" "5242880" \
   "$(printf '%s' "$out_mem" | sed -n 's/^mem=//p')"
eq "mem_state is ok when accounting works" "ok" \
   "$(printf '%s' "$out_mem" | sed -n 's/^mem_state=//p')"

out="$("$H" add phone 2>&1)"
printf '%s' "$out" | head -1 | grep -q '^OK	10\.66\.66\.2$' && ok "add returns OK <ip>" || bad "add returns OK <ip>" "$(printf '%s' "$out" | head -1)"
printf '%s' "$out" | grep -q '^---CONF---$'                 && ok "add emits the config marker" || bad "add emits the config marker"
printf '%s' "$out" | grep -q '^PrivateKey = .\{44\}$'       && ok "config has a full-length key" || bad "config has a full-length key"
printf '%s' "$out" | grep -q '^Endpoint = 203\.0\.113\.7:6066$' && ok "config has the endpoint" || bad "config has the endpoint"

out="$("$H" list 2>&1)"
printf '%s' "$out" | awk -F'\t' 'NF==8' | grep -q '^phone' && ok "list emits 8 TSV fields" || bad "list emits 8 TSV fields" "$out"
eq "list has exactly one client" "1" "$(printf '%s' "$out" | awk -F'\t' 'NF==8' | wc -l)"

out="$("$H" conf phone 2>&1)"
printf '%s' "$out" | grep -q '^\[Interface\]' && ok "conf returns the file" || bad "conf returns the file"

printf '\n\033[1;36m2b. Peer counting with live peers\033[0m\n'
# The exact shape of the original bug: one configured peer must count as 1,
# not 2 (interface header) - and two peers must count as 2, not 3.
cat > "$STUB/peers-one.tsv" <<'EOF'
PEER1PUB00000000000000000000000000000000000=	203.0.113.9:51820	PSK1=	10.66.66.2/32	1700000000	1024	2048	25
EOF
cat > "$STUB/peers-two.tsv" <<'EOF'
PEER1PUB00000000000000000000000000000000000=	203.0.113.9:51820	PSK1=	10.66.66.2/32	1700000000	1024	2048	25
PEER2PUB00000000000000000000000000000000000=	203.0.113.10:51820	PSK2=	10.66.66.3/32	0	0	0	off
EOF

out="$(FAKE_PEERS_FILE="$STUB/peers-one.tsv" "$H" status 2>&1)"
eq "one peer counts as exactly 1" "1" "$(printf '%s' "$out" | sed -n 's/^peers=//p')"
eq "one live peer counts as active=1" "1" "$(printf '%s' "$out" | sed -n 's/^active=//p')"
eq "counters sum only the peer line" "1024 2048" \
   "$(printf '%s' "$out" | sed -n 's/^rx=//p; s/^tx=//p' | tr '\n' ' ' | sed 's/ *$//')"

out="$(FAKE_PEERS_FILE="$STUB/peers-two.tsv" "$H" status 2>&1)"
eq "two peers count as exactly 2" "2" "$(printf '%s' "$out" | sed -n 's/^peers=//p')"
eq "only the live peer is active" "1" "$(printf '%s' "$out" | sed -n 's/^active=//p')"

printf '\n\033[1;36m3. Helper rejects hostile input\033[0m\n'
for bad_name in '../etc/passwd' 'a/b' '-x' 'has space' 'semi;colon' '$(id)' ''; do
  if "$H" add "$bad_name" >/dev/null 2>&1; then
    bad "helper rejects name '${bad_name}'"
  else
    ok "helper rejects name '${bad_name}'"
  fi
done
if "$H" conf '../../../etc/shadow' >/dev/null 2>&1; then
  bad "helper rejects traversal in conf"
else
  ok "helper rejects traversal in conf"
fi
if "$H" add evil 'not-an-ip' >/dev/null 2>&1; then
  bad "helper rejects a bad DNS value"
else
  ok "helper rejects a bad DNS value"
fi
if "$H" bogus-op >/dev/null 2>&1; then
  bad "helper rejects unknown operations"
else
  ok "helper rejects unknown operations"
fi

printf '\n\033[1;36m4. Web app configuration check\033[0m\n'
if WEB_ENV_FILE=/etc/homevpn/web.env INSTALL_DIR=/opt/homevpn \
   python3 /opt/homevpn/web/homevpn-web.py --check-config >/dev/null 2>&1; then
  ok "--check-config passes with a real config"
else
  bad "--check-config passes with a real config"
fi

printf '\n\033[1;36m5. hvctl web subcommands\033[0m\n'
out="$(hvctl web url 2>&1)"
printf '%s' "$out" | grep -Eq '^http://.+:6067/$' && ok "hvctl web url prints the URL" || bad "hvctl web url prints the URL" "$out"

out="$(hvctl web status 2>&1)"
printf '%s' "$out" | grep -q '6067' && ok "hvctl web status shows the port" || bad "hvctl web status shows the port" "$out"

out="$(hvctl web help 2>&1)"
printf '%s' "$out" | grep -q 'reset-password' && ok "hvctl web help documents reset-password" || bad "hvctl web help documents reset-password"

out="$(hvctl help 2>&1)"
printf '%s' "$out" | grep -q 'web reset-password' && ok "hvctl help lists the web commands" || bad "hvctl help lists the web commands"

old_pw="$(sed -n 's/^WEB_PASSWORD=//p' /etc/homevpn/web.env)"
hvctl web reset-password <<< "brand-new-password" >/dev/null 2>&1
new_pw="$(sed -n 's/^WEB_PASSWORD=//p' /etc/homevpn/web.env)"
eq "reset-password sets the new value" "brand-new-password" "$new_pw"
[ "$old_pw" != "$new_pw" ] && ok "reset-password actually changes it" || bad "reset-password actually changes it"

printf '\n\033[1;36m6. Reinstall keeps the password\033[0m\n'
"$REPO/install.sh" --yes --with-web --web-port 6067 --endpoint 203.0.113.7 \
  --skip-apt --no-firewall --no-start >/dev/null 2>&1
eq "password survives a re-run" "brand-new-password" "$(sed -n 's/^WEB_PASSWORD=//p' /etc/homevpn/web.env)"

printf '\n=====================================\n'
printf '  passed: %d   failed: %d\n' "$PASS" "$FAIL"
printf '=====================================\n\n'
[ "$FAIL" -eq 0 ]
SCENARIO

chmod +x "$STUB/scenario.sh"
export STUB REPO
unshare -m --propagation private bash "$STUB/scenario.sh"
