#!/usr/bin/env bash
# Item 8: validate OLLAMA_HOSTS, add missing LAN-range blocks, fail closed if iptables is absent.
source "$(dirname "$0")/lib.sh"

# shellcheck source=/dev/null
source "$REPO_ROOT/entrypoint.sh"

fake="$TEST_TMP/fake-iptables"
log="$TEST_TMP/iptables.log"
cat > "$fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exit 0
EOF
chmod +x "$fake"
IPTABLES_BIN="$fake"
IP6TABLES_BIN="$fake"
IPTABLES_LOG="$log"

# Valid exact IPs with default and explicit ports.
: > "$log"
OLLAMA_HOSTS="192.168.1.74, 192.168.1.180:11435" apply_network_rules
rules="$(cat "$log")"
assert_contains "$rules" "-A OUTPUT -d 192.168.1.74 -p tcp --dport 11434 -j ACCEPT" "first host allow rule wrong"
assert_contains "$rules" "-A OUTPUT -d 192.168.1.180 -p tcp --dport 11435 -j ACCEPT" "second host allow rule wrong"
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 \
           0.0.0.0/8 224.0.0.0/4 240.0.0.0/4 255.255.255.255/32; do
    assert_contains "$rules" "-A OUTPUT -d ${net} -j DROP" "missing DROP for ${net}"
done

got_host="$(OLLAMA_HOSTS="192.168.1.74, 192.168.1.180:11435" bash -c '
    source "'"$REPO_ROOT"'/entrypoint.sh"
    IPTABLES_BIN="'"$fake"'"
    apply_network_rules
    printf "%s" "$OLLAMA_HOST"
')"
assert_eq "$got_host" "http://192.168.1.74:11434" "OLLAMA_HOST export did not use the first host's own port"

# Invalid values must fail closed before any iptables rule is added.
for bad in "0.0.0.0/0" "192.168.1.0/24" "192.168.1.1:0" "192.168.1.1:65536" \
           "ollama.local" "192.168.1.1," "192.168.1.1:22,10.0.0.0/8" "999.1.1.1" "0.0.0.0"; do
    : > "$log"
    if OLLAMA_HOSTS="$bad" apply_network_rules >/dev/null 2>&1; then
        fail "accepted malformed OLLAMA_HOSTS: $bad"
    fi
    if [[ -s "$log" ]]; then
        fail "added iptables rules for malformed OLLAMA_HOSTS: $bad"
    fi
done

# Missing iptables binary must be an error, not a skipped firewall.
if IPTABLES_BIN="/nonexistent/iptables" apply_network_rules >/dev/null 2>&1; then
    fail "apply_network_rules succeeded without iptables"
fi

# Restricted egress modes: offline = loopback only, ollama = loopback + exact Ollama hosts.
unset OLLAMA_HOST
: > "$log"
AGENTSAFE_EGRESS=offline OLLAMA_HOSTS="" apply_network_rules
rules="$(cat "$log")"
assert_contains "$rules" "-P OUTPUT DROP" "offline mode did not set default DROP"
assert_contains "$rules" "-A OUTPUT -o lo -j ACCEPT" "offline mode did not allow loopback"
assert_not_contains "$rules" "-P OUTPUT ACCEPT" "offline mode allows outbound by default"
assert_not_contains "$rules" "--dport 11434 -j ACCEPT" "offline mode allowed Ollama"

: > "$log"
AGENTSAFE_EGRESS=ollama OLLAMA_HOSTS="192.168.1.74" apply_network_rules
rules="$(cat "$log")"
assert_contains "$rules" "-P OUTPUT DROP" "ollama mode did not set default DROP"
assert_contains "$rules" "-A OUTPUT -d 192.168.1.74 -p tcp --dport 11434 -j ACCEPT" \
    "ollama mode missing exact Ollama allow rule"
assert_not_contains "$rules" "-P OUTPUT ACCEPT" "ollama mode allows outbound by default"
assert_not_contains "$rules" "0.0.0.0/8" "ollama mode still relies on LAN blocks instead of default DROP"

: > "$log"
AGENTSAFE_EGRESS=offline OLLAMA_HOSTS="192.168.1.74" apply_network_rules_ipv6
v6rules="$(cat "$log")"
assert_contains "$v6rules" "-P OUTPUT DROP" "offline IPv6 mode did not set default DROP"
assert_not_contains "$v6rules" "ff00::/8" "offline IPv6 mode kept internet rules"

unset OLLAMA_HOST
: > "$log"
if AGENTSAFE_EGRESS=bogus apply_network_rules >/dev/null 2>&1; then
    fail "accepted invalid AGENTSAFE_EGRESS"
fi
if [[ -s "$log" ]]; then
    fail "added iptables rules for invalid AGENTSAFE_EGRESS"
fi

# IPv6 defense-in-depth ranges.
: > "$log"
apply_network_rules_ipv6
v6rules="$(cat "$log")"
assert_contains "$v6rules" "ff00::/8" "missing IPv6 multicast DROP"
assert_contains "$v6rules" "64:ff9b::/96" "missing IPv6 NAT64 DROP"

# Main must exit on missing firewall tools rather than continue with a warning.
entrypoint="$(cat "$REPO_ROOT/entrypoint.sh")"
assert_contains "$entrypoint" "ERROR: iptables not available" "missing iptables is not fatal in main"
assert_not_contains "$entrypoint" "skipping IPv4 network rules" "main still skips IPv4 rules with a warning"
assert_not_contains "$entrypoint" "skipping IPv6 network rules" "main still skips IPv6 rules with a warning"
