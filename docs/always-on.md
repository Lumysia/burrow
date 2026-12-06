# An always-on device

This is the `burrow` command used as an always-on device; [cli.md](cli.md) describes every command.

`burrow` is a small program that makes a computer that is always on (a home server, a NAS, a VPS) one more device of a person. It has no root key and never becomes the keeper. While it runs it:

- gets a copy of every direct message its person sends, and delivers it to friends whose devices the phone could not reach;
- keeps items friends hand it for others, under the usual seeding policy;
- fetches the attachments sent to its person, so their other devices and friends can get them from it;
- follows its person's device list as the keeper changes it.

It shows no one anything, but it is a full device of its person: it opens and checks every direct message to and from them, as their phone does. Whoever controls the machine (its owner, a hosting company, anyone who breaks in) can read those messages and act as that device. Run it only on a machine you would trust with your phone unlocked. Items it holds for friends' friends stay sealed to it.

## Linking

```sh
burrow link /var/lib/burrow
```

It prints a short code (and a link). On the person's keeper, add a device and type the code, then check that both show the same four words and type `yes`. Name the device on the keeper, for example "home server". Linking refuses the keeper role.

## Running

```sh
burrow run /var/lib/burrow --prefetch [--keep-days <n>] [--storage <bytes>] [--relay <url>]... [--no-dht]
```

The folder holds the device's own secret keys (`v1/device`, unencrypted on disk), `v1/state` (the person's device list and the lists before it, and the circle, as one snapshot written in one step), the inbox (`v1/inbox/`, every message it was handed, kept for `--keep-days` days, or until you delete it) and the attachments (`blobs/`); [cli.md](cli.md) lists the rest. `burrow` creates it, or narrows it, to be readable by its owner only, and writes its files that way. Back it up as a whole, or not at all: a copy of `v1/device` is a copy of the device. If the device is lost or the machine is no longer trusted, remove the device on the keeper.

Set `--storage` to what the disk can spare. It caps the attachments kept: 2 GiB unless set, 0 for no limit. Before fetching anything it makes room for the whole attachment, at most four at a time, and it does not fetch one bigger than the cap.

`burrow run` needs the `v1/device` key that `link` made and stops without it; a key is made only by `link`. If `v1/state` does not read, `burrow run` stops with an error instead of starting with an empty one that would overwrite it on the next save; restore the file from a backup. It saves and closes cleanly on SIGINT and SIGTERM, so `systemctl stop` and `docker stop` lose nothing. `status` shows whose device it is, the devices and the friends.

### systemd

```ini
[Unit]
Description=Burrow always-on device
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/burrow run /var/lib/burrow --prefetch
DynamicUser=yes
StateDirectory=burrow
Restart=on-failure
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallFilter=@system-service
MemoryDenyWriteExecute=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target
```

Link once with the same user and folder, for example `systemd-run --pty -p DynamicUser=yes -p StateDirectory=burrow burrow link /var/lib/burrow`.

### Docker

```dockerfile
FROM rust:1 AS build
WORKDIR /src
COPY . .
RUN cargo build --release --bin burrow

FROM debian:stable-slim
RUN apt-get update && apt-get install -y ca-certificates && rm -rf /var/lib/apt/lists/* \
    && useradd --system --home-dir /data burrow && mkdir -m 0700 /data && chown burrow /data
COPY --from=build /src/target/release/burrow /usr/local/bin/burrow
USER burrow
VOLUME /data
ENTRYPOINT ["burrow"]
CMD ["run", "/data"]
```

```sh
docker build -t burrow .
docker run -it --rm -v burrow:/data burrow link /data
docker run -d --restart unless-stopped --network host -v burrow:/data burrow run /data --prefetch --storage 20000000000
```

Host networking lets it take direct connections; without it, it still works through relays.
