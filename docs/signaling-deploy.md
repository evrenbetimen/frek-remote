# Deploying the Frek Remote signaling server

The signaling service is the only part of Frek Remote that needs a public
address. It authenticates devices, routes the end-to-end handshake between two
of them, hands out blind relay pairs when UDP is blocked, and answers STUN so
peers can discover their public address. Remote desktop traffic never goes
through it in readable form.

This runbook takes a stock Linux host with Docker, a DNS name you own, and
nothing else, and ends with a `wss://` endpoint a client can authenticate to.
Deployment material lives in [`deploy/signaling/`](../deploy/signaling).

## What the server sees, and what it does not

A deployer is about to put their name on this host, so be precise about it.

It **does see**:

* **Which device talks to which.** Signaling messages are addressed to a 9-digit
  device id (`AllocateRelay`, `Signal { to }`), so the server necessarily learns
  the social graph: that device A asked to reach device B, and when.
* **Connection metadata.** Source IP and port of every WebSocket and STUN
  request, connection and idle timing, and the size of each relayed frame.
* **Opaque payloads it cannot open.** Signaling payloads are the peers' hybrid
  X25519 + ML-KEM-768 + SPAKE2 handshake — bytes the server forwards verbatim.
  It cannot derive session keys from them, and it cannot alter them without the
  peers' key confirmation failing.
* **Relay bytes it cannot decrypt.** Relay frames are AES-256-GCM records sealed
  end to end. The relay copies bytes; it cannot read or forge them.

It **does not see**:

* **Screen content, audio, input, clipboard or file contents.** Media goes over
  QUIC between the peers, or sealed through the relay. None of it is readable
  at the server.
* **Session passwords.** The one-time password is typed by the person holding
  the hosting device into the viewer; it is only ever an input to SPAKE2 on the
  two endpoints. The server never receives it, so a compromised server cannot
  MITM a session without guessing the password.
* **Accounts or device registry.** There is no signup and no user table; a
  device id is `SHA-256(Ed25519 public key)` and lives on the device. Any device
  that connects gets an id.
* **Anything durable.** All state is in memory (online devices, relay slots).
  Nothing is written to disk; stopped, it is gone. There is no per-session
  record, log line or metric containing message contents.

The short version for a privacy note: **the server is a rendezvous, not a
middlebox.** It learns who wants to reach whom, and it relays and allocates
bindings; media and input are end-to-end encrypted and invisible to it.

## What you need

| | |
|---|---|
| Host | any Linux box with Docker Engine 24+ and the compose plugin, 512 MB RAM is plenty (steady state is tens of MB) |
| DNS | one record, e.g. `signal.example.com` → the host. You own this; nothing in the repo assumes a name except the app's built-in default `signal.frek.org` |
| Ports | `80/tcp` (ACME), `443/tcp` (wss), optional `3478/udp` (built-in STUN) |
| Nothing else | no database, no object storage, no outbound internet at runtime, no secrets |

The built-in default of a fresh app install is `wss://signal.frek.org/ws`, so
deploying under that name makes every install work with no configuration. Any
other name is entered in the app's **Sunucu** panel (or `REMOTI_SIGNALING_URL`)
— and every device that should see each other must use the same server.

## 1. Get the service onto the host

On the host, from a checkout of this repository:

```sh
cd deploy/signaling
cp .env.example .env
$EDITOR .env                       # REMOTI_RELAY_URL, REMOTI_PUBLIC_STUN
docker compose up -d --build
docker compose ps                  # wait for "healthy", not just "Up"
```

Or build the image wherever you like — the Dockerfile builds the Rust binary in
release mode in a `rust:1-bookworm` stage and copies it onto a slim
`debian:bookworm-slim` runtime as uid 10001, with no toolchain and no secrets:

```sh
# from the repository root; -f is required because the context must include the
# cargo workspace, not just services/signaling
docker build -f services/signaling/Dockerfile -t frek-signaling:0.2.0 .

# a server that is not amd64 (arm64 VPS, Apple silicon, Graviton)
docker build --platform linux/arm64 -f services/signaling/Dockerfile -t frek-signaling:0.2.0 .

# ship it to the host without a registry
docker save frek-signaling:0.2.0 | ssh you@host docker load
```

