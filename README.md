# agent-sandbox-port-forward

A tiny IPv4 **all-port DNAT gateway** that makes every port on a sandboxed
container reachable at a dedicated LAN address, without putting the sandbox
itself on the LAN.

```text
LAN device
   │  any port / protocol (SSH 22, SFTP, T3 3773, Strata 8090,
   │  dev servers, UDP, ...)
   ▼
192.168.0.25  ── agent-sandbox-port-forward (ipvlan .25 + codecontainer-local)
   │  DNAT + MASQUERADE, same destination port preserved
   ▼
codecontainer (172.28.0.x on codecontainer-local)
```

`codecontainer` stays on its bridge networks with **no LAN interface, no `br0`,
and no published ports**. Its host-side egress firewall is unchanged: this
container only translates inbound flows. CodeContainer-initiated traffic still
goes through the host firewall.

This replaces the “put Caddy on `br0`” idea. Caddy is an HTTP proxy and cannot
forward SSH/SFTP or every TCP/UDP port; a userland L4 proxy would need one
listener per port. Kernel DNAT has no per-port listeners and preserves the
destination port automatically.

## How it works

The container joins two external Docker networks:

- `br0` — the existing ipvlan L2 network, with a static address (default
  `192.168.0.25`).
- `codecontainer-local` — to reach the sandbox over the internal bridge.

It runs entirely in its own network namespace. On startup, and every
`RECONCILE_INTERVAL` seconds afterward, it:

1. Finds the non-loopback interface that currently holds `LAN_IP`.
2. Resolves `UPSTREAM_HOST` (`codecontainer`) through Docker DNS and picks the
   first usable IPv4 address (`getent ahostsv4`, falling back to filtering
   `getent hosts`).
3. Installs (or repairs) one nftables table, `ip agent_sandbox`:

```nft
table ip agent_sandbox {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "eth0" ip daddr 192.168.0.25 dnat ip to 172.28.0.2
	}
	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;
		ip daddr 172.28.0.2 ct status dnat masquerade
	}
	chain input {
		type filter hook input priority filter; policy drop;
		iifname "lo" accept
		ct state established,related accept
	}
	chain forward {
		type filter hook forward priority filter; policy drop;
		ct state established,related accept
		ip daddr 172.28.0.2 ct status dnat accept
	}
}
```

- `iifname` scopes translation to the interface holding `LAN_IP`, so traffic
  arriving from the internal bridge addressed to `LAN_IP` is not bounced back
  into CodeContainer.
- No `-p tcp`/`-p udp` match: the DNAT rule covers IPv4 TCP, UDP, ICMP, etc.,
  and every destination port. The port number is not rewritten.
- **MASQUERADE is required** so replies from CodeContainer come back through
  this container rather than directly through CodeContainer’s default gateway.
  As a result, services inside CodeContainer see the gateway’s
  `codecontainer-local` address as the client, not the original LAN IP.
- The forward chain has a `drop` policy. Only replies for an existing flow and
  newly DNAT’d flows to the upstream are allowed through. This container is not
  a general router.
- The input chain drops new traffic to the gateway itself, except loopback and
  established/related replies, and both healthchecks verify it explicitly. The
  container has no listeners and has no management port; `docker exec` is the
  only way in. SSH/SFTP access at `192.168.0.25:22` goes through DNAT to
  CodeContainer, not to this container.
- Rule replacement is atomic: `table ip agent_sandbox`, `delete table ip
  agent_sandbox` and the full definition are sent in one `nft -f` batch, so
  there is no unfiltered window and the table is recreated before the
  transaction commits.
- If `codecontainer` gets a new IP, or someone flushes the table, the reconcile
  loop repairs the rules within one interval.
- If no usable upstream exists (DNS failure, invalid address, or the upstream
  resolves to the gateway itself) or `LAN_IP` is missing, the table is removed
  so stale DNAT rules do not keep pointing at an old address. New connections
  fail closed until a valid upstream returns.

No host iptables rules, no User Script, and no host network-namespace changes
are needed for ingress. Persistence comes from the container’s
`restart: unless-stopped` policy, provided the Docker service starts at boot
(Unraid’s Docker autostart) and the container was not manually stopped before
the reboot.

## Requirements

