# Running a relay

A relay passes encrypted traffic between two devices that cannot reach each other directly. It never sees what is inside: Burrow's handshake and every message are end to end encrypted, and the relay only learns which device ids talk, when, and how much. Burrow uses [iroh's relay](https://github.com/n0-computer/iroh/tree/main/iroh-relay), which speaks HTTPS and WebSocket, so a relay is an ordinary web service on port 443 behind any domain you like.

Apps use n0's public relays unless told otherwise. They are free but rate-limited, and their domains are easy to list and block. Your own relay fixes both.

## Install

```sh
cargo install iroh-relay --features server
```

The relay's version should match the iroh version Burrow is built with (see `Cargo.lock`).

## Option 1: the relay on 443 with its own certificate

The relay gets a certificate from Let's Encrypt for your domain.

```toml
http_bind_addr = "[::]:80"
enable_quic_addr_discovery = true
relay_urls = ["https://relay.example.org/"]

[tls]
https_bind_addr = "[::]:443"
hostname = ["relay.example.org"]
cert_mode = "LetsEncrypt"
cert_dir = "/var/lib/iroh-relay/certs"
prod_tls = true
contact = "admin@example.org"
```

```sh
iroh-relay --config-path relay.toml
```

`enable_quic_addr_discovery` opens UDP 7842 so devices can learn their public address from the relay, which helps direct connections; leave it off where UDP is blocked anyway.

## Option 2: behind a web server or CDN

Run the relay on plain HTTP on localhost and let a web server that already holds a certificate for the domain pass `/relay` and `/ping` to it, with WebSocket upgrades allowed. This is the form that hides best: the relay is one path on a site that also serves other pages, and a CDN in front of it hides the server's address.

```toml
http_bind_addr = "127.0.0.1:3340"
relay_urls = ["https://example.org/hidden/path/"]
```

With Caddy:

```
example.org {
    handle_path /hidden/path/* {
        reverse_proxy 127.0.0.1:3340
    }
    file_server
}
```

Devices then use `https://example.org/hidden/path/`; they add `relay` and `ping` to that path. A CDN must have WebSockets enabled (Cloudflare does by default).

## Option 3: Docker Compose, ready to deploy

Everything in one folder: `Dockerfile`, `compose.yaml`, `relay.toml`. Replace `relay.example.org`, the contact address and the token; point the domain's A/AAAA record at the server; open TCP 80 and 443 (and UDP 7842 if you keep address discovery). Let's Encrypt needs port 80 reachable for its HTTP challenge on the first start and at every renewal.

`Dockerfile`:

```dockerfile
FROM rust:1-slim AS build
RUN cargo install iroh-relay --version 1.6.0 --locked --features server
FROM debian:stable-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/local/cargo/bin/iroh-relay /usr/local/bin/iroh-relay
ENTRYPOINT ["iroh-relay", "--config-path", "/etc/iroh-relay/relay.toml"]
```

`compose.yaml`:

```yaml
services:
  relay:
    build: .
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
      - "7842:7842/udp"
    volumes:
      - ./relay.toml:/etc/iroh-relay/relay.toml:ro
      - certs:/var/lib/iroh-relay/certs
volumes:
  certs:
```

`relay.toml`:

```toml
http_bind_addr = "[::]:80"
enable_quic_addr_discovery = true
relay_urls = ["https://relay.example.org/"]
access.shared_token = ["a-long-random-secret"]

[tls]
https_bind_addr = "[::]:443"
hostname = ["relay.example.org"]
cert_mode = "LetsEncrypt"
cert_dir = "/var/lib/iroh-relay/certs"
prod_tls = true
contact = "admin@example.org"
```

Start it with `docker compose up -d --build`, then check `https://relay.example.org/ping` answers. Keep the `--version` in the Dockerfile on the iroh version in Burrow's `Cargo.lock`.

## For people in mainland China

What is known about the paths, with one measurement from Beijing on a mobile network without a VPN (December 2026, Burrow's `diagnose()`):

| Path | From the mainland without a VPN |
| --- | --- |
| n0's public relays (`*.relay.n0.iroh.link`, TCP 443) | All four reached, slowly: an HTTPS ping took 1.2 s (Singapore) to 3.9 s (US west); relayed round trips to a friend abroad 0.9 to 1.7 s |
| Direct UDP and hole punching | Often lossy, and carrier NAT on phones frequently defeats it; since April 2024 the firewall decrypts QUIC Initials and blocks listed names, which Burrow's do not match |
| Nostr relays | All four defaults blocked |
| Mainline DHT | Works (159 nodes known); records, friend codes and public room listings use it |

A relay of your own is the dependable answer. Host it where mainland networks reach well (Hong Kong, Japan or Singapore with good routes to Chinese carriers, or a mainland server where that is allowed), on a plain-looking domain, TCP 443 only. A device is reachable only through its home relay, and relays do not pass traffic between them, so give everyone in the circle the same URL as an extra relay (`extraRelays` in Swift, `--extra-relay` on the command line). Devices then home on the relay the most of their friends and own devices report reaching, so a relay only the mainland devices reach becomes the home of those who talk with them, and a device whose home relay stops answering moves to another within about a minute.

## Keeping strangers off

A relay accepts anyone by default. To keep it to your circle, give it a token, as a top-level line (before any `[tls]` table):

```toml
access.shared_token = ["a-long-random-secret"]
```

and add the token to the URL the devices use: `https://relay.example.org/?token=a-long-random-secret`. A device whose home relay needs a token can only be reached there by devices that have the same URL with the token, so give it to the whole circle.

## Using it

- Swift: `BurrowNetwork(relays: ["https://relay.example.org/"])`. An empty list means no relays at all (direct connections only), nil means n0's.
- CLI: `burrow run <folder> --relay https://relay.example.org/` (repeatable).
- On top of n0's: `BurrowNetwork(extraRelays: ["https://relay.example.org/"])`, `--extra-relay https://relay.example.org/`.

Several relays can be listed; each device picks the nearest as its home relay and tells its friends. A proxy set in the system or in `HTTPS_PROXY`/`ALL_PROXY` is picked up by default for relay, Nostr and push connections, and direct paths stay open (`proxy: "auto"`). `"system"` or an explicit URL sends everything through it: every connection goes through a relay over TCP, so a relay the proxy can reach is required. `"none"` uses no proxy.
