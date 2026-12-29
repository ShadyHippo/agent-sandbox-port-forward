#!/bin/sh
# LAN-side smoke checks for agent-sandbox-port-forward.
#
# Usage: tests/smoke.sh [LAN_IP] [EXTRA_PORT ...]
#
# Run this from a LAN device, not from Tower or from inside CodeContainer.
# Extra ports are checked only for TCP reachability (any HTTP status counts;
# 000 means no connection).
set -u

LAN_IP="${1:-192.168.0.25}"
if [ "$#" -gt 0 ]; then
    shift
fi

fail=0

pass() { printf 'ok   %s\n' "$*"; }
warn() { printf 'warn %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }

http_code() {
    curl -sS -m 5 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true
}

printf 'Checking %s\n' "$LAN_IP"

# Strata health
if body="$(curl -fsS -m 5 "http://$LAN_IP:8090/health" 2>/dev/null)"; then
    pass "strata health: $body"
else
    bad "strata health on :8090 did not return 2xx"
fi

# Strata model list
if models="$(curl -fsS -m 10 "http://$LAN_IP:8090/v1/models" 2>/dev/null)"; then
    if printf '%s' "$models" | grep -Fq 'qwen4-35b-a3b-ud-q4_k_xl-v35'; then
        pass "strata models include qwen4-35b-a3b-ud-q4_k_xl-v35"
    else
        warn "strata /v1/models returned without the expected model id"
    fi
else
    bad "strata /v1/models did not return 2xx"
fi

# T3 raw listener: any HTTP response means the port is forwarded
code="$(http_code "http://$LAN_IP:3773/")"
case "$code" in
    2* | 3* | 401 | 403) pass "t3 raw :3773 answered HTTP $code" ;;
    000) bad "t3 raw :3773 did not answer" ;;
    *) warn "t3 raw :3773 answered HTTP $code" ;;
esac

# SSH / SFTP is TCP 22
if command -v nc >/dev/null 2>&1; then
    if nc -z -w 5 "$LAN_IP" 22 >/dev/null 2>&1; then
        pass "ssh/sftp port 22 is open"
    else
        bad "ssh/sftp port 22 did not accept a TCP connection"
    fi
elif command -v ssh >/dev/null 2>&1; then
    if ssh -p 22 -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        "root@$LAN_IP" true >/dev/null 2>&1; then
        pass "ssh port 22 accepted key authentication"
    else
        warn "ssh port 22: command failed (could be auth or port; check manually)"
    fi
else
    warn "neither nc nor ssh found; skipping port 22 check"
fi

# Arbitrary extra ports (any non-000 HTTP response means Caddy-free DNAT works)
for port in "$@"; do
    case "$port" in
        '' | *[!0-9]*)
            bad "invalid port: $port"
            continue
            ;;
    esac
    code="$(http_code "http://$LAN_IP:$port/")"
    if [ "$code" = "000" ]; then
        # Could be a non-HTTP TCP service; report rather than fail blindly.
        warn "extra port $port: no HTTP response (could be non-HTTP or not listening)"
    else
        pass "extra port $port answered HTTP $code (same-port DNAT works)"
    fi
done

exit "$fail"