## 2. Configure it

Everything is environment-driven; the image has no baked-in settings. The
compose file reads `.env` (see `.env.example`).

| Variable | Required | What it does |
|---|---|---|
| `REMOTI_RELAY_URL` | **yes** | Public URL handed to both devices when a session needs the relay, e.g. `wss://signal.example.com/relay`. Must be the address that reaches the edge **from the internet** — an internal name leaves relay sessions unable to connect. Path is `/relay`. |
| `REMOTI_PUBLIC_STUN` | **yes** in practice | STUN servers advertised to agents, comma separated (`host:port`). Public ones such as `stun.l.google.com:19302` keep this host out of the peer path entirely; use `signal.example.com:3478` to advertise the built-in responder instead. |
| `REMOTI_LOG` | no | tracing filter, default `info,tower_http=info`; `debug` adds per-connection detail. |
| `REMOTI_JSON_LOGS` | no | `true` emits one JSON object per line. |
| `REMOTI_LISTEN` | no | internal HTTP/WebSocket listener, default `0.0.0.0:8080`. Leave it alone: the container publishes it on `127.0.0.1` only. |
| `REMOTI_STUN_LISTEN` | no | internal UDP STUN listener, default `0.0.0.0:3478`. |

Ports, and what each one is for:

| Port | Where it listens | Why |
|---|---|---|
| `8080/tcp` | container, published to `127.0.0.1:8080` on the host | the service itself: `/ws`, `/relay`, `/healthz`. Never expose it directly; the edge terminates TLS. |
| `443/tcp` | host, by Caddy/nginx | the public `wss://` endpoint |
| `80/tcp` | host, by Caddy/nginx | ACME challenge and the redirect to https |
| `3478/udp` | optional, published to all interfaces | built-in STUN responder. Drop the publish if you advertise public STUN servers. |

Behavior worth knowing when you size proxies: a device authenticates within
10 s, sends a heartbeat every 20 s, and is disconnected after 90 s of silence;
messages are capped at 64 KiB and rate-limited to 20/s (burst 40); a relay pair
must be claimed within 20 s, sits idle at 30 s, and lives at most 12 h.

## 3. Terminate TLS at the edge

Caddy does certificates and the WebSocket upgrade with no extra directives.
Install [`deploy/signaling/Caddyfile`](../deploy/signaling/Caddyfile) as
`/etc/caddy/Caddyfile`, replace the hostname, and `sudo systemctl reload caddy`.
The only line that matters for TLS is the site address:

```caddyfile
signal.example.com {          # ← Caddy issues and renews the certificate here
	reverse_proxy 127.0.0.1:8080 {
		flush_interval -1
	}
}
```

Caddy obtains the certificate from Let's Encrypt over the HTTP challenge, so
`80/tcp` must be reachable and the DNS record must already resolve. If port 80
is blocked, add a DNS challenge instead:

```caddyfile
signal.example.com {
	tls you@example.com {
		dns cloudflare {env.CF_API_TOKEN}
	}
	reverse_proxy 127.0.0.1:8080 {
		flush_interval -1
	}
}
```