- Docker Engine with Compose v2 on the host (Unraid in this deployment).
- Existing external Docker networks:
  - `br0` — ipvlan L2 with `192.168.0.0/24`, gateway `192.168.0.1`, parent `br0`.
    If it does not exist yet (it does in this CodeContainer deployment):
    `docker network create -d ipvlan --subnet=192.168.0.0/24 --gateway=192.168.0.1 -o parent=br0 -o ipvlan_mode=l2 br0`.
  - `codecontainer-local` — the bridge network shared with CodeContainer. Do not
    create this one manually; it belongs to the CodeContainer stack.
- `LAN_IP` (`192.168.0.25` by default) free on the LAN, not in the DHCP pool,
  and not assigned to another container. Remove any earlier Caddy/NPM claim on
  that address first.
- Kernel support for nftables NAT, conntrack, masquerade, and IPv4 forwarding:
  `nf_tables`, `nft_nat`, `nft_masq`, `nft_ct`, `nf_conntrack`. These are
  normally already loaded by Docker on Unraid. If `nft` fails with
  `No such file or directory`, load them on the host
  (`modprobe nf_tables nft_nat nft_masq nft_ct`) and retry.

The container needs `NET_ADMIN` in its own network namespace for nftables and
the forwarding sysctl. It needs nothing else: no Docker socket, no volumes, no
host network, no extra capabilities. The image is based on
`alpine:3.22.2` with `nftables`, `iproute2` and `musl-utils` installed
explicitly, and runs as root with only `NET_ADMIN`.

## Deploy on Tower (as a service in the CodeContainer compose project)

On Tower this is an **additional service in the existing CodeContainer Compose
project**, alongside `codecontainer`, `code-relay` and `hermes-model-relay`:

```
/mnt/user/appdata/docker_projects/CodeContainer/
  compose.yaml
  compose.override.yaml
```

Do **not** start this repo's own `compose.yaml` on Tower as a second stack; that
file is only a standalone example for other hosts (see the bottom of this
section).

This checkout lives on the host at the projects share (typically
`/mnt/user/Projects/agent-sandbox-port-forward`) but is only needed there to
edit the README/tests or build locally. The host compose pulls the published
image.

### 1. Make the image pullable

While the GHCR package is private, log in on Tower with a token that has
`read:packages`:

```bash
docker login ghcr.io -u ShadyHippo
```

Once the package is public, no login is needed.

### 2. Check prerequisites and free the address

```bash
cd /mnt/user/appdata/docker_projects/CodeContainer

# Existing network keys in this project (expect codecontainer-local, intranet, ...)
docker compose config --format json | jq '.networks | keys'

# br0 must be the existing ipvlan L2 network
docker network inspect br0 | jq '.[0] | {Driver, IPAM: .IPAM.Config, Options}'
docker inspect codecontainer --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}} {{end}}'

# Make sure .25 is free and outside DHCP before attaching
command -v arping >/dev/null && { arping -D -I br0 -c 3 192.168.0.25; echo "arping exit=$?"; }
docker network inspect br0 --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}'
```

Back up the compose files first:

```bash
TS=$(date +%Y%m%d-%H%M%S)
mkdir -p "backups/$TS"
cp -a compose.yaml compose.override.yaml "backups/$TS/"
```

### 3. Add the service and the `br0` network

Put this service under `services:` in `compose.yaml` or `compose.override.yaml`
(whichever is your host-specific file):

```yaml
  agent-sandbox-port-forward:
    image: ghcr.io/shadyhippo/agent-sandbox-port-forward:latest
    container_name: agent-sandbox-port-forward
    restart: unless-stopped
    init: true
    stop_grace_period: 10s
    read_only: true
    cap_drop:
      - ALL
    cap_add:
      - NET_ADMIN
    security_opt:
      - no-new-privileges:true
    sysctls:
      net.ipv4.ip_forward: "1"
    environment:
      LAN_IP: 192.168.0.25
      UPSTREAM_HOST: codecontainer
      RECONCILE_INTERVAL: "5"
    healthcheck:
      test: ["CMD", "/usr/local/bin/healthcheck.sh"]
      interval: 15s
      timeout: 5s
      start_period: 15s
      retries: 3
    networks:
      codecontainer-local: {}
      br0:
        ipv4_address: 192.168.0.25
    logging:
      driver: json-file
      options:
        max-size: "5m"
        max-file: "2"
```

Use the existing network key for the CodeContainer bridge (confirmed in step 2;
normally `codecontainer-local`). Under the top-level `networks:` mapping, add
`br0` as external if it is not already declared there:

```yaml
networks:
  br0:
    external: true
```

- No `build:` section; use the published image.
- No `ports:` section; the LAN address comes from `br0`.
- Do **not** add `br0` to `codecontainer`, `code-relay`, `hermes-model-relay`
  or any other service.

