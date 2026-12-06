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

## Keeping strangers off

A relay accepts anyone by default. To keep it to your circle, give it a token, as a top-level line (before any `[tls]` table):

```toml
access.shared_token = ["a-long-random-secret"]
```

and add the token to the URL the devices use: `https://relay.example.org/?token=a-long-random-secret`. A device whose home relay needs a token can only be reached there by devices that have the same URL with the token, so give it to the whole circle.

## Using it

- Swift: `BurrowNetwork(relays: ["https://relay.example.org/"])`. An empty list means no relays at all (direct connections only), nil means n0's.
- CLI: `burrow run <folder> --relay https://relay.example.org/` (repeatable).

Several relays can be listed; each device picks the nearest as its home relay and tells its friends. Behind a proxy (`proxy` in `BurrowNetwork`, `--proxy` on the command line) every connection goes through a relay over TCP, so a relay the proxy can reach is required.
