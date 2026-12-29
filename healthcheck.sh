#!/bin/sh
# Docker healthcheck: IPv4 forwarding is on, the LAN IP is present, the
# upstream resolves, and our nftables table contains the expected DNAT and
# masquerade rules.

set -eu

LAN_IP="${LAN_IP:-192.168.0.25}"
UPSTREAM_HOST="${UPSTREAM_HOST:-codecontainer}"
TABLE="agent_sandbox"

[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || true)" = "1" ] || exit 1
ip -4 -o addr show 2>/dev/null | grep -Fq " $LAN_IP/" || exit 1

upstream_ip="$(getent ahostsv4 "$UPSTREAM_HOST" 2>/dev/null | awk '{ print $1 }' | head -n 1 || true)"
[ -n "$upstream_ip" ] || exit 1

rules="$(nft list table ip "$TABLE" 2>/dev/null || true)"
printf '%s\n' "$rules" | grep -Fq "ip daddr $LAN_IP dnat to $upstream_ip" || exit 1
printf '%s\n' "$rules" | grep -Fq "ip daddr $upstream_ip ct status dnat masquerade" || exit 1
exit 0