### 4. Start only the new service

```bash
cd /mnt/user/appdata/docker_projects/CodeContainer

docker compose config -q
docker compose config --format json \
  | jq '.services["agent-sandbox-port-forward"].networks, .services["codecontainer"].networks'

docker compose pull agent-sandbox-port-forward
docker compose up -d --no-deps agent-sandbox-port-forward

docker ps --filter name=agent-sandbox-port-forward
docker logs -f agent-sandbox-port-forward
```

`--no-deps` and the explicit service name mean `codecontainer`, `code-relay`
and Hermes are not recreated. Expected first log lines:

```text
... starting: LAN_IP=192.168.0.25 UPSTREAM_HOST=codecontainer interval=5s table=agent_sandbox
... programmed all-port IPv4 DNAT on eth0: 192.168.0.25 -> 172.28.0.2 (masqueraded)
```

`docker ps` should show `healthy` after the start period.

### Standalone `compose.yaml` (other hosts only)

The `compose.yaml` in this repo defines a separate project named
`agent-sandbox-port-forward` using the same external `br0` and
`codecontainer-local` networks. It is for hosts that do not already have a
CodeContainer compose project; it is **not** used by the CodeContainer stack on
Tower. If you accidentally started it on Tower, remove that separate stack with
`cd /mnt/user/Projects/agent-sandbox-port-forward && docker compose down` and
follow the integration steps above.

### Caddy / NPM note

- Do **not** attach `code-relay` (or any other container) to `192.168.0.25`.
  This gateway owns that address; two endpoints on the same ipvlan address
  conflict. If an older Caddy relay currently holds `192.168.0.25`, stop it
  first; this repo does not modify other containers.
- Keep `code-relay` on `intranet` + `codecontainer-local` if NPM still proxies
  `https://t3code.datahippo.top` through `code-relay:8080`. Do not apply the
  earlier plan to put `code-relay` on `br0` — this gateway supersedes that LAN
  leg.
- This is layer-4 passthrough, not a reverse proxy. If Caddy was terminating
  TLS, setting `X-Forwarded-Proto`, serving HTTP-only backends, or doing any
  other HTTP-level behavior on a LAN port, that behavior does **not** move with
  it. LAN traffic to `192.168.0.25:3773` is plain HTTP; `192.168.0.25:443` is
  dead unless something inside CodeContainer itself speaks TLS on 443. NPM
  still terminates TLS for `https://t3code.datahippo.top`.
- Ensure any existing Caddy/NPM/IPv4 claim on `192.168.0.25` is removed before
  starting the gateway, and keep `.25` outside the DHCP pool.
- NPM, `hermes-model-relay`, and Hermes need no changes.

## What works

From any LAN device:

| Service | Address |
|---|---|
| T3 Code UI (raw HTTP) | `http://192.168.0.25:3773` |
| T3 Code via NPM | `https://t3code.datahippo.top` (unchanged) |
| Strata UI/API | `http://192.168.0.25:8090` |
| SSH | `ssh root@192.168.0.25` |
| SFTP (Dolphin) | `sftp://192.168.0.25/` — SFTP is SSH on TCP 22 |
| Any dev server | `http://192.168.0.25:<port>` when bound to `0.0.0.0:<port>` inside CodeContainer |
| Any UDP service | `<LAN_IP>:<port>` |

Dolphin’s SFTP needs a key it can use for `root@192.168.0.25`. CodeContainer’s
sshd is key-only and starts when `/secrets/authorized_keys` contains a public
key. The same restriction applies as before: an app bound only to `127.0.0.1`
inside CodeContainer is not reachable.

## Verify

From a **LAN device** (Tower cannot reach the ipvlan address):

```bash
# Strata health and model list
curl -fsS http://192.168.0.25:8090/health; echo
curl -fsS http://192.168.0.25:8090/v1/models | grep -o 'qwen4-35b-a3b-ud-q4_k_xl-v35' | head -1

# T3 raw
curl -sS -o /dev/null -w 't3 http=%{http_code}\n' http://192.168.0.25:3773/

# SSH/SFTP port is open (auth test)
ssh -p 22 -o BatchMode=yes -o ConnectTimeout=5 root@192.168.0.25 true && echo ssh-ok

# Every port, including an arbitrary one: start any listener in CodeContainer
#   docker exec -d codecontainer python3 -m http.server 45678 --bind 0.0.0.0
curl -sS -o /dev/null -w 'arbitrary http=%{http_code}\n' http://192.168.0.25:45678/
```

