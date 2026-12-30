#!/bin/sh
# agent-sandbox-port-forward
#
# IPv4 all-port DNAT gateway between a LAN ipvlan address and one upstream
# container on a Docker bridge network.  Runs inside the gateway's own network
# namespace; it never touches the host's network namespace.
#
# Rules installed (one atomic nftables table):
#   nat prerouting : LAN ingress to <LAN_IP>:any -> <UPSTREAM_IP>:any (port preserved)
#   nat postrouting: masquerade DNAT'd flows so replies return through us
#   filter forward : drop everything except established/related and DNAT'd
#                    flows to the upstream
#
# If no usable upstream or LAN address exists, the table is removed (fail
# closed) instead of leaving stale DNAT rules behind.
#
# Environment:
#   LAN_IP              ipvlan address owned by this container (default 192.168.0.25)
#   UPSTREAM_HOST       Docker DNS name of the upstream (default codecontainer)
#   RECONCILE_INTERVAL  seconds between DNS/rule checks (default 5)

set -eu

LAN_IP="${LAN_IP:-192.168.0.25}"
UPSTREAM_HOST="${UPSTREAM_HOST:-codecontainer}"
RECONCILE_INTERVAL="${RECONCILE_INTERVAL:-5}"
TABLE="agent_sandbox"

log() {
    printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

# IPv4 unicast address (rejects 0/8, loopback, link-local, multicast, reserved).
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

# Resolve one IPv4 address for UPSTREAM_HOST.  Prefer getent ahostsv4
# (musl-utils on Alpine); fall back to getent hosts and filter out IPv6
# answers.  Sorting makes multi-A answers deterministic across the entrypoint
# and healthcheck.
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

# Interface (eth0/eth1/...) that currently holds LAN_IP.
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

ip_is_local() {
    ip -4 -o addr show 2>/dev/null | awk -v ip="$1" '
        {
            name = $2
            sub(/@.*/, "", name)
            split($4, addr, "/")
            if (addr[1] == ip) { found = 1; exit }
        }
        END { exit found ? 0 : 1 }
    '
}

# The greps below match nftables 1.1.3's normalized listing: the heredoc's
# `dnat ip to` is printed as `dnat to`.  The Dockerfile pins the nftables
# package version; re-verify these checks when bumping it.
rules_present() {
    upstream_ip="$1"
    lan_if="$2"
    rules="$(nft list table ip "$TABLE" 2>/dev/null || true)"
    forward="$(nft list chain ip "$TABLE" forward 2>/dev/null || true)"
    input="$(nft list chain ip "$TABLE" input 2>/dev/null || true)"
    printf '%s\n' "$rules" | grep -Fq "iifname \"$lan_if\" ip daddr $LAN_IP dnat to $upstream_ip" &&
        printf '%s\n' "$rules" | grep -Fq "ip daddr $upstream_ip ct status dnat masquerade" &&
        printf '%s\n' "$forward" | grep -Fq "type filter hook forward priority filter; policy drop;" &&
        printf '%s\n' "$forward" | grep -Fq "ct state established,related accept" &&
        printf '%s\n' "$forward" | grep -Fq "ip daddr $upstream_ip ct status dnat accept" &&
        printf '%s\n' "$input" | grep -Fq "type filter hook input priority filter; policy drop;" &&
        printf '%s\n' "$input" | grep -Fq 'iifname "lo" accept' &&
        printf '%s\n' "$input" | grep -Fq "ct state established,related accept"
}

clear_rules() {
    # Unconditional attempt: works even if a list call would fail transiently.
    nft delete table ip "$TABLE" 2>/dev/null || true
}

# Replace the table in one nft transaction.  `table ip X` creates it if absent
# (or is a no-op if present), so the following `delete` always succeeds; the
# definition then recreates it before the transaction commits.  There is no
# window without a forwarding policy or without the table.
apply_rules() {
    upstream_ip="$1"
    lan_if="$2"
    cat <<EOF | nft -f -
table ip $TABLE
delete table ip $TABLE
table ip $TABLE {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "$lan_if" ip daddr $LAN_IP dnat ip to $upstream_ip
	}

	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;
		ip daddr $upstream_ip ct status dnat masquerade
	}

	chain input {
		type filter hook input priority filter; policy drop;
		iifname "lo" accept
		ct state established,related accept
	}

	chain forward {
		type filter hook forward priority filter; policy drop;
		ct state established,related accept
		ip daddr $upstream_ip ct status dnat accept
	}
}
EOF
}

pause() {
    # Background sleep + wait so a TERM trap is handled immediately.
    sleep "$RECONCILE_INTERVAL" &
    wait "$!" || true
}

if ! is_ipv4 "$LAN_IP"; then
    log "LAN_IP must be a usable unicast IPv4 address (got '$LAN_IP')"
    exit 1
fi

if ! awk -v n="$RECONCILE_INTERVAL" 'BEGIN { exit !(n ~ /^[0-9]+$/ && n + 0 > 0) }'; then
    log "RECONCILE_INTERVAL must be a positive integer (got '$RECONCILE_INTERVAL')"
    exit 1
fi

# Compose normally sets this through sysctls.  Fall back to writing the
# namespaced proc file (NET_ADMIN) when the sysctl was not applied.
if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || true)" != "1" ]; then
    if ! printf '1\n' >/proc/sys/net/ipv4/ip_forward 2>/dev/null; then
        log "IPv4 forwarding is disabled and could not be enabled; set sysctls net.ipv4.ip_forward=1"
        exit 1
    fi
fi

trap 'log "stopping"; exit 0' TERM INT

log "starting: LAN_IP=$LAN_IP UPSTREAM_HOST=$UPSTREAM_HOST interval=${RECONCILE_INTERVAL}s table=$TABLE"

current_upstream=""
current_lan_if=""
last_wait=""

wait_state() {
    if [ "$last_wait" != "$1" ]; then
        log "$1"
        last_wait="$1"
    fi
    clear_rules
    current_upstream=""
    current_lan_if=""
}

while :; do
    lan_if="$(find_lan_if || true)"
    if [ -z "$lan_if" ]; then
        wait_state "waiting for $LAN_IP to be assigned to a non-loopback interface"
        pause
        continue
    fi

    resolved_upstream="$(resolve_upstream || true)"
    if ! is_ipv4 "$resolved_upstream"; then
        wait_state "waiting for a usable IPv4 address for $UPSTREAM_HOST"
    elif ip_is_local "$resolved_upstream"; then
        wait_state "refusing upstream $resolved_upstream for $UPSTREAM_HOST: address belongs to the gateway itself"
    elif [ "$resolved_upstream" != "$current_upstream" ] ||
        [ "$lan_if" != "$current_lan_if" ] ||
        ! rules_present "$resolved_upstream" "$lan_if"; then
        last_wait=""
        if apply_rules "$resolved_upstream" "$lan_if"; then
            current_upstream="$resolved_upstream"
            current_lan_if="$lan_if"
            log "programmed all-port IPv4 DNAT on $lan_if: $LAN_IP -> $resolved_upstream (masqueraded)"
        else
            clear_rules
            current_upstream=""
            current_lan_if=""
            log "failed to program nftables rules for $resolved_upstream; will retry"
        fi
    fi
    pause
done
