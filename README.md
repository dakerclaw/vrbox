# VRbox



Install and configure VLESS (Reality / TLS), TUIC, hysteria2 and ShadowTLS on your
Linux server with a single command.

`vrbox` builds a Docker Compose stack (sing-box or xray engine) in front of a
TLS-terminating proxy, generates the client configuration and QR codes, and gives
you a conversational text menu plus an optional Telegram bot to manage users.

It is a hardened fork of [reality-ezpz](https://github.com/aleskxyz/reality-ezpz)
with three design rules on top of the upstream feature set:

1. **One port, `443`, carries both the proxy and the website.** The default setup
   binds `443` alone (the plain-HTTP entry point is off unless `--http-port`
   asks for one). On `443` haproxy only reads the SNI of the TLS
   ClientHello and forwards the stream untouched: connections carrying the
   camouflage SNI go to the engine (REALITY has to inspect the handshake itself,
   so TLS is not terminated there), everything else lands on nginx and your own
   site. Port `80` is used by exactly one mode — `letsencrypt`, which the ACME
   HTTP-01 challenge forces — and only when you ask for it.
2. **Every component comes from its own upstream.** Container images are the
   official ones, and Cloudflare WARP is registered directly against the
   Cloudflare client API.
3. **Camouflage target and website are separate.** A probe carrying the
   camouflage SNI is relayed to a real **remote** site set at deployment; only
   traffic without that SNI (a browser opening `https://<ip>`) reaches
   **your own** site. See [Website and camouflage](#website-and-camouflage).

---

## Features

* Docker + Compose installed and configured automatically
* `sing-box` or `xray` engine (default `sing-box`); `reality`, `letsencrypt` or
  `selfsigned` TLS (default `reality`)
* Transports: `tcp`, `http`, `grpc`, `ws`, `tuic`, `hysteria2`, `shadowtls`
  (default `tcp`)
* **Two protocols on one port**: `--quic-transport` adds a `hysteria2` or `tuic`
  listener next to the TCP transport, sharing the same port number (one TCP, one
  UDP) and the same user list; the QUIC side uses the local `server.crt` and the
  links ship with certificate verification disabled.
* Multi-user with per-user UUID/password, client links and QR codes
* Cloudflare WARP outbound (free and WARP+ license), zero extra images
* BBR congestion control switched on automatically (`tcp_bbr` + the `fq` qdisc,
  written to `/etc/sysctl.d`), plus kernel socket/backlog tunables
* Letsencrypt certificate issuance and renewal through certbot
* Optional "safe internet" mode (blocks ads/malware, optionally adult content)
* Conversational text menu and Telegram bot for user management; main menu
  entry 6 uninstalls the stack (after an explicit confirmation)
* nginx serves your own site from `./website` on `https://<ip>` (sharing `443`
  with the proxy); the plain-HTTP `--http-port` entry point is off unless you ask
  for one; in `reality`/`shadowtls`
  the fallback target stays a remote site, never your own
* Password-protected backup / restore of users and configuration
* Kernel tunables, IPv6 support, `tcp`/`http`/`grpc`/`ws` multiplexing behind haproxy
* A public IPv6 address is detected during the install: when there is one, every
  printed client link also comes in an IPv6 flavour (tagged `-ipv6`); otherwise
  the output says so and only the IPv4 link is shown

---

## Requirements

* Linux with `apt` (Debian/Ubuntu) or `yum` (RHEL family) — anything else works as
  long as `curl`, `openssl`, `jq`, `qrencode`, `zip`/`unzip` and Docker
  with the Compose plugin are available
* `x86_64` or `arm64`
* Root access
* A public IP. **A domain of your own is not required** — see
  [Do I need my own domain?](#do-i-need-my-own-domain). One is needed only for
  `letsencrypt`.
* Linux 4.9 or newer if you want BBR — older kernels are still fine, BBR is
  skipped with a warning there (see
  [Kernel tuning and BBR](#kernel-tuning-and-bbr))

---

## Quick start

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh)
```

The installer writes everything to `/opt/vrbox`, starts the stack, prints
the first client configuration and opens the management menu on demand. It also
places **a copy of this script itself at `/opt/vrbox/vrbox.sh`**, which is what
every later management command runs; because that copy lives in the configuration
directory, each run refreshes it to the current version. This has nothing to do
with the Telegram bot being enabled — the bot merely mounts the same directory.

**The first install asks which protocol to serve**, but only when the script is
run directly from a terminal (`bash vrbox.sh`), no configuration exists yet and
no flag was given. The choices are `reality`, `reality + hysteria2`,
`reality + tuic`, `hysteria2` and `tuic`. A piped `curl | bash` (stdin is not a
terminal), CI, the bot, or any explicit flag skips the prompt and installs from
the flags/defaults exactly as before.

Common invocations:

```bash
# plain install with defaults (reality, sing-box, 443 shared by proxy and site)
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh)

# name the remote site the camouflage falls back to (also becomes the SNI)
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --camouflage www.microsoft.com

# pick your own proxy port (the website stays on the shared 443)
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --port 2087

# publish the plain-HTTP website entry point when you need one
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --http-port 8080

# letsencrypt certificate (this mode is the only one that binds port 80)
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --security letsencrypt --server vpn.example.com

# reality plus hysteria2 on the same port: 443/tcp reality, 443/udp hysteria2
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --quic-transport hysteria2
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --quic-transport tuic

# TUIC / hysteria2 on their own (QUIC over UDP): no domain needed, a self-signed cert is enough
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --transport hysteria2 --security selfsigned
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --transport tuic --security selfsigned

# open the management menu later
bash /opt/vrbox/vrbox.sh --menu
```

### Lightweight installer (`vrboxlite.sh`)

A self-contained alternative for when Docker is not wanted: it installs the
latest stable sing-box from GitHub, writes a VLESS + XTLS-Vision + REALITY
configuration, runs it under systemd and prints the IPv4 (and, when available,
IPv6) share links. Debian/Ubuntu only, no domain needed.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrboxlite.sh)
```

It manages the installation afterwards too:

```bash
# node name, keys and share links
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrboxlite.sh) --info

# stop and remove everything it installed
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrboxlite.sh) --uninstall

# unattended install on another port with another camouflage site
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrboxlite.sh) \
  -y --port 8443 --sni www.apple.com
```

Flags: `--sni`, `--handshake`, `--port`, `--ipv6-port`, `--uuid`, `--sid`,
`--name`, `--version`, `--mirror`, `--no-bbr`, `-y`, `--info`, `--uninstall`,
`--help`. Its parameters are kept in `/etc/sing-box/.install-state`, so a re-run
reuses the node settings (SNI, port, UUID, short id, name) - but it generates a
new Reality key pair, so every client needs the refreshed link afterwards. When
the host has a public IPv6 address, the interactive install also offers a
separate IPv6 listen port (leave it empty to share the IPv4 port).

A SNI that resolves to the server itself is allowed (self-camouflage), but then
the REALITY fallback must not point back at the proxy: pass
`--handshake 127.0.0.1:8443` (or whichever port the local website listens on).
Without it the lite installer stops instead of creating a loop.

---

## Port policy

| Listener | Default host port | Controlled by | Notes |
| --- | --- | --- | --- |
| Proxy + website (HTTPS) | `443/tcp` (and `/udp` for tuic/hysteria2/`--quic-transport`) | `--port` | Two jobs on one port, split by SNI in haproxy; `80` is refused |
| Website (plain HTTP) | off (unpublished) | `--http-port` | Served by nginx out of `./website`; listens only when a port is given (the `443` site stays up either way) |
| ACME challenge | `80/tcp` | forced | **Only** in `--security=letsencrypt` mode |

Behaviour worth knowing:

* A default installation publishes `443/tcp` and nothing else.
  On `443` haproxy makes a single SNI decision: the camouflage SNI is passed to
  the engine byte for byte, everything else (a browser opening `https://<ip>`,
  any other host name) goes to nginx. In the default (`reality`) mode that site
  uses a self-signed certificate, so the first visit warns about it — expected.
* `--ipv6-port <port>` publishes the IPv6 listener on its own host port while
  `--port` keeps IPv4 (and the container port stays `443` for both). Use it on a
  NAT host whose IPv4 is forwarded from another port, e.g. IPv4 `10401` and IPv6
  `443`. It only changes the host mapping; the IPv6 client links then carry that
  port. The interactive first install offers it when IPv6 was detected.
* The proxy port and the website port must differ: `--port 443 --http-port 443`
  is refused.
* `--http-port off` leaves the plain-HTTP listener off (it is the default);
  `https://<ip>` keeps working because it shares `443` with the proxy, so the
  nginx container stays.
* Selecting `--security letsencrypt` switches the HTTP port to `80` and says so,
  because the ACME HTTP-01 challenge has no other port. Switching back to
  `reality`/`selfsigned` returns to the default, i.e. unpublished.
* `selfsigned` + `tcp` uses the same SNI split as `reality` (the engine owns TLS,
  the website uses the self-signed certificate). With the `http`/`grpc`/`ws`
  transports haproxy terminates TLS itself and routes by path, so the website is
  on `443` too (`letsencrypt` uses the certificate you obtained, `selfsigned`
  still gets a browser warning).
* `letsencrypt` + `tcp` is the one exception: a browser and a proxy client send
  the very same SNI, so nothing can tell them apart — `443` stays with the proxy
  and the website is only reachable on `--http-port` (unpublished by default;
  pass a port to enable it).

---

## Stacking a QUIC protocol on the same port

`--quic-transport <hysteria2|tuic>` opens a QUIC entry point next to the TCP
transport. It is not a second installation; it is one more inbound in the same
engine:

* **Port**: it shares the *number* of `--port`. The transport runs over TCP, QUIC
  over UDP, and the kernel keeps separate socket tables for the two, so
  `443/tcp` and `443/udp` listen at the same time without a second port.
* **Prerequisites**: the engine has to be sing-box (xray has no hysteria2/tuic
  inbound) and the main transport has to be a TCP one (`tcp`, `http`, `grpc`,
  `ws`, `shadowtls`). Switching the transport to `hysteria2`/`tuic` or the engine
  to `xray` while the co-install is on is refused with a hint to turn it off
  first.
* **Certificate**: the QUIC side uses `server.crt`/`server.key`. `reality` does
  not create that pair, so enabling the co-install generates a self-signed one
  and mounts it; `letsencrypt` reuses the certificate it obtained. Clients skip
  verification by default (`insecure=1` / `allow_insecure=1`); verification is
  only requested in `letsencrypt` mode when the client connects to the domain.
* **Users**: one list serves both sides, no separate accounts. The QUIC password
  is derived from the first 16 hex characters of `sha256(user + uuid)`, so it
  survives a reinstall as long as the UUID does; tuic also carries the UUID as
  its `uuid`.
* **Output**: the printed client configuration shows the QUIC link (`hy2://` or
  `tuic://`) and its IPv6 twin after the main link, each with a QR code.
  `--format clash` appends the QUIC proxy to `proxies`, `--format singbox`
  prints an extra outbound tagged `proxy-quic`, `--format json` puts both
  outbounds into one `outbounds` array, and `--format v2ray` cannot express QUIC
  and says so.
* **Health**: `--doctor` also checks that `<port>/udp` is listening, and
  `--open-firewall` opens that UDP port too.
* **Switching**: menu entry 18, "QUIC co-install", toggles it or changes the
  protocol at any time; restart the stack afterwards.

---

## Website and camouflage

Two different jobs, deliberately kept apart:

| | What it is | Where it lives |
| --- | --- | --- |
| **Camouflage** | What an unauthenticated probe sees on the proxy port. In `reality` the engine forwards the TLS handshake to a real remote site instead of answering it itself; in `shadowtls` the handshake server is that site. | `--camouflage <domain[:port]>`, a real remote site, set automatically at deployment |
| **Website** | A normal site of your own, served by nginx from `./website`, reachable as `https://<ip>` (sharing the proxy's `443`); the plain-HTTP `--http-port` entry needs an explicit port. | drop files into `./website`; ports via `--port` / `--http-port` |

```bash
# camouflage = www.microsoft.com, proxy and site share 443 (plain HTTP off)
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --camouflage www.microsoft.com

# serve your own site: drop files into the docroot, nothing else to do
ls /opt/vrbox/config/website
```

Notes:

* `--camouflage` defaults to `www.fastly.com` and also sets the SNI, because a
  probe sends the SNI and compares the certificate it gets back against it. Set
  `--domain` as well only if you deliberately want them to differ, and expect a
  warning if you do: a mismatch is visible to an active probe.
* A camouflage target must not resolve back to this server on a proxy entry
  port (or to a loopback address on the listener): unauthenticated probes would
  be relayed into the proxy again forever. `vrbox.sh` refuses such a
  configuration, refuses a menu save that would create it (restoring the edited
  camouflage/SNI), and `--doctor` reports it as a hard failure. Point the fallback at a remote site, or use
  `--camouflage self` to fall back to your own domain's real certificate.
  Behind a CDN this check is safe: only addresses assigned to this host (and a
  literal `--server` IP) count as local, not the public addresses a server
  domain resolves to.
* Using the proxy to SSH into the same server on TCP 22 keeps working: both
  engine configs route TCP 22 to this host's own addresses (its global
  interface addresses, a literal `--server` IP and the detected IPv6 address)
  straight to the direct `internet` outbound, before the private/loopback
  reject rules and even while WARP carries everything else. Other ports to
  local or private addresses stay blocked. `--doctor` lists the addresses
  covered; loopback and link-local addresses are never used because the engine
  runs in its own container network namespace.
* REALITY's documented minimum for a target site is **TLS 1.3 + H2**, so qualify
  a candidate before relying on it — `openssl s_client -connect <host>:443
  -servername <host> -tls1_3 -alpn h2 </dev/null | grep ALPN` has to answer
  `ALPN protocol: h2`, and the same command without `-alpn` has to negotiate
  `TLSv1.3`. The shipped default clears both, and so do `www.microsoft.com`,
  `www.apple.com` and `www.cloudflare.com`. A site that answers `http/1.1`
  instead (Akamai's own front page, for one) sits below that minimum: the ALPN
  it advertises does not match what the site it claims to be would offer.
* Upgrading from a version without `--camouflage` carries the old `domain` value
  over to it, so the fallback target does not change under your feet.
* The first run writes a neutral placeholder page to
  `/opt/vrbox/config/website/index.html`. **An existing file is never
  overwritten** — put your own site there and it survives upgrades.
* In the `reality`/`shadowtls` modes only connections carrying the camouflage SNI
  reach the engine; opening the server by IP (or with any other host name) gives
  your own site. The other way round, visiting this machine with the camouflage
  SNI still shows the remote site — which is exactly what an active probe should
  see.
* To replace the self-signed certificate on `443`, write the full chain and the
  key to `/opt/vrbox/config/certificate/server.crt` and `server.key`, then
  restart the nginx container.

---

## Do I need my own domain?

No. The default mode never uses a domain you own, and since this fork serves your
own website through nginx, you do not need one for that either.

| Mode | Own domain needed? | What the handshake carries |
| --- | --- | --- |
| `reality` (default) | No | The SNI is the **remote** camouflage site (`--camouflage`, default `www.fastly.com`), and a probe gets that site's real certificate back |
| `shadowtls` transport | No | The handshake server is the remote camouflage site as well |
| `selfsigned` | Not strictly | A self-signed certificate; clients must accept an untrusted one (`allow_insecure`/`insecure=1`), which an active probe can notice |
| `letsencrypt` | **Yes** | A publicly trusted certificate for your own domain — ACME HTTP-01 needs that domain to resolve to this machine and needs port `80` |

So for a plain IP-only box there is nothing to name at all:

```bash
# reality + sing-box, camouflage defaults to www.fastly.com — nothing to supply
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh)

# still no domain, but choose what a probe will see instead
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh) \
  --camouflage www.microsoft.com
```

* No DNS record to create and no certificate to issue locally: in the
  `reality`/`shadowtls` modes the engine relays the handshake to the remote site
  instead of terminating it, so no `server.crt`/`server.key` is generated and
  nothing is mounted into the engine container.
* `--server` accepts a bare public IP as long as `letsencrypt` is not in play; the
  address is auto-detected when it can be, and only then does an empty value abort
  the install with a hint.
* `ws`, `tuic` and `hysteria2` are refused together with `reality` (they need real
  TLS termination). Without a domain the useful combinations are `reality` with
  `tcp`/`http`/`grpc`, `selfsigned` with `tcp`/`http`/`grpc`/`tuic`/`hysteria2`/
  `anytls`, or the `shadowtls` transport — so **TUIC and hysteria2 need no domain**,
  just `--security selfsigned`. Both run over QUIC (UDP): the links carry
  `insecure=1` for the self-signed certificate, and the provider firewall has to
  allow `<port>/udp`.
* What is refused is tying `reality` to the *same transport*, not running both on
  one machine. To serve `reality` and `hysteria2` (or `tuic`) together, stack them
  with `--quic-transport`: the main transport stays `reality` + `tcp` and the QUIC
  inbound listens on UDP, sharing only the port number and the user list. See
  [Stacking a QUIC protocol on the same port](#stacking-a-quic-protocol-on-the-same-port).
* The trade-off is that you are borrowing someone else's domain: pick a site that
  is reachable from **both** the server and the client, with an ordinary-looking
  TLS stack. See [Security notes](#security-notes).

---

## Official sources only

| Component | Image | Registry |
| --- | --- | --- |
| xray engine | `ghcr.io/xtls/xray-core:26.12.31` | GHCR, published by XTLS |
| sing-box engine | `ghcr.io/sagernet/sing-box:v1.14.13` | GHCR, published by SagerNet |
| nginx | `nginx:1.30.9` | Docker Hub official library |
| haproxy | `haproxy:3.5.2` | Docker Hub official library |
| certbot | `certbot/certbot:v5.12.1` | Docker Hub, official certbot image |
| Telegram bot base | `python:3.15.3-alpine` | Docker Hub official library |

Every image is pinned to the newest **stable** release of its project, never to a
floating tag such as `latest`, so two servers installed months apart run exactly
the same code. The optional hardened Docker socket proxy (`--harden-docker
true`) uses `tecnativa/docker-socket-proxy` from its current `3.4` line, pinned
by its multi-arch index digest: upstream deprecated the old `v0.x.y` tags in
v0.6.0 and now rebuilds `3.4` / `lts` / `latest` from new base images. When
bumping an image, change `image[]` at the top of `vrbox.sh` and this table
together.

The engine container always runs with an explicit `command`
(`run -c /etc/<core>/config.json`), so the deployment does not depend on an
image's default `CMD`.

Other sources:

* Docker is installed from `https://get.docker.com`, Compose from the official
  `docker/compose` GitHub release.
* `tgbot.py` and the copy of this script placed in `/opt/vrbox` are pulled
  from this repository; the bot prefers the local copy and only downloads when it
  is missing.
* Route rule sets come from SagerNet's official `sing-geosite` repository. The
  private destination ranges are inlined in the generated configuration instead of
  being downloaded.
* Cloudflare WARP registration uses the official
  `api.cloudflareclient.com/v0a1922` endpoint with a locally generated X25519 key
  pair (OpenSSL). There is no `wgcf` image and no `.toml` file on disk.

Two network dependencies are not first-party and can be redirected:

| Variable | Default | Purpose |
| --- | --- | --- |
| `BACKUP_UPLOAD_URL` | `https://temp.sh/upload` | Where `--backup` uploads the encrypted archive |
| `RULESET_BASE_URL` | community `sing-box-rules` mirror | The `bypass` rule set, which has no upstream equivalent |

```bash
BACKUP_UPLOAD_URL=https://files.example.com/upload \
RULESET_BASE_URL=https://rules.example.com/sing-box \
  bash /opt/vrbox/vrbox.sh
```

---

## Command line reference

<details>
<summary>Click to expand the full option table (30 options)</summary>

| Option | Description |
| --- | --- |
| `-t, --transport <tcp\|http\|grpc\|ws\|tuic\|hysteria2\|shadowtls>` | Transport protocol (default `tcp`) |
| `-d, --domain <domain>` | SNI domain used for the Reality handshake (default follows `--camouflage`) |
| `--camouflage <domain[:port]>` | Remote site unauthenticated probes are relayed to, in the `reality`/`shadowtls` modes (default `www.fastly.com`; port defaults to `443`) |
| `--server <server>` | Public IP or domain of this machine; a domain is required for `letsencrypt` |
| `--port <port>` | Proxy port, also used by the website over HTTPS (default `443`) |
| `--ipv6-port <port\|off>` | Separate host port for the IPv6 listener (default `off`: both families use `--port`); only the host mapping changes, the container always listens on `443` |
| `--http-port <port\|off>` | Host port of the plain-HTTP website served by nginx (default `off` = unpublished; pass a port to publish it) |
| `-c, --core <xray\|sing-box>` | Engine (default `sing-box`) |
| `--security <reality\|letsencrypt\|selfsigned>` | TLS mode (default `reality`) |
| `--quic-transport <off\|hysteria2\|tuic>` | Add a QUIC (UDP) listener on the **same port number** as the TCP transport, sharing the user list; needs sing-box and a TCP main transport (default `off`) |
| `--enable-safenet <true\|false>` | Block ads/malware, plus adult content on sing-box |
| `--enable-bbr <true\|false>` | Enable the BBR congestion control and the `fq` qdisc (default `true`; skipped with a warning on kernels that lack BBR) |
| `--enable-warp <true\|false>` | Route outbound traffic through Cloudflare WARP |
| `--warp-license <license>` | WARP+ license key |
| `--regenerate` | Regenerate Reality keys and short id |
| `--restart` | Restart the stack |
| `--default` | Reset to the default configuration |
| `--show-server-config` | Print the server side configuration |
| `--add-user <username>` | Add a user |
| `--list-users` | List users |
| `--show-user <username>` | Print the client link and QR code of a user |
| `--delete-user <username>` | Delete a user |
| `--enable-tgbot <true\|false>` | Enable the Telegram bot |
| `--tgbot-token <token>` | Telegram bot token |
| `--tgbot-admins <user1,123456789>` | Bot admins: Telegram usernames (no `@`) or numeric user ids |
| `--backup` | Create and upload a backup archive |
| `--restore <url\|file>` | Restore from a backup |
| `--backup-password <password>` | Password-protect the backup |
| `-m, --menu` | Open the management menu |
| `-u, --uninstall` | Remove the stack, delete `/opt/vrbox` and the kernel tuning drop-in |
| `-h, --help` | Show help |

</details>

---

---

## Management menu

`bash /opt/vrbox/vrbox.sh --menu` opens a plain-text menu: every entry is
numbered and you pick one by typing its number, so it needs no cursor keys and
works the same on a mobile SSH client as on a desktop terminal.

* Choices are made by number; `q`, or an empty line, steps back
* A prompt shows the **current value**: press Enter to keep it, and with no
  current value Enter steps back
* A confirmation accepts `y` / `n`; Enter takes the default shown in the prompt
* `Ctrl-D` steps back from anything
* The screen is never cleared, so the client configuration and QR code printed
  earlier stay in the scrollback

> Earlier releases used full-screen whiptail dialogs, which need roughly 32
> terminal rows and a cursor and were therefore unusable on a phone. They have
> been replaced entirely, and `whiptail` is no longer a dependency.

## User management

```bash
bash /opt/vrbox/vrbox.sh --add-user john
bash /opt/vrbox/vrbox.sh --show-user john   # client link + QR code
bash /opt/vrbox/vrbox.sh --list-users
bash /opt/vrbox/vrbox.sh --delete-user john
```

Usernames must be alphanumeric (`A-Z`, `a-z`, `0-9`).

## Telegram bot

```bash
bash /opt/vrbox/vrbox.sh \
  --enable-tgbot true \
  --tgbot-token 123456789:AA... \
  --tgbot-admins your_telegram_username,123456789
```

The bot runs in its own container, mounts `/opt/vrbox` and executes the
locally mounted copy of this script with an argv list — a username coming from a
button can never be interpreted as a shell command. The only command is `/start`,
which lists the three buttons; viewing, adding and deleting users go through that
menu.

Note that the bot container mounts the Docker socket and therefore effectively has
root-equivalent permissions. Enable it only if you need it.

### Admin list: username or numeric id

Every entry of `--tgbot-admins` is either a Telegram username or the numeric id of
the account. Separate them with `,` and no spaces; the two forms can be mixed.

| Form | Example | Rule |
|---|---|---|
| Telegram username | `dakerclaw` | No `@`; 5-32 characters, starts with a letter, letters/digits/underscores only, may not end with `_` |
| Numeric id | `123456789` | The permanent account number, 4-15 digits |

**An account that never picked a username can only be authorised by its numeric
id.** A username is optional in Telegram, can be changed at any time and may be
recycled by somebody else once released; the numeric id is bound to the account
for good and is never reused, so it is the safer choice. Both forms are compared
when a caller is checked, and usernames are matched **case-insensitively**.

### How to find your numeric id

Any of these takes about 30 seconds:

1. **@userinfobot** (recommended): open https://t.me/userinfobot and press Start
   (or send it anything). The line starting with `Id:` in its reply is your
   numeric id.
2. **@getidsbot**: open https://t.me/getidsbot and send it a message; the digits
   after `ID:` in its reply are your numeric id.
3. **Without a third-party bot**: the bot you just created is the lookup tool.
   Send `/start` to `@your_bot` from Telegram first, then run:

   ```bash
   curl -s "https://api.telegram.org/bot<your BOT_TOKEN>/getUpdates" \
     | grep -o '"from":{"id":[0-9]*' | head -1
   ```

   The digits after `"id":` are your numeric id (that is `message.from.id`).
   Do it before the bot container starts, or stop that container first — once it
   runs it consumes the queued updates itself.

Three things worth knowing:

1. **Private chats only.** The chat itself is what gets checked: in a private chat
   it stands for your account, while in a group it is the group and you will not be
   recognised as an admin — and the client configurations, QR codes included, would
   be posted into that group.
2. **Renaming means updating the list.** The list is injected into the container as
   the `BOT_ADMIN` environment variable, so re-running the configuration is required
   for it to take effect. With a numeric id there is nothing to update.
3. **The management menu configures it too.** `bash /opt/vrbox/vrbox.sh --menu` →
   "Telegram Bot" accepts both forms in its input box.

## Cloudflare WARP

```bash
bash /opt/vrbox/vrbox.sh --enable-warp true
bash /opt/vrbox/vrbox.sh --enable-warp true --warp-license XXXXXXXX-XXXXXXXX-XXXXXXXX
```

Registration creates a free WARP device against Cloudflare, stores the device id,
token, client id, interface addresses and the locally generated private key in
`/opt/vrbox/config`, and uses the device as the engine's outbound. Turning
WARP off deletes the device on Cloudflare's side.

## Kernel tuning and BBR

Every run writes `/etc/sysctl.d/99-vrbox.conf` and applies it, so the
tuning survives reboots by being a normal sysctl drop-in. On top of the socket
buffer, backlog and conntrack values, **BBR is enabled by default**:

```ini
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
```

BBR lives in the kernel, so there is nothing to install from a repository — the
installer loads `tcp_bbr` and `sch_fq` and writes the two keys. What it does *not*
do is pretend: the state is read back from `/proc` and reported.

```
$ bash /opt/vrbox/vrbox.sh --show-server-config
...
BBR: ON (kernel: bbr, qdisc: fq)
```

| Situation | What happens |
| --- | --- |
| Normal kernel (4.9+) | The module is loaded, both keys are written and BBR is active immediately |
| Kernel without BBR (older than 4.9, or a container that cannot load its host's modules) | A warning is printed and **the two keys are left out of the file**, so nothing fails on every reboot afterwards. Every other tunable is still applied |
| You pass `--enable-bbr false` | The two lines are dropped from the file, and the live kernel is only reset if it was `bbr`/`fq` — a congestion control you picked yourself is never overwritten |
| The kernel rejects one key | That key is named in a warning and the remaining keys are still applied |

Because each key is written on its own, a kernel that refuses one setting can no
longer leave BBR quietly unapplied while the installer reports success.

Note that this is the **kernel** congestion control. The `hysteria2` transport
additionally advertises `congestion_control=bbr` in its QUIC configuration, which
is a client-side transport setting and is independent of this.

```bash
bash /opt/vrbox/vrbox.sh --enable-bbr false   # turn it off
bash /opt/vrbox/vrbox.sh --enable-bbr true    # turn it back on
```

---

## Backup and restore

```bash
# upload an encrypted archive, prints a URL
bash /opt/vrbox/vrbox.sh --backup --backup-password 'a strong password'

# restore on this or another machine
bash /opt/vrbox/vrbox.sh --restore <url-or-path> --backup-password 'a strong password'
```

The archive contains the user list and `/opt/vrbox/config`. Always use a
password: without one the archive is a plain zip of your keys.

## Upgrade

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dakerclaw/vrbox/main/vrbox.sh)
```

Re-running the installer keeps the existing configuration; missing keys (for
example `http_port` or the new `camouflage`) are added automatically, and the
script copy inside the configuration directory is refreshed too. Note that the
`http_port` factory value is now "unpublished": an old config that never wrote
the key gets `off`, while an instance that named a port keeps it — an upgrade
never closes an entry point behind your back.

Re-running in an interactive terminal asks what to do when an installation is
already there:

1. **Upgrade**: keep the configuration and users, install the current version
2. **Reinstall**: start over (users, the Reality key pair and the website are
   deleted; it asks again before doing it)
3. **Show links**: print the client links of the installed version

Piped runs (`curl | bash`), runs with explicit settings and the Telegram bot are
not asked: they print "this run upgrades it" and finish with
`Upgrade finished successfully.`

## Release notes

Newest first. **A pin-only change needs no data migration**: re-running the installer swaps the
images and keeps the configuration and users in `/opt/vrbox`, so UUIDs, the Reality public key
and the short id stay the same and existing client links keep working.

| Date | Change |
| --- | --- |
| 2027-01-01 | Every pinned image re-checked against upstream stable releases: xray moved to `26.12.31`, sing-box to `v1.14.13` (1.15 is still a beta) and haproxy to `3.5.2` (its library image is now published). nginx `1.30.9` (nginx.org stable; 1.31 is mainline), certbot `v5.12.1`, python `3.15.3-alpine` (3.16 is still alpha), `python-telegram-bot==22.8`, `qrcode[pil]==8.3.1` and the optional `tecnativa/docker-socket-proxy:3.4` digest were already the newest stable releases. Pin-only change: configuration and client links are unchanged. |
| 2026-12-29 | SSH to the same server on TCP 22 through the proxy is explicitly allowed again: `vrbox.sh` emits a `self-ssh` route before the private/loopback reject rules in both the sing-box and xray configs, matching this host's global interface addresses, a literal `--server` IP and the detected IPv6 address, and sending them directly to the `internet` outbound (also when WARP is on). All other local and private destinations remain blocked, and the looping-camouflage guard is unchanged (a fallback on port 22 is not a loop). `--doctor` reports the covered addresses. |
| 2026-12-28 | Every image moved to its newest stable release: xray `26.12.22`, sing-box `v1.14.11`, nginx `1.30.9`, haproxy `3.5.1` (the newest image published on Docker Hub; upstream 3.5.2 has no library image yet), certbot `v5.12.1`, and `qrcode[pil]==8.3.1` in the bot image (python `3.15.3-alpine` and python-telegram-bot `22.8` were already the newest). The opt-in hardened Docker socket proxy moved off the now-deprecated version tag to `tecnativa/docker-socket-proxy:3.4` pinned by its multi-arch index digest. All configuration formats and client links are unchanged. |
| 2026-12-28 | `vrbox.sh` now refuses a `reality` / `shadowtls` camouflage target that resolves to this server on a proxy entry port (or to a loopback address on the listener), the same self-loop guard `vrboxlite.sh` already had: `build_config` rejects it, menu saves are refused with camouflage/SNI edits rolling back, and `--doctor` reports it and points at `--camouflage self`. `vrboxlite.sh`'s fallback sing-box version is `v1.14.11`. |
| 2026-12-12 | Added `--ipv6-port`: a separate host port for the IPv6 listener while IPv4 keeps `--port` (the container port stays 443). For NAT hosts whose IPv4 is forwarded from another port. The interactive first install asks for it only when IPv6 was detected, and the IPv6 client links, `--doctor`, `--open-firewall` and the server summary follow it. |
| 2026-12-12 | Added `vrboxlite.sh`, a Docker-free sing-box installer (VLESS + Vision + REALITY under systemd, with `--info`, `--uninstall` and unattended flags). |
| 2026-12-12 | Removed the compatibility code for old installations: the installer no longer migrates `/opt/reality` or `/opt/reality-ezpz`, rewrites old config keys or moves a stored `port=8443` to `443`. It targets fresh installs on the current layout; `--uninstall` removes only `/opt/vrbox`. |
| 2026-12-12 | Project renamed to **VRbox**: repository `vrbox`, script `vrbox.sh`, install directory `/opt/vrbox`, compose project and network `vrbox`, kernel drop-in `/etc/sysctl.d/99-vrbox.conf`. The REALITY protocol and the `reality` TLS mode keep their names. |
| 2026-12-12 | Re-running the installer with an installation already present asks in a terminal: upgrade (keep the configuration) / reinstall (start over) / show the installed version's client links. Non-interactive runs only say "this run upgrades it" and end with `Upgrade finished successfully.` |
| 2026-12-11 | The IPv6 and BBR status lines are printed on the **first install** only; later runs (`--show-user`, the menu, `--doctor`, ...) no longer repeat them, while the IPv6 probe and the kernel tuning still run every time. |
| 2026-12-11 | sing-box `v1.14.9` (upstream's newest stable release as of today; the GHCR image was confirmed to exist for amd64/arm64). |
| 2026-12-09 | Every image moved to its newest stable release: sing-box `v1.14.8`, nginx `1.30.8`, certbot `v5.11.0`, haproxy `3.4.9`, python `3.15.3-alpine`. xray stays at `26.11.9`, which is already upstream's latest. All patch-level; config format and client links unchanged. |
| 2026-12-01 | sing-box `v1.14.4` → `v1.14.6` (the hysteria2 / tuic co-install was re-verified on it). |
| 2026-11-20 | Added the same-port QUIC co-install: `--quic-transport hysteria2\|tuic` runs QUIC next to the main transport on the same port number (TCP + UDP). Added "Uninstall" as item 6 of the menu. |
| 2026-11-12 | xray `26.10.31` → `26.11.9`; certbot bumped to `v5.10.0`; fixed `--check-update` for python (query by 3.x family, so a recently rebuilt older branch cannot look newer). |

See the section above for the upgrade command. The `image[]` block at the top of `vrbox.sh` is the
single source of truth; the image table under "Official sources only" must be updated with it.

## Uninstall

```bash
bash /opt/vrbox/vrbox.sh --uninstall   # keeps the Docker packages
```

`--uninstall` stops and removes every container this project created (engine, nginx, haproxy,
certbot, telegram bot), then deletes the configuration directory and the kernel tuning drop-in
`/etc/sysctl.d/99-vrbox.conf`; the images are kept. It needs root; the Docker
packages and `/etc/docker/daemon.json` are left alone.

No flag needed either: `bash /opt/vrbox/vrbox.sh --menu` → main menu entry **6**,
"Uninstall". It spells out what disappears (containers, users, keys, website, and client
configurations that stop working at once) and only runs when the answer is `yes`; Enter,
`n` or `Ctrl-D` cancel and leave everything as it is.

---

## Security notes

* Reality is designed to be indistinguishable from a real TLS site; keep the SNI
  domain and the port realistic for your threat model. The camouflage site should
  be a real, popular HTTPS site the machine can reach, and the SNI should be that
  same domain — a probe compares the certificate it gets back against the SNI it
  sent.
* The generated client configurations contain the server address, UUID and Reality
  public key — treat `--show-user` output as a secret.
* `--enable-tgbot` gives the bot container Docker socket access. If you do not need
  remote user management, leave it off.
* Backups are uploaded to a public paste service by default. Use
  `--backup-password` and/or point `BACKUP_UPLOAD_URL` at your own endpoint.
* Only run the installer as root on a machine you control; it installs packages,
  writes to `/opt` and tunes kernel parameters.

---

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `Port 80 must be free ...` | You selected `letsencrypt` while another service owns port 80 |
| Container restarts in a loop | `docker logs $(docker compose -p vrbox ps -q engine)` |
| Client cannot connect | The main port is reachable (firewall/security group), and the SNI domain matches |
| `WARP account creation has been failed!` | Outbound access to `api.cloudflareclient.com` |
| `BBR was requested but is not active` | The running kernel has no BBR (needs 4.9+) or is a container that cannot load its host's modules; `--enable-bbr false` silences it |
| `these kernel settings ... were skipped` | The listed keys do not exist on this kernel; the rest were applied and BBR is unaffected |
| `the SNI (...) differs from the camouflage site (...)` | You passed both `--domain` and `--camouflage`; point them at the same site unless you have a reason not to |
| The site shows the placeholder page | Put your files into `/opt/vrbox/config/website` — `index.html` is only created when nothing is there |
| The browser warns about the certificate on `https://<ip>` | The `443` site uses a self-signed certificate (CN is `--server`); replace it as described in [Website and camouflage](#website-and-camouflage) to remove the warning |
| The camouflage site is unreachable from the server | `--camouflage` must be a real site the machine can reach; nothing is served locally for it |
| Telegram bot silent | Token/admins correct, and `/opt/vrbox/tgbot/tgbot.py` exists |
| `xray` exits immediately | The official image drops privileges; certificate files must be readable (the installer chmods them to `644`) |

---

## Credits and license

Based on [reality-ezpz](https://github.com/aleskxyz/reality-ezpz) by
[aleskxyz](https://github.com/aleskxyz), Apache License 2.0. This fork keeps the
same license; see [LICENSE](LICENSE).

Upstream projects used at runtime:
[XTLS/Xray-core](https://github.com/XTLS/Xray-core),
[SagerNet/sing-box](https://github.com/SagerNet/sing-box),
[SagerNet/sing-geosite](https://github.com/SagerNet/sing-geosite),
[haproxy](https://www.haproxy.org/), [nginx](https://nginx.org/),
[certbot](https://github.com/certbot/certbot).