Run the bundled smoke checks from a LAN machine:

```bash
./tests/smoke.sh 192.168.0.25
./tests/smoke.sh 192.168.0.25 45678
```

From Tower / inside CodeContainer, confirm the sandbox did not gain a LAN path:

```bash
# Gateway rules and health
docker exec agent-sandbox-port-forward nft list table ip agent_sandbox
docker exec agent-sandbox-port-forward /usr/local/bin/healthcheck.sh; echo "health=$?"

# CodeContainer still has only its bridge addresses
docker exec codecontainer ip -4 -o addr show

# CodeContainer-initiated NEW connections to the LAN must still be blocked
docker exec codecontainer bash -lc '
  for t in 192.168.0.25:22 192.168.0.25:8090 192.168.0.1:445; do
    host=${t%:*}; port=${t#*:}
    if timeout 2 bash -c "</dev/tcp/$host/$port" 2>/dev/null; then echo "OPEN    $t"; else echo "blocked $t"; fi
  done
'
```

Expected: every CodeContainer-initiated target says `blocked`. The gateway
accepts only inbound DNAT flows and their replies; it does not give
CodeContainer outbound access.

Tower itself cannot ping or connect to `192.168.0.25`; this is normal ipvlan
isolation, not a health failure.

## Security model

- **This container is on the LAN.** With ipvlan it sees L2 traffic, can
  initiate LAN connections, and its own traffic bypasses host netfilter. Treat
  it as network gear. It is therefore deliberately minimal: Alpine + nftables,
  no listeners, no volumes, no Docker socket, read-only root filesystem,
  `cap_drop: ALL` + `NET_ADMIN`, and `no-new-privileges`.
- **Every port is exposed to the LAN.** That includes SSH, T3, Strata, model
  APIs, and anything an agent binds. SSH is key-only, but anyone on the LAN can
  attempt to connect. Do not expose `192.168.0.25` to guests/IoT.
- **Outbound sandbox access is unchanged.** CodeContainer’s egress is still
  filtered by the host firewall on `codecontainer-egress`; this repo does not
  add or persist those rules. DNAT is inbound-only. Persist the host egress
  rules separately.
- **Client IPs are hidden by MASQUERADE.** CodeContainer sees the gateway’s
  `codecontainer-local` address. Do not rely on source-IP allowlists inside
  the sandbox for LAN clients; use application auth/T3 auth.
- **IPv4 only.** IPv6 and layer-2 protocols are not forwarded. Do not enable
  IPv6 on the ipvlan network for this container. ICMP to `192.168.0.25` from
  the LAN is DNAT’d to CodeContainer along with everything else.
- **Routing to `.25` equals LAN access.** Do not add a router port-forward, VPN
  route, or reverse proxy that makes `192.168.0.25` reachable from a wider
  network unless you intend all-port access from there. Clients outside
  `192.168.0.0/24` also depend on the ipvlan network’s gateway for the return
  path.
- **Docker DNS/aliases are a trust input.** The gateway forwards to whichever
  unicast IPv4 `UPSTREAM_HOST` resolves to; guard who can change container names
  and network aliases on the Docker host.
- The forward chain drops non-DNAT traffic. The container is not a router for
  any other source or destination. DNAT is scoped to the interface holding
  `LAN_IP`, so bridge-side traffic to `LAN_IP` is not bounced back into
  CodeContainer.

## Configuration

`.env` (optional; compose defaults shown):

```dotenv
LAN_IP=192.168.0.25
UPSTREAM_HOST=codecontainer
RECONCILE_INTERVAL=5
```

- `LAN_IP` is used both as the container’s `br0` `ipv4_address` and as the
  DNAT match. Change it in one place; it must be free and outside DHCP.
- `UPSTREAM_HOST` is resolved over Docker DNS. The gateway must share a network
  with it; by default that is `codecontainer-local`. The upstream port is
  always the original destination port. If the name ever has multiple IPv4
  addresses, the lowest address in sorted order is used consistently; use a
  single-address name for an upstream.
- `RECONCILE_INTERVAL` is in seconds (positive integer). The loop detects an
  upstream IP change or removed nftables table.
- If the Docker networks have different names, edit the `networks:` keys and
  external names in `compose.yaml`.

## Troubleshooting

