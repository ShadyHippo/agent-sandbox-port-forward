#!/bin/sh
# agent-sandbox-port-forward
#
# IPv4 all-port DNAT gateway between a LAN ipvlan address and one upstream
# container on a Docker bridge network.  Runs inside the gateway's own network
# namespace; it never touches the host's network namespace.
#
# Rules installed:
#   nat prerouting : <LAN_IP>:any  -> <UPSTREAM_IP>:any (port preserved)
#   nat postrouting: masquerade DNAT'd flows so replies return through us
#   filter forward : drop everything except established/related and DNAT'd
#                    flows to the upstream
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

is_ipv4() {
    case "${1:-}" in
        '' | *[!0-9.]*) return 1 ;;
    esac
    printf '%s\n' "$1" | awk -F. '
        NF == 4 &&
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ &&
        $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ &&
        $1 <= 255 && $2 <= 255 && $3 <= 255 && $4 <= 255 { ok = 1 }
        END { exit ok ? 0 : 1 }
    '
}

resolve_upstream() {
    getent ahostsv4 "$UPSTREAM_HOST" 2>/dev/null |
        awk '{ print $1 }' |
        awk '!seen[$0]++' |
        head -n 1
}

lan_ip_present() {
    ip -4 -o addr show 2>/dev/null | grep -Fq " $LAN_IP/"
}

rules_present() {
    rules="$(nft list table ip "$TABLE" 2>/dev/null || true)"
    printf '%s\n' "$rules" | grep -Fq "ip daddr $LAN_IP dnat to $1" &&
        printf '%s\n' "$rules" | grep -Fq "ip daddr $1 ct status dnat masquerade"
}

pause() {
    # Background sleep + wait so a TERM trap is handled immediately.
    sleep "$RECONCILE_INTERVAL" &
    wait "$!" || true
}

apply_rules() {
    upstream_ip="$1"
    if nft list table ip "$TABLE" >/dev/null 2>&1; then
        nft delete table ip "$TABLE"
    fi
    nft -f - <<EOF
table ip $TABLE {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		ip daddr $LAN_IP dnat ip to $upstream_ip
	}

	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;
		ip daddr $upstream_ip ct status dnat masquerade
	}

	chain forward {
		type filter hook forward priority filter; policy drop;
		ct state established,related accept
		ip daddr $upstream_ip ct status dnat accept
	}
}
EOF
}

if ! is_ipv4 "$LAN_IP"; then
    log "LAN_IP must be an IPv4 address (got '$LAN_IP')"
    exit 1
fi

case "$RECONCILE_INTERVAL" in
    '' | *[!0-9]* | 0)
        log "RECONCILE_INTERVAL must be a positive integer (got '$RECONCILE_INTERVAL')"
        exit 1
        ;;
esac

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
while :; do
    if ! lan_ip_present; then
        log "waiting for $LAN_IP to be assigned to a local interface"
    else
        resolved_upstream="$(resolve_upstream || true)"
        if ! is_ipv4 "$resolved_upstream" || [ "$resolved_upstream" = "$LAN_IP" ]; then
            log "waiting for a usable IPv4 address for $UPSTREAM_HOST"
            current_upstream=""
        elif [ "$resolved_upstream" != "$current_upstream" ] || ! rules_present "$resolved_upstream"; then
            if apply_rules "$resolved_upstream"; then
                current_upstream="$resolved_upstream"
                log "programmed all-port IPv4 DNAT $LAN_IP -> $resolved_upstream (masqueraded)"
            else
                current_upstream=""
                log "failed to program nftables rules for $resolved_upstream; will retry"
            fi
        fi
    fi
    pause
done