nginx equivalent, if that is what the host already runs:

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 443 ssl http2;
    server_name signal.example.com;

    ssl_certificate     /etc/letsencrypt/live/signal.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/signal.example.com/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        # WebSocket sessions are long-lived; the default 60 s kills them.
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
}
```

Whatever the edge, it must pass `Upgrade`/`Connection` through on both `/ws`
and `/relay`, and it must not buffer responses or cut idle WebSockets early.
Sticky sessions are not needed: all state is per connection in one process.

## 4. Keep it running

The compose file sets `restart: unless-stopped`, so Docker restarts the
container after a crash or host reboot (as long as the Docker daemon does). To
make the whole stack an explicit unit — this also restarts it when Docker's own
restart-at-boot is disabled — write `/etc/systemd/system/frek-signaling.service`:

```ini
[Unit]
Description=Frek Remote signaling
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/frek-signaling/deploy/signaling
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
Restart=on-failure
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
```

```sh
sudo systemctl daemon-reload && sudo systemctl enable --now frek-signaling
```

The service shuts down cleanly on `SIGTERM` (compose sends it), closing
listeners and letting in-flight handshakes finish.

### Logs

The container logs to stdout; compose's `json-file` driver keeps 5 × 10 MiB:

```sh
docker compose logs -f signaling            # follow
docker compose logs --since 1h signaling    # last hour
docker compose logs signaling | grep 'relay paired'
```

With `REMOTI_JSON_LOGS=true` each line is a JSON object, so
`docker compose logs --no-log-prefix signaling | jq -c 'select(.level=="WARN")'`
works. Expect these lines: `device online`, `device offline`, `device
reconnected; replacing previous connection`, `relay paired`, `relay closed`.
Access logs for the edge are Caddy's (`/var/log/caddy/signal-access.log` from
the provided Caddyfile) or `/var/log/nginx/access.log`.

### Health

The image's `HEALTHCHECK` is not a TCP probe: it runs `remoti-signaling
--healthcheck http://127.0.0.1:8080`, which requests `/healthz` **and** performs
a real WebSocket upgrade on `/ws`, so a process that is listening but no longer
routing WebSockets stays unhealthy and `restart: unless-stopped` never kicks in
on a lie.

```sh
docker compose ps                                  # STATUS shows (healthy)
docker inspect --format '{{.State.Health.Status}}' frek-signaling-signaling-1
```

## 5. Verify a client connects

Run these from **your own machine**, not the server: the point is to prove the
endpoint is reachable from the internet, not from loopback.

**a. The edge answers.**

```sh
curl -sS https://signal.example.com/healthz        # -> ok
```

**b. The smoke test.** [`deploy/signaling/smoke.mjs`](../deploy/signaling/smoke.mjs)
has no dependencies (Node 22+, or run it as a container if you have no Node on
the machine you are testing from). It opens two WebSocket connections over
`wss://` with two fresh Ed25519 identities, authenticates both, allocates a
relay between them, connects both relay legs through the advertised
`REMOTI_RELAY_URL`, and forwards an opaque frame each way:

```sh
node deploy/signaling/smoke.mjs wss://signal.example.com/ws
# or, without Node:
docker build -f deploy/signaling/smoke.Dockerfile -t frek-signaling-smoke deploy/signaling
docker run --rm frek-signaling-smoke wss://signal.example.com/ws
```

```
frek signaling smoke test
  target   wss://signal.example.com/ws
  tls      wss, certificate verified by node

  PASS  GET https://signal.example.com/healthz — 200 ok (46 ms)
  PASS  first device authenticates over the edge (61 ms)
  PASS  second device authenticates over the edge (33 ms)
        A 482109331   B 771023458   stun ["stun.l.google.com:19302"]
  PASS  signaling round trip (2 ms)
  PASS  relay allocation reaches both devices (41 ms)
  PASS  advertised relay URL uses the edge protocol — wss://signal.example.com/relay (0 ms)
  PASS  both relay legs complete a WebSocket upgrade (38 ms)
  PASS  relay forwards an opaque frame from A to B — 96 bytes each way (1 ms)
  PASS  relay forwards an opaque frame from B to A — 96 bytes each way (1 ms)

PASS  9/9 steps: signal.example.com is reachable and relays traffic.
```

Exit code 0 only when every step passes; a failure names the step and, for the
two mistakes that are easy to make, the fix: `REMOTI_RELAY_URL` pointing
somewhere clients cannot reach, or a plaintext relay URL behind a TLS edge.

**c. The real client.** In the desktop app open **Sunucu**, enter
`wss://signal.example.com/ws`, and start a session. The app shows its device id
and password; the viewer device enters both. On the server you should see

```
INFO remoti_signaling::ws: device online device_id=482109331
INFO remoti_signaling::relay: relay paired session=…
```

Headless agents work the same way for a quick check from a dev machine:

```sh
remoti-agent --signaling wss://signal.example.com/ws --ephemeral-identity host
```

## 6. Rotating anything secret

