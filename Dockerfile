ARG VERSION=0.1.0
FROM alpine:3.22.2@sha256:4b7ce07002c69e8f3d704a9c5d6fd3053be500b7f1c69fc0d80990c2ad8dd412

ARG VERSION=0.1.0
LABEL org.opencontainers.image.title="agent-sandbox-port-forward" \
      org.opencontainers.image.description="IPv4 all-port DNAT gateway that exposes a sandboxed container on an ipvlan LAN address" \
      org.opencontainers.image.source="https://github.com/ShadyHippo/agent-sandbox-port-forward" \
      org.opencontainers.image.url="https://github.com/ShadyHippo/agent-sandbox-port-forward" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.licenses="MIT"

# iproute2 + musl-utils make `ip` and `getent ahostsv4` explicit dependencies
# rather than relying on whatever the Alpine base happens to include.
RUN apk add --no-cache \
        nftables=1.1.3-r0 \
        iproute2=6.15.0-r0 \
        musl-utils=1.2.5-r10

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY healthcheck.sh /usr/local/bin/healthcheck.sh
COPY LICENSE /usr/share/licenses/agent-sandbox-port-forward/LICENSE
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh

ENV LAN_IP=192.168.0.25 \
    UPSTREAM_HOST=codecontainer \
    RECONCILE_INTERVAL=5

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

HEALTHCHECK --interval=15s --timeout=5s --start-period=15s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]