| Symptom | Check |
|---|---|
| Log repeats `waiting for 192.168.0.25 to be assigned to a non-loopback interface` | The ipvlan endpoint did not get the address. `docker exec agent-sandbox-port-forward ip -4 -o addr show`; confirm `br0` is ipvlan L2 and `.25` is free. |
| Log repeats `waiting for a usable IPv4 address for codecontainer` | The gateway is not on the same Docker network as CodeContainer or Docker DNS is not resolving. `docker exec agent-sandbox-port-forward getent ahostsv4 codecontainer`; check both services’ `codecontainer-local` attachment. |
| Log says `refusing upstream ... address belongs to the gateway itself` | `UPSTREAM_HOST` resolved to the gateway’s own `LAN_IP` or `codecontainer-local` address; check Docker network aliases and `.env` `UPSTREAM_HOST`. |
| `nft` errors with `No such file or directory` | Required nftables kernel modules are not loaded. On the host: `modprobe nf_tables nft_nat nft_masq nft_ct` (usually already loaded by Docker). |
| Health is `unhealthy` | `docker exec agent-sandbox-port-forward /usr/local/bin/healthcheck.sh; echo $?`; check `cat /proc/sys/net/ipv4/ip_forward`, `ip -4 -o addr show`, `nft list table ip agent_sandbox`. |
| A LAN port says connection refused | Nothing in CodeContainer is listening on that port, or it is bound to `127.0.0.1`. Test from another container on `codecontainer-local` (`code-relay` or the gateway: `wget -qO- http://codecontainer:<port>/`). |
| SSH/SFTP refused | sshd not running in CodeContainer or no authorized key; check `docker exec codecontainer ss -ltn 'sport = :22'`. |
| Compose rejects the `net.ipv4.ip_forward` sysctl | Remove the `sysctls:` block; the entrypoint tries to enable forwarding via `/proc/sys/net/ipv4/ip_forward` using `NET_ADMIN`. If that also fails, the Docker daemon is blocking it. |
| `network br0 declared as external, but could not be found` | The ipvlan network is not created or has another name. This repo does not create or modify Docker networks. |
| Works on LAN, not from Tower | Expected. ipvlan isolates the host from its containers. |

## Rollback

When deployed as part of the CodeContainer stack, stop and remove only the
gateway container, then remove its service block (and the `br0` declaration if
it was added only for this service) from the CodeContainer compose files:

```bash
cd /mnt/user/appdata/docker_projects/CodeContainer
docker compose rm -s -f agent-sandbox-port-forward
```

No host rules, CodeContainer settings, or other containers are touched. The
pulled image remains until removed with
`docker image rm ghcr.io/shadyhippo/agent-sandbox-port-forward:latest`.

If you used the standalone `compose.yaml` on another host instead:

```bash
cd /path/to/agent-sandbox-port-forward
docker compose down
```

## Repository layout

```text
compose.yaml       # standalone stack; ghcr image + optional local build
Dockerfile         # alpine:3.22.2 + nftables, iproute2, musl-utils
entrypoint.sh      # reconcile loop + atomic nftables ruleset, fail closed
healthcheck.sh     # Docker HEALTHCHECK
tests/smoke.sh     # LAN-side checks for Strata, T3, SSH, extra ports
.env.example       # optional overrides
LICENSE            # MIT
t3.json, favicon.svg
```

## Validation performed in CodeContainer

This repo was created from inside CodeContainer, where Docker is not available.
Local checks that were run:

- `sh -n` and `shellcheck -s sh` on both scripts and `tests/smoke.sh`.
- `docker compose config` (Compose v5.8.1) passes, resolving only the two
  external networks and no default project network; `LAN_IP` interpolation
  updates both the environment and `ipv4_address`.
- The image built successfully with `buildah bud --isolation chroot`
  (`alpine:3.22.2`, nftables 1.1.3, iproute2, musl-utils).
- The entrypoint was run inside a fresh user+network namespace with a matching
  two-interface setup (`192.168.0.25/24` + `172.28.0.3/16`) and
  `codecontainer` in `/etc/hosts`. It programmed the interface-scoped nftables
  table (including the input drop chain) with an atomic replace, passed the
  healthcheck, followed an upstream IP change (`172.28.0.2` → `172.28.0.9`),
  removed the table fail-closed when the upstream resolved to the gateway’s
  own address, re-created the table after an external delete, rejected
  `RECONCILE_INTERVAL=00`, and exited promptly on `SIGTERM`.
- Not tested here: actual packet forwarding through Docker/ipvlan and
  MASQUERADE end to end, UDP/ICMP end-to-end (the bundled smoke test covers
  TCP/HTTP and SSH), and the real LAN services. Use the verification section
  on the host/LAN.