**The service has no secret.** It holds no API key, no database password and no
signing key; its only in-memory secrets are single-use 128-bit relay tokens that
expire in 20 s and are never logged. So there is nothing to rotate in `.env`;
if a value there leaks, the worst case is a wrong public URL.

What does need attention:

| Thing | Where it lives | How to rotate |
|---|---|---|
| Edge TLS certificate | Caddy/nginx on the host | automatic; Caddy renews at ~2/3 lifetime. To force it: `sudo systemctl restart caddy` and check `journalctl -u caddy | grep certificate`. |
| ACME DNS API token (only with a DNS challenge) | `/etc/caddy/environment` (or the systemd unit's environment) | issue a new token at the DNS provider, update the file, `sudo systemctl restart caddy` (a reload does not re-read the environment). Revoke the old token. |
| Pairing password | generated on the *hosting* device per session, shown as 8 characters | not stored anywhere; it is regenerated when the host ends a session, and automatically after 5 failed confirmations. The server cannot revoke it — see below. |
| Device identity (Ed25519 key) | on each device, in the app's data folder | delete the device's data folder / reinstall to mint a new id. |
| Host IP / DNS name | your DNS provider | update the record; the server itself needs no change (no hostname is baked in). |

The server deliberately has no allowlist or blocklist, because device ids are
self-derived and nothing is stored. Two consequences for an operator: anybody
can open a `/ws` connection (they will only see their own traffic), and a
misbehaving client is blocked at the edge — firewall rule, provider-level DDoS
protection, or a WAF rule on `/ws`/`/relay` — not inside the service. If you
must restrict who can signal at all, allowlist IPs at the proxy; the service
messages per device are already rate-limited (20/s, burst 40) and payload- and
idle-capped, which is what keeps one client from crowding out the rest.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `502` from Caddy, `curl /healthz` fails | container not running, or not on `127.0.0.1:8080` | `docker compose ps`, `docker compose logs signaling` |
| `curl /healthz` works, `wss://` handshake fails | proxy not passing `Upgrade` | use the provided Caddyfile/nginx block; nginx needs `proxy_http_version 1.1` and the `Upgrade` headers |
| Devices connect, but sessions fall back to relay and then hang | `REMOTI_RELAY_URL` is an internal address or the wrong scheme | set it to `wss://<public name>/relay` and restart; the smoke test catches this |
| Relay legs give `403` | token already used or older than 20 s (single use, short lived) | rerun the session; nothing to change server-side |
| Smoke test fails only at `both relay legs` | DNS for the advertised name does not resolve *from your machine*, or the edge rejects `/relay` | `curl -i https://signal.example.com/relay` should be 400 (bad token), not 502/403 |
| WebSocket dies every ~60 s | edge read timeout | nginx `proxy_read_timeout 3600s`; Caddy needs `flush_interval -1` |
| `device reconnected; replacing previous connection` in a loop | two installs share one device key (a copied data folder), or the network flaps | give each install its own identity; otherwise the newest connection wins by design |
| Certificate not issued | port 80 blocked or DNS not propagated yet | `dig +short signal.example.com`, then use the DNS-challenge variant |

## What has and has not been verified

Verified on the development machine (macOS arm64, Docker 29.10.1):

* the image builds from a clean context and runs **as uid 10001** via the compose
  file with a read-only root filesystem, and reports `(healthy)` through the
  `/healthz` + `/ws` upgrade probe;
* the smoke test passes 9/9 over `ws://127.0.0.1:8080` against that container,
  and over `wss://` through Caddy in front of it — from the host and from the
  smoke-test container — with certificate verification on (a local Caddy CA
  added through `NODE_EXTRA_CA_CERTS`, not `--insecure`);
* the real `remoti-agent` binary authenticates against the container and the
  server logs `device online`.

**Not** verified here, because it needs a public name and a second network:

* certificate issuance for a real DNS name (Let's Encrypt through the edge) —
  the TLS path itself was exercised end to end locally with `tls internal`, but
  not against a public ACME issuance;
* reachability from outside this house, and NAT traversal through an actual
  remote network;
* the built-in STUN responder from the internet (`3478/udp`), and an IPv6 edge.
