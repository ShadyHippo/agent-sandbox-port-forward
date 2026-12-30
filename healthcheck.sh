#!/bin/sh
# Docker healthcheck: IPv4 forwarding is on, the LAN IP is present, the
# upstream resolves, and our nftables table contains the DNAT, masquerade and
# fail-closed forward rules.

set -eu

LAN_IP="${LAN_IP:-192.168.0.25}"
UPSTREAM_HOST="${UPSTREAM_HOST:-codecontainer}"
TABLE="agent_sandbox"

is_ipv4() {
    case "${1:-}" in
        '' | *[!0-9.]*) return 1 ;;
    esac
    printf '%s\n' "$1" | awk -F. '
        NF == 4 &&
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ &&
        $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ &&
        $1 <= 255 && $2 <= 255 && $3 <= 255 && $4 <= 255 &&
        $1 > 0 && $1 < 224 && $1 != 127 && !($1 == 169 && $2 == 254) { ok = 1 }
        END { exit ok ? 0 : 1 }
    '
}

resolve_upstream() {
    {
        getent ahostsv4 "$UPSTREAM_HOST" 2>/dev/null || true
        getent hosts "$UPSTREAM_HOST" 2>/dev/null || true
    } | awk '{ print $1 }' | while IFS= read -r ip; do
        if is_ipv4 "$ip"; then
            printf '%s\n' "$ip"
        fi
    done | sort -u | head -n 1
}

find_lan_if() {
    ip -4 -o addr show 2>/dev/null | awk -v ip="$LAN_IP" '
        {
            name = $2
            sub(/@.*/, "", name)
            split($4, addr, "/")
            if (addr[1] == ip && name != "lo") { print name; found = 1; exit }
        }
        END { exit found ? 0 : 1 }
    '
}

[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || true)" = "1" ] || exit 1

lan_if="$(find_lan_if || true)"
[ -n "$lan_if" ] || exit 1

upstream_ip="$(resolve_upstream || true)"
[ -n "$upstream_ip" ] || exit 1

# The greps match nftables 1.1.3's normalized listing; the Dockerfile pins the
# package version, so re-verify on bumps.
rules="$(nft list table ip "$TABLE" 2>/dev/null || true)"
printf '%s\n' "$rules" | grep -Fq "iifname \"$lan_if\" ip daddr $LAN_IP dnat to $upstream_ip" || exit 1
printf '%s\n' "$rules" | grep -Fq "ip daddr $upstream_ip ct status dnat masquerade" || exit 1

forward="$(nft list chain ip "$TABLE" forward 2>/dev/null || true)"
printf '%s\n' "$forward" | grep -Fq "type filter hook forward priority filter; policy drop;" || exit 1
printf '%s\n' "$forward" | grep -Fq "ct state established,related accept" || exit 1
printf '%s\n' "$forward" | grep -Fq "ip daddr $upstream_ip ct status dnat accept" || exit 1

input_chain="$(nft list chain ip "$TABLE" input 2>/dev/null || true)"
printf '%s\n' "$input_chain" | grep -Fq "type filter hook input priority filter; policy drop;" || exit 1
printf '%s\n' "$input_chain" | grep -Fq 'iifname "lo" accept' || exit 1
printf '%s\n' "$input_chain" | grep -Fq "ct state established,related accept" || exit 1
exit 0
