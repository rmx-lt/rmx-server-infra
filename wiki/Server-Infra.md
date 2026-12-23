# Server-Infra (rmx-server-infra): access and hardening

| | |
|---|---|
| Server | RMX-SERVER / VPS-1, `45.81.252.43`, hostname `vps3124` |
| OS | Ubuntu 24.04.5 LTS, kernel `6.8.0-147-generic` (after reboot) |
| Memory | ~1 GB RAM + 2 GB swapfile `/swapfile` (`vm.swappiness=10`) |
| Host key | ED25519 `SHA256:OHYSCh1xGk1SAUt6brhpWSneyloXz8wfp35j+VipXqI` |
| Admin user | `rmx` (sudo, no password; in group `docker`) |
| Admin PC | Windows 11, PowerShell, OpenSSH client |
| Setup date | 2026-10-14 (times in UTC) |
| Domain | `rmx.lt` (`@` A → this IP; `app`, `mqtt`, `www` CNAME → `rmx.lt.`; `direct` NS → `rmx.lt.`, see [Mower names and certificates](#mower-names-and-certificates-directrmxlt)) |
| Public ports | 22 (SSH), 80 + 443 (Caddy), 8883 (MQTT over TLS, password logins), 8884 (MQTT over TLS, device certificates), 53 TCP + UDP (DNS for `direct.rmx.lt`). See [§10](#10-docker--services) |

**This page** describes the current state; history lives in git and the PRs of [rmx-server-infra](https://github.com/rmx-lt/rmx-server-infra). The [rmx-server-infra repo](https://github.com/rmx-lt/rmx-server-infra) holds the config and code. [`config/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/config) holds copies of the server's config files, pulled with the commands in [§9](#9-updating-this-repo). [`services/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/services) holds the Docker Compose stack, run from the server clone (see [§10](#10-docker--services)).

> No secrets in this repo: no passwords, private keys or tokens. `.gitignore` blocks common key files.

**Setup as code:** [`ansible/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/ansible) rebuilds this whole server from an empty Ubuntu 24.04 VPS with one command, and re-applies it safely later (see [§11](#11-setup-as-code-ansible)). The sections below remain the record of what the server is and how it got here.

---

## 1. How to connect

From the Windows PC:

```powershell
ssh rmx-vps          # logs in as rmx with the key
sudo -i              # become root (no password)
```

Other ways in:

| Way in | Who | Requirements |
|---|---|---|
| `ssh rmx-vps` | `rmx` | Private key `~/.ssh/rmx-vps_ed25519` + its passphrase (or key loaded in ssh-agent) |
| Provider dashboard → **Terminal** tab | `root` | Root password; works **only** because sshd allows root+password from `45.81.252.94` |
| Anything else (e.g. `ssh root@45.81.252.43`) | — | **Refused** (`Permission denied (publickey)`) |

> ⚠️ Back up `%USERPROFILE%\.ssh\rmx-vps_ed25519` and remember the passphrase. If both the key and the dashboard terminal are lost, only the provider's console / rescue system can get you back in.

---

## 2. Local (Windows PC) setup

| Item | Value |
|---|---|
| `%USERPROFILE%\.ssh\` | Created (did not exist before) |
| Private key | `%USERPROFILE%\.ssh\rmx-vps_ed25519` (ed25519, passphrase-protected) |
| Public key | `%USERPROFILE%\.ssh\rmx-vps_ed25519.pub` — `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIELxb1opNw3MfIQJzUkGWRN68rBZSQbQrYgbbyFl45PY rmx-vps` |
| Key fingerprint | `SHA256:buE5PPY/pKGsMMYHrQLaRnG598ltv5jkqxvSpYVDZn4` |
| ssh-agent service | Changed from *Disabled/Stopped* → **Automatic/Running**; key added with `ssh-add` |
| `known_hosts` | Server host key added on first connect |

`%USERPROFILE%\.ssh\config` (new file):

```
Host rmx-vps
    HostName 45.81.252.43
    User rmx
    IdentityFile ~/.ssh/rmx-vps_ed25519
    IdentitiesOnly yes
```

---

## 5. Current SSH configuration

**`/etc/ssh/sshd_config.d/00-hardening.conf`** (new; read first, so it wins):

```
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
```

**`/etc/ssh/sshd_config`** (edited to match, so the file isn't misleading):

```
PermitRootLogin no                    # line 42
PubkeyAuthentication yes              # line 47
PasswordAuthentication no             # line 66
KbdInteractiveAuthentication no       # line 71

# appended at end of file:
# Provider dashboard web terminal (SSH bridge) - root password from this IP only
Match Address 45.81.252.94
    PermitRootLogin yes
    PasswordAuthentication yes
    KbdInteractiveAuthentication yes
```

> The `Match` block must stay at the **end** of the main file. Don't put it in `sshd_config.d/`: the drop-ins are included at the top of the main file, so a `Match` there would also apply to every setting after it.

Effective result (`sshd -T -C user=root,addr=…`):

| From | Root login | Password | Key |
|---|---|---|---|
| `45.81.252.94` (dashboard) | yes | yes | yes (but root has no keys) |
| anywhere else | **no** | **no** | yes (`rmx` only) |

Ansible deletes the hand-built copies `sshd_config.bak-pubkey-off`, `sshd_config.bak-pre-hardening` and `sshd_config.bak-pre-dashboard`. They are not on the server. The files in git are the current configuration.

---

## 6. Firewall & fail2ban

**ufw** — active, starts at boot:

```
Default: deny (incoming), allow (outgoing), disabled (routed)
22/tcp (OpenSSH)        ALLOW IN    Anywhere
22/tcp (OpenSSH (v6))   ALLOW IN    Anywhere (v6)
```

```
80/tcp                  ALLOW IN    Anywhere        # HTTP (Caddy, ACME)
443/tcp                 ALLOW IN    Anywhere        # HTTPS (Caddy)
8883/tcp                ALLOW IN    Anywhere        # MQTT over TLS (Mosquitto)
8884/tcp                ALLOW IN    Anywhere        # MQTT over TLS, device certificates (Mosquitto)
53/tcp                  ALLOW IN    Anywhere        # DNS, zone direct.rmx.lt (CoreDNS)
53/udp                  ALLOW IN    Anywhere        # DNS, zone direct.rmx.lt (CoreDNS)
(+ the same six for v6)
```

Opening another port: add it to `public_ports` in `ansible/group_vars/all/vars.yml` (`proto: udp` for UDP). The playbook removes every rule that is not in that list.

> ⚠️ **ufw does not protect Docker ports.** A port published by a container is reachable from the internet even without a ufw rule. See [§10](#10-docker--services).

**fail2ban** — enabled, `sshd` jail on, backend `systemd`, action `nftables`.

- `/etc/fail2ban/jail.d/defaults-debian.conf` — package default (enables `[sshd]`)
- `/etc/fail2ban/jail.d/ignore-dashboard.local` (new):
  ```
  [DEFAULT]
  ignoreip = 127.0.0.1/8 ::1 45.81.252.94
  ```

Useful commands:

```bash
sudo fail2ban-client status sshd          # bans / failures
sudo fail2ban-client set sshd unbanip IP  # unban an address
sudo ufw status verbose
```

---

## 7. Security audit (2026-10-14)

**Log coverage:** logs only cover **31 Oct – 3 Nov 2025** (hostname `ubuntu-2404`) and **14 Oct 2026 from 17:25** (hostname `vps3124`). There are **no journal entries or boots in between**. The root password was set and the hostname changed right after today's boot. This looks like a provider (re)deploy from a late-2025 image, not a year of continuous uptime. Deleted logs can't be ruled out, but nothing else points to that.

**Successful logins**

| IP | When | What | Assessment |
|---|---|---|---|
| *admin PC* (home IP omitted) | 2026-10-14 | root (password, then key), rmx (key) | Admin PC — expected |
| `213.159.55.52` | 2025-11-03 09:31 & 11:44 | root (password), ~1 min each; also 5 failed attempts | **Unverified** — probably the provider building the image. Confirm with the provider if you don't recognise it |

**Failed attempts** (all on 2026-10-14, about 2.5 hours of uptime): 37 PAM authentication failures, 35 `btmp` entries, ~10 source IPs. Top: `94.232.225.98` (9), `45.148.10.141` (9). Typical internet scanning. fail2ban banned `45.148.10.141` and `193.47.62.69` right after install.

**Persistence checks — nothing found:**
- UID 0 accounts: only `root`. Login shells: only `root`, `rmx`.
- `authorized_keys` on the whole disk: only the setup key (now `rmx` only).
- Crontabs: none for users; `/etc/cron.d` contains only `e2scrub_all`, `sysstat`.
- No custom systemd units; `/tmp`, `/var/tmp`, `/dev/shm` clean; no unusual processes.
- Public listeners: only sshd on 22.

---

## 8. Undo / maintenance

| Task | How |
|---|---|
| Stop / remove Caddy or Mosquitto | See [§10 Undo](#undo) |
| Check memory / swap | `free -h`, `swapon --show`. If swap is used heavily all the time, the server needs more RAM |
| Remove the swapfile | `sudo swapoff /swapfile`, delete the `/swapfile` line from `/etc/fstab` (backup: `/etc/fstab.bak-pre-swap`), `sudo rm /swapfile /etc/sysctl.d/60-swappiness.conf`, `sudo systemctl daemon-reload` |
| Remove dashboard root access | Delete the `Match Address 45.81.252.94` block at the end of `/etc/ssh/sshd_config`, `sudo sshd -t && sudo systemctl reload ssh`; optionally remove `/etc/fail2ban/jail.d/ignore-dashboard.local` and `sudo systemctl restart fail2ban` |
| Change the root password | `sudo passwd root` (used only by the dashboard terminal) |
| Add another key / PC | Append its `.pub` line to `/home/rmx/.ssh/authorized_keys` |
| Always before restarting ssh | `sudo sshd -t`, and keep a working session open |
| Updates | `sudo apt update && sudo apt upgrade`; reboot if `/var/run/reboot-required` exists |

---

## 9. Updating this repo

After changing something on the server:

1. Update this page in the same PR if the current state changed (current state only, no dated log).
2. Put the backup file and the undo steps in the PR description when they matter.
3. Refresh the config copies (PowerShell, from the repo folder):

   ```powershell
   ssh rmx-vps 'sudo cat /etc/ssh/sshd_config' | Set-Content config\ssh\sshd_config
   ssh rmx-vps 'sudo cat /etc/ssh/sshd_config.d/00-hardening.conf' | Set-Content config\ssh\sshd_config.d\00-hardening.conf
   ssh rmx-vps 'sudo cat /etc/fail2ban/jail.d/ignore-dashboard.local' | Set-Content config\fail2ban\jail.d\ignore-dashboard.local
   ssh rmx-vps 'sudo ufw status verbose' | Set-Content config\ufw\status.txt
   ssh rmx-vps 'cat /etc/docker/daemon.json' | Set-Content config\docker\daemon.json
   ssh rmx-vps 'cat /etc/apt/sources.list.d/docker.sources' | Set-Content config\docker\docker.sources
   ssh rmx-vps 'cat /etc/sysctl.d/60-swappiness.conf' | Set-Content config\sysctl.d\60-swappiness.conf
   ```

4. Commit and push:

   ```powershell
   git add -A
   git commit -m "Short description of the change"
   git push
   ```

5. Update the copy on the server (a read-only clone in `/opt/rmx-vps`, owned by `rmx`):

   ```powershell
   ssh rmx-vps 'git -C /opt/rmx-vps pull --ff-only'
   ```

   From the dashboard terminal (logged in as root), run it as `rmx` so file ownership stays correct:

   ```bash
   sudo -u rmx git -C /opt/rmx-vps pull --ff-only
   ```

The server docs live in this wiki (since 2026-10-31); the old `~/VPS-SETUP.md` symlink to the README is gone.

The server clone is **read-only**: it fetches over HTTPS (`https://github.com/rmx-lt/rmx-server-infra.git`, public, no key) and has no key that can push. Every change goes PC → PR → `production` → deploy. The playbook sets the remote of `/opt/rmx-vps` on every run (`roles/stack/tasks/repo.yml`), so a repo rename means changing that URL too.

---

## 10. Docker & services

### Docker

- Docker Engine **29.9.1** + Compose plugin **v5.6.0**, from Docker's official apt repo (not Ubuntu's `docker.io` package).
  - Repo: `/etc/apt/sources.list.d/docker.sources` (copy in [`config/docker/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/config/docker)), key `/etc/apt/keyrings/docker.asc`, fingerprint `9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88` (matches Docker's docs).
  - Updates arrive with the normal `sudo apt update && sudo apt upgrade`.
- `/etc/docker/daemon.json`: container logs rotate at 10 MB × 3 files, so they can't fill the disk.
- `docker` and `containerd` start at boot. Containers with `restart: unless-stopped` normally come back after a reboot. Because Docker can miss one (seen once with Mosquitto, which exited by itself during shutdown and so counted as stopped by hand), `rmx-stack.service` also runs `docker compose up -d --no-recreate` in `services/` at every boot. It never starts the probe.
- Containers have Compose's default names, `rmx-<service>-1` (`rmx-caddy-1`, `rmx-mosquitto-1`, `rmx-app-1`, `rmx-db-1`). Scripts and commands use the service name through Compose (`cd /opt/rmx-vps/services && docker compose exec caddy …`), not the container name. Always run `docker compose` from `services/`: from a service folder it would start a second project.
- `rmx` is in the `docker` group, so `docker …` works without `sudo`. (That group is effectively root, but `rmx` already has passwordless sudo.)

### ⚠️ Docker bypasses ufw — port policy

Docker writes its own iptables rules for published ports. That traffic goes through the `FORWARD` chain, and ufw's rules (on `INPUT`) never see it. **A published port is open to the whole internet, whatever ufw says.**

Tested on 2026-10-15 with a throwaway `nginx` container while ufw allowed only 22:

| Published as | ufw rule for 8080? | From the internet |
|---|---|---|
| `-p 8080:80` | none | **HTTP 200: reachable** |
| `-p 127.0.0.1:8080:80` | none | timeout: not reachable (only from the server itself) |

**Rules for this server:**

1. **Databases publish no ports.** They sit on the `backend` network, and only the app can reach them.
2. **Private tools** (admin UIs, dashboards, debug ports) bind to localhost: `"127.0.0.1:PORT:PORT"`. Reach them through an SSH tunnel from the PC: `ssh -L PORT:127.0.0.1:PORT rmx-vps`, then open `http://localhost:PORT`.
3. **Public ports are deliberate:** listed in the table below, and each gets a matching ufw rule, so `ufw status` stays an honest list of what's open.

Check what is really listening: `sudo ss -tlnp` and `docker ps --format '{{.Names}} {{.Ports}}'`.

### Layout

```
services/
├── compose.yaml          # project "rmx": includes each service, defines the networks
├── caddy/
│   ├── compose.yaml      # Caddy container
│   ├── Caddyfile         # sites, TLS, redirects
│   ├── site/index.html   # placeholder page for rmx.lt
│   └── data/             # (server only, gitignored) certificates + Caddy state
├── mosquitto/
│   ├── compose.yaml      # Mosquitto container
│   ├── config/
│   │   ├── mosquitto.conf  # listeners, TLS, logins, persistence
│   │   └── acl             # access rules (source; Mosquitto reads an installed copy)
│   ├── cert-sync/        # host script + systemd timer: Caddy's cert -> Mosquitto
│   ├── crl-sync/         # host script + systemd path and timer: CA and revocation list of the app -> Mosquitto
│   ├── tests/mqtt-tests.ps1  # test suite, run from the Windows PC
│   └── data/             # (server only, gitignored) logins, cert copies, persistence
├── dns/
│   ├── compose.yaml      # CoreDNS container
│   ├── config/Corefile   # the one zone it answers
│   ├── cert/             # host script + systemd timer: zone file, certificates of the mowers
│   ├── .env              # (server only, gitignored) written by Ansible: address, mowers, ACME server. No secrets
│   └── data/             # (server only, gitignored) zone file, ACME account, certificates and keys
└── app/                  # rmx-server-app, always on
    ├── compose.yaml      # db (TimescaleDB) + app (GHCR image)
    ├── .env.example      # template for .env (server only: passwords, NTRIP settings, APP_TAG the deployed image)
    ├── deploy/           # deploy script, sudoers rule, authorized_keys template
    └── data/             # (server only, gitignored) database files, credentials.txt, device-ca/ (CA of the mowers)
```

- Per-service secrets go in `services/<name>/.env` (gitignored). Commit a `.env.example` with placeholder values next to it.
- Runtime data goes in `services/<name>/data/` (gitignored, owned by root). It lives only on the server, and nothing backs it up.

**Networks** (defined in `services/compose.yaml`):

| Network | Docker name | Members | Notes |
|---|---|---|---|
| `edge` | `rmx_edge` | Caddy, Mosquitto, app | Normal bridge with internet access |
| `dns` | `rmx_dns` | CoreDNS | The public DNS server, alone |
| `backend` | `rmx_backend` | app, db | `internal: true`: no internet access. Created when the first service uses it |

### Public ports

| Port | Service | ufw | Purpose |
|---|---|---|---|
| 22/tcp | sshd (host) | ✅ | SSH |
| 80/tcp | Caddy | ✅ | Let's Encrypt HTTP-01 challenge, redirect to HTTPS |
| 443/tcp | Caddy | ✅ | HTTPS (HTTP/1.1 + HTTP/2). HTTP/3 is turned off, so 443/udp stays closed |
| 8883/tcp | Mosquitto | ✅ | MQTT over TLS (`mqtt.rmx.lt`), password login |
| 8884/tcp | Mosquitto | ✅ | MQTT over TLS (`mqtt.rmx.lt`), device client certificate |
| 53/tcp, 53/udp | CoreDNS | ✅ | DNS for the zone `direct.rmx.lt`, IPv4 only. Every other name gets `REFUSED` |

Not public (reachable only by containers on `rmx_edge`): Mosquitto's plain MQTT **1883** (`mosquitto:1883`, the app); the app's **8080** (only via Caddy at `https://app.rmx.lt/`). The database's 5432 is on `rmx_backend` only.

### Caddy

- Image `caddy:2.11` (2.11.7 when installed); container `rmx-caddy-1`.
- Sites:
  - `https://rmx.lt`: static placeholder page from `site/`
  - `https://app.rmx.lt`: rmx-server-app, proxied to `app:8080` with no path rewrite (see [App](#app-rmx-server-app))
  - `https://www.rmx.lt/…` → **301** to `https://rmx.lt/…`
  - `https://mqtt.rmx.lt`: a one-line text. The block exists so that Caddy obtains and renews the certificate Mosquitto uses (see [Mosquitto](#mosquitto-mqtt)). No MQTT goes through Caddy
  - every `http://…` → **308** to `https://…`
- Certificates: Let's Encrypt (issuers `YE1`/`YE2`), one per name, obtained automatically on first start (2026-10-15, valid until 2027-01-13). Caddy renews them about 30 days before they expire. No ACME email is set (Let's Encrypt no longer sends expiry emails, and an email would end up in this public repo).
- State: `services/caddy/data/data` → `/data` (certs, ACME account key) and `services/caddy/data/config` → `/config`. If these are deleted, Caddy just requests new certificates. Let's Encrypt allows 5 duplicate certificates per week, so don't delete them in a loop.

### Firmware images (OTA)

The app keeps the signed firmware images of the autopilot in its database and sends them to the mowers over MQTT ([Server-App → Firmware versions](Server-App#firmware-versions)). A person uploads a version on the update page of the app. There is no firmware folder on the server and no HTTPS download. The gateway board gets no updates from the server: it is flashed over USB ([Mower-Protocol](Mower-Protocol) §6).

- Key: `FIRMWARE_KEY_SHA256` in `app/compose.yaml` is the SHA-256 of the public key that signs the firmware, 64 hex characters. It is not a secret. It is empty until [autopilot issue 98](https://github.com/rmx-lt/rmx-mower-autopilot/issues/98) makes the key. While it is empty, the app runs, but it refuses every upload with `409`.
- To set or change the key, edit that line in a PR and deploy. The deploy recreates `app`. A value that is not 64 hex characters stops the app at its start.
- Trust: the private key is never on the server. The app and the mower both refuse an image with another signature, so a hacked server cannot send its own firmware.
- Backup: the images are in the database dump. The app keeps the newest 10 versions, plus those that are in use. Ten images of the largest size (4 MB) make the dump about 47 MB. Making it takes less than a minute (measured on 2026-12-23). The dump is written to `/var/tmp` on the disk, because `/run` is memory and has only 97 MB.
- `services/app/firmware/` on the server is a leftover with old images of the gateway board. Nothing reads it, and the playbook does not touch it.
- Job paths are in the database too. The playbook deletes a leftover `services/app/jobs/` on the server (issue 109).

### Mosquitto (MQTT)

- Image `eclipse-mosquitto:2.1-alpine` (2.1.2 when installed; there is no plain `2.1` tag); container `rmx-mosquitto-1`; `mem_limit: 64m` (it uses ~3.5 MB).
- Listeners ([`config/mosquitto.conf`](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/mosquitto/config/mosquitto.conf)):
  - **8883**: MQTT over TLS, TLS 1.2 minimum (1.3 preferred), certificate for `mqtt.rmx.lt`. Password logins. Published.
  - **8884**: MQTT over TLS for a device client certificate. Same server certificate as 8883. `require_certificate true`, `cafile` is `data/certs/device-ca.pem`, `crlfile` is `data/certs/device-crl.pem` (see [Device certificates](#device-certificates-ca-and-revocation-list)), `use_identity_as_username true` (the certificate CN is the MQTT username, so `pattern readwrite mower/%u/#` is `mower/<cn>/#`). Published. A password-only login is refused on 8884 (no certificate, TLS handshake fails). Password logins stay on 8883, which ignores client certificates.
  - **1883**: plain MQTT for containers on `rmx_edge` (the app). Not published.
  - All: `allow_anonymous false`, logins from `data/auth/passwd` (not used on 8884), rules from `data/auth/acl`.
  - All: `set_tcp_nodelay true`. The broker sends each message at once. By default, TCP holds a small message back until the one before is confirmed, so driving commands (10 per second) arrive late. Measured on a test connection with a round trip of 200 ms: the median delay fell from 202 ms to 101 ms, and the largest from 264 ms to 101 ms.
- The host script `rmx-device-crl-sync` writes `config/device-listener/8884.conf` when it installed the CA certificate and the revocation list of the app (`mosquitto.conf` ends with `include_dir /mosquitto/config/device-listener`). Mosquitto does not start when its `cafile` is missing, so without these two files there is no listener file, and Mosquitto runs on 8883 and 1883 only. `8884.conf` is generated on the server and gitignored.
- Settings are global (no `per_listener_settings`): the same `allow_anonymous false`, `password_file` and `acl_file` apply to 8883 and 8884. On 8884 `use_identity_as_username` makes the certificate CN the username, so a CN is checked against the ACL like a login name and no password is used (tested: a valid certificate plus a password still acts as the CN). **A CN of `app` would get that login's ACL: never sign that name or `status`.**
- Applying changes: a new CA certificate, or a new or removed `8884.conf`, needs a restart of Mosquitto (one short disconnect for all clients). Tested with 2.1.2: a reload keeps the old `cafile` and does not open a new port. A new revocation list is a SIGHUP (no disconnects). The script does both. The port mapping `8884:8884` in `services/mosquitto/compose.yaml` is always there.
- The server stores no private key of a mower.
- On 8883, `use_username_as_clientid true`: the client ID is always the username. A second login as `mower-test` replaces the first (the broker logs "session taken over"), so one device can't kick another off by copying its client ID.
- **No MQTT for browsers** (the production design, since 2026-10-20): browsers talk only to the app (HTTPS and its WebSocket, with a session); devices use 8884 (certificate), tools and tests 8883 (password), and the app uses 1883. The WebSocket listener 9001, Caddy's `wss://mqtt.rmx.lt/mqtt` route and the old browser login were removed. That also closed the client-ID takeover over WebSockets (`use_username_as_clientid` was off on 9001) and means Mosquitto sees every device's real IP.
- Persistence on (`data/store/mosquitto.db`, saved every 5 min and on shutdown): retained messages and persistent sessions survive restarts.
- Logs go to stdout: `docker compose logs -f mosquitto`. They contain client IP addresses, so don't paste them into this repo.

**Logins and topics**

| Login | Can use | Purpose |
|---|---|---|
| `app` | `mower/#` (read + write) | rmx-server-app (the server) |
| `mower-01` (certificate CN, 8884) | `mower/mower-01/#`, read `mower/status/server` | First mower: the autopilot ([rmx-mower-autopilot](https://github.com/rmx-lt/rmx-mower-autopilot)). No password. It has no certificate yet ([autopilot issue 16](https://github.com/rmx-lt/rmx-mower-autopilot/issues/16)). The old certificate of the gateway board is refused, because the broker does not trust the CA that signed it |
| `mower-test` | `mower/mower-test/#`, the shared reads | Password login of the ACL tests (`services/mosquitto/tests/mqtt-tests.ps1`) |

The rules in [`config/acl`](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/mosquitto/config/acl): `app` has an explicit `user` entry for `mower/#`. Every login also gets `mower/<its username>/#` (`pattern readwrite mower/%u/#`) and may read the shared server topic `mower/status/server` (retained online/offline); `status` is therefore not usable as a mower name. The old `probe-app` login and the `mower/events/#` read rule are gone (the events topics no longer exist). The topics are listed in [Mower-Protocol](Mower-Protocol) §3. A new mower needs a certificate only ([Device-CA](https://github.com/rmx-lt/blade-of-grass/blob/development/wiki/Device-CA.md)), no login and no ACL change. The password logins are exactly the keys of `vault_mosquitto_users`; the playbook deletes any other login from `passwd`.

How Mosquitto enforces it: a mower may **subscribe** to another mower's topic (the SUBSCRIBE is accepted), but no message from there is ever delivered to it. A **publish** to another mower's topic is dropped; with MQTT 5 and QoS 1 the client is told `Not authorized`.

Server-only files in `services/mosquitto/data/` (gitignored). The encrypted deploy backup includes this directory, including `store/` and `credentials.txt` ([Server-Infra-Ansible](Server-Infra-Ansible)):

| Path | Owner / mode | Contents |
|---|---|---|
| `auth/passwd` | 1883, `0600` | Logins (salted password hashes) |
| `auth/acl` | 1883, `0600` | Installed copy of `config/acl` |
| `certs/fullchain.pem`, `certs/privkey.pem` | 1883, `0644` / `0600` | Copy of Caddy's certificate (see below) |
| `certs/device-ca.pem`, `certs/device-crl.pem` | 1883, `0644` | The CA certificate and the revocation list for 8884, copied from the app by `rmx-device-crl-sync` |
| `store/` | 1883, `0700` | Persistence |
| `credentials.txt` | root, `0600` | The **plain-text passwords**, one `user password` per line |

Read the passwords (on the server): `sudo cat /opt/rmx-vps/services/mosquitto/data/credentials.txt`

**Add a mower** (example `mower-02`, on the server):

```bash
cd /opt/rmx-vps/services
P=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 32)
docker compose exec -u mosquitto mosquitto mosquitto_passwd -b /mosquitto/auth/passwd mower-02 "$P"
echo "mower-02 $P" | sudo tee -a mosquitto/data/credentials.txt >/dev/null; unset P
docker compose kill -s HUP mosquitto      # reload logins, no disconnects
```

The mower then connects to `mqtt.rmx.lt:8883` with TLS, username `mower-02` and that password, and uses `mower/mower-02/…`.

- New password for a login: the same commands (it replaces the old one); delete the old line in `credentials.txt`.
- Remove a login: `docker compose exec -u mosquitto mosquitto mosquitto_passwd -D /mosquitto/auth/passwd mower-02`, then the HUP, then delete its line in `credentials.txt`. A client that is already connected stays connected until it reconnects (or `docker compose restart mosquitto`).
- A changed `config/acl`, and a new or reset login, makes the playbook send `docker compose kill -s HUP mosquitto` after the container is up. The ACL task installs `config/acl` to `data/auth/acl` (owner 1883, mode `0600`) and notifies that reload. SIGHUP reloads logins, the ACL and the certificate, and it does not disconnect clients. The play fails if the broker is running but its log has no `Reloading config.` line. The reload still runs when a later task fails. A stopped broker reads the files the next time it starts.
- A changed `config/mosquitto.conf` makes the playbook restart the broker (one short disconnect for all clients). A checksum stamp at `data/.mosquitto.conf.sha1` shows the change. A reload is not enough: Mosquitto 2.1.2 skips some options on a reload, for example `set_tcp_nodelay`, although its manual says that it loads them.
- By hand, after `git pull`: `sudo install -o 1883 -g 1883 -m 0600 mosquitto/config/acl mosquitto/data/auth/acl && docker compose kill -s HUP mosquitto`. Mosquitto reads a copy of the ACL because it warns about ACL files that are world-readable or not owned by its user, and future versions will refuse them.
- `services/mosquitto/config/` is mounted as a directory (`./config:/mosquitto/config:ro`), so a replaced `mosquitto.conf` is the file the process opens on SIGHUP. The Caddyfile is still a single-file mount: git replaces the file, the container keeps reading the old one, and `caddy reload` reloads that old one too. The playbook compares the container's Caddyfile with the repo's after starting Caddy; when they differ it validates the new file in a throwaway container (`docker compose run --rm --no-deps caddy caddy validate …`) and runs `docker compose restart caddy`. By hand: `docker compose restart caddy`.

**How the certificate gets to Mosquitto (and survives renewals)**

1. Caddy has an `mqtt.rmx.lt` site block, so it obtains the Let's Encrypt certificate and renews it automatically, about 30 days before it expires (so roughly every 60 days). It stores it root-only in `caddy/data/data/caddy/certificates/…/mqtt.rmx.lt/`.
2. Mosquitto runs as uid 1883 and can't read that folder. The host script `/usr/local/sbin/rmx-mqtt-cert-sync` (source: [`cert-sync/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/services/mosquitto/cert-sync)) checks that the cert and key belong together and compares them with Mosquitto's copy. Only if they changed does it copy them to `mosquitto/data/certs/` (owner 1883, key `0600`, written atomically) and send **SIGHUP** to Mosquitto. On SIGHUP Mosquitto reloads the certificate without dropping connected clients (tested on 2026-10-15 by swapping in a self-signed cert and back).
3. `rmx-mqtt-cert-sync.timer` runs the script twice a day (03:30 and 15:30 UTC, up to 30 min later), and 5 minutes after boot. It catches up after downtime.

Why this way: no second ACME client (certbot) competing with Caddy for port 80, and Caddy's data stays root-only. Mosquitto gets a copy of only the one key it needs.

```bash
systemctl list-timers rmx-mqtt-cert-sync.timer    # next run
sudo systemctl start rmx-mqtt-cert-sync.service    # run it now
sudo journalctl -u rmx-mqtt-cert-sync.service      # what it did
```

If the script in the repo changes, reinstall it (the units likewise go to `/etc/systemd/system/`, followed by `sudo systemctl daemon-reload`):
`sudo install -m 0755 /opt/rmx-vps/services/mosquitto/cert-sync/rmx-mqtt-cert-sync.sh /usr/local/sbin/rmx-mqtt-cert-sync`

**Test from the Windows PC**

The [Mosquitto clients for Windows](https://mosquitto.org/download/) (`mosquitto_pub`, `mosquitto_sub`) are installed in `C:\Program Files\mosquitto`. Two Windows quirks:

- `--tls-use-os-certs` doesn't work on Windows (it fails with "protocol error"). Export Windows' trusted root CAs to a PEM file and pass it with `--cafile` (the test script does this).
- `mosquitto_sub -W` (timeout) doesn't stop the program on Windows. Use Ctrl+C.

The test suite checks the TLS chain, that TLS 1.1 is refused, that the own topics work, that the other mower's topics are blocked, that anonymous and wrong-password logins are refused, the client ID takeover, and that 1883 is closed. Run it from the repo folder:

```powershell
powershell -ExecutionPolicy Bypass -File services\mosquitto\tests\mqtt-tests.ps1
```

All 12 tests passed on 2026-10-15, and again on 2026-10-18 after the WebSocket listener was added (in both Windows PowerShell 5.1 and PowerShell 7).

### Device certificates: CA and revocation list

The app makes its own CA and signs the mower certificates with it ([Device-CA](Device-CA)). The broker trusts only this CA on port 8884. This section is the contract between the app and the server.

The app gets one folder. `DEVICE_CA_DIR` is `/device-ca` in the app and `services/app/data/device-ca/` on the server. The app can read and write there. The owner is uid 65532, and the mode is `0700`. If `DEVICE_CA_DIR` is not set, the app does not sign.

**Files in `DEVICE_CA_DIR`.** The app creates all of them at its start. The playbook makes only the empty folder and never changes what is inside.

| File | Mode | Contents |
|---|---|---|
| `issuing.key.pem` | `0600` | The key of the CA, ECDSA P-256. It never leaves the server, except in the encrypted backup |
| `issuing.pem` | `0644` | The CA certificate, signed with its own key. PEM, one certificate |
| `crl.pem` | `0644` | The revocation list |

No other user on the server can read the folder. Mosquitto does not see it.

**Format of `issuing.pem`:** `CN=RMX Server Issuing CA`, `CA:TRUE`, `pathlen:0`, key usage `keyCertSign` and `cRLSign`, with a `subjectKeyIdentifier`, valid for 20 years.

**Format of `crl.pem`:**

- One X.509 CRL version 2 in PEM (`BEGIN X509 CRL`), at most 1 MB, signed with `issuing.key.pem` (ECDSA with SHA-256).
- It has the extensions `authorityKeyIdentifier` (equal to the `subjectKeyIdentifier` of `issuing.pem`) and `cRLNumber` (one higher in each list).
- It is a full list: each revoked certificate of this CA that is not expired. An empty list is valid.
- `thisUpdate` is not in the future. `nextUpdate` is 90 days later. The app writes a new list on each revocation, and also when fewer than 60 days are left. After `nextUpdate` the broker refuses every mower certificate.

**Rules for writing:**

1. Write a new file in the same folder, then rename it. A reader then never sees half a file.
2. Write `issuing.pem` first and `crl.pem` last. The server looks at both files when `crl.pem` changes.
3. Write the first `crl.pem`, an empty list, at the start. Without a list, port 8884 stays closed.

**How the files reach Mosquitto.** The app has no access to Docker or to the broker.

1. `rmx-device-crl-sync.path` on the host sees the new `crl.pem` and starts `/usr/local/sbin/rmx-device-crl-sync` (source: [`crl-sync/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/services/mosquitto/crl-sync)).
2. The script makes sure that `issuing.pem` is a self-signed CA certificate, that it signed the list, and that both are in date. If not, or if a file is gone, the installed files stay and the service fails with the reason in its log.
3. It copies both files to `mosquitto/data/certs/` as `device-ca.pem` and `device-crl.pem`, and writes the listener file for port 8884.
4. If only the list is new, it sends SIGHUP to Mosquitto, which disconnects nobody. If the certificate or the listener is new, it restarts Mosquitto.

This takes a few seconds. `rmx-device-crl-sync.timer` runs the same script every 5 minutes, for a change that the path unit missed and for a reload or restart that failed. The playbook runs it too. On an empty server, the broker starts without port 8884, and the port opens when the app made its files.

> ⚠️ A revocation stops the next login. A mower that is connected stays connected until its connection ends.

**Make sure that the broker uses the files of the app.** Do this after a new CA key, for example after a [stolen key](Device-CA#7-the-key-of-the-server-is-lost-or-stolen):

```bash
sudo rmx-device-crl-sync && echo OK              # install and load the files now. Without OK, read the error
cd /opt/rmx-vps/services
sudo cmp app/data/device-ca/issuing.pem mosquitto/data/certs/device-ca.pem && echo same    # the CA certificate of the app is installed
sudo openssl x509 -in mosquitto/data/certs/device-ca.pem -noout -startdate -fingerprint -sha256    # the start date is the time of the new key
sudo openssl crl -in mosquitto/data/certs/device-crl.pem -noout -text                      # the list
docker inspect -f '{{.State.StartedAt}}' "$(docker compose ps -q mosquitto)"               # later than the time of device-ca.pem below
sudo stat -c '%z %n' mosquitto/data/certs/device-ca.pem
sudo journalctl -u rmx-device-crl-sync           # what the script did, or why it refused a file
```

The broker reads the CA certificate only when it starts. If it started before the file changed, run `docker compose restart mosquitto`. The restart also ends each connection that used a certificate of the old key.

**Backup.** The encrypted backup before each deploy includes the folder. `rmx-ci restore` replaces the whole folder and restarts the app. Revocations after the backup are then lost: revoke these certificates again.

### Mower names and certificates (direct.rmx.lt)

The app controls a mower over the mower's own Wi-Fi, through the encrypted link `wss://<mower>.direct.rmx.lt/link` ([Mower-Protocol](Mower-Protocol) §17). The server keeps the public name and its certificate. The list of mowers is `direct_mowers` in `ansible/group_vars/all/vars.yml`. To add a mower, add its name there and deploy.

**DNS server.** The container `dns` (`coredns/coredns`, `mem_limit 64m`) answers the zone `direct.rmx.lt` and nothing else. Every mower has the address `192.168.4.1`. Other names get `REFUSED`, there is no recursion and no zone transfer, and answers are small, so the server is not useful for attacks on others. The port is bound to the server's public IPv4 address, because `systemd-resolved` holds port 53 on `127.0.0.53`. The zone has a CAA record: only Let's Encrypt can issue certificates for these names. `rmx.lt` itself has no CAA record.

> ⚠️ **The panel of the DNS host shows this record the wrong way round.** The zone is delegated with `direct.rmx.lt NS rmx.lt`. The panel swaps name and value of an `NS` record: the row shows name `rmx.lt.` and value `direct`. The name servers publish it correctly. Do not correct the row.

**Certificates.** The host script `/usr/local/sbin/rmx-direct-cert` (source: [`dns/cert/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/services/dns/cert)) does all the work:

1. It writes the zone file from the list of mowers.
2. It runs [lego](https://go-acme.github.io/lego/) in a container that ends after the run. lego gets an ECDSA P-256 certificate from Let's Encrypt with the DNS-01 challenge, because Let's Encrypt cannot reach a mower. `acme-hook.sh` puts the TXT record into the zone file, and CoreDNS reads the file again within 2 seconds.
3. lego renews when one third of the lifetime is left, or earlier if Let's Encrypt asks for it. Every renewal makes a new key.
4. The script makes sure that certificate and key fit, then replaces both files in `dns/data/certs/<mower>/`: `fullchain.pem` and `privkey.pem`, mode `0400`, owner uid 65532 (the app). Only the app container mounts that folder. CoreDNS runs as uid 65533, because the uid of its image is also 65532.

`rmx-direct-cert.timer` runs the script twice a day (04:50 and 16:50 UTC, up to 30 min later), and the playbook runs it too. If Let's Encrypt does not answer, the installed certificate stays, and the playbook shows the error and carries on. The smoke test of the playbook fails if a name does not resolve, or if a certificate is not valid for 14 more days.

```bash
sudo rmx-direct-cert                  # get or renew what is due
sudo rmx-direct-cert --renew-force    # renew every certificate now (Let's Encrypt allows 5 a week for one name)
sudo rmx-direct-cert --staging        # try the whole way with the staging server, install nothing
sudo journalctl -u rmx-direct-cert    # what the timer did
sudo openssl x509 -in /opt/rmx-vps/services/dns/data/certs/mower-01/fullchain.pem -noout -dates
```

From the PC: `nslookup mower-01.direct.rmx.lt 1.1.1.1` gives `192.168.4.1`.

The ACME account and lego's copies of the keys are in `dns/data/lego/` (root, `0700`). The keys are in the backup before each deploy, which is encrypted. `rmx-ci restore` does not put them back: a rebuilt server gets new certificates by itself.

### Everyday commands (on the server)

```bash
cd /opt/rmx-vps/services
docker compose ps                         # what is running
docker compose logs -f caddy              # follow Caddy logs (Ctrl+C to stop)
docker compose logs -f mosquitto          # follow Mosquitto logs (connections, errors)
docker compose kill -s HUP mosquitto      # reload Mosquitto logins/ACL/cert, no disconnects
docker compose up -d                      # start / apply compose changes
docker compose restart caddy              # apply Caddyfile / site changes
docker compose pull && docker compose up -d   # update images (the app's tag is pinned by its deploy script, see App)
```

> ⚠️ `docker compose stop` / `down` with no service names stops **everything** (Caddy and Mosquitto too). Never stop `app` and `db` unless the owner asks; to do it, name the services (below).

Deploy a change made on the PC: commit + push, then `ssh rmx-vps 'git -C /opt/rmx-vps pull --ff-only'`, then run the matching command above. A changed `compose.yaml` needs `up -d`. A changed `Caddyfile` needs `restart caddy`: git replaces the file, and the container keeps seeing the old one until it restarts.

Check the certificates from the PC: `curl.exe -vI https://rmx.lt` (Windows curl verifies the chain and fails loudly if it's bad).

### App (rmx-server-app)

[rmx-server-app](https://github.com/rmx-lt/rmx-server-app) is the server of the mower system: a Go server plus a React page, with its own login, REST and WebSocket, MQTT to the broker, and TimescaleDB. It replaced the learning "probe" app on 2026-11 ([issue 85](https://github.com/rmx-lt/rmx-server-infra/issues/85)). Its [Deployment](Server-App#deployment) section is the contract this setup follows.

**Containers** ([`services/app/compose.yaml`](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/app/compose.yaml)), always on (no Compose profile): a plain `docker compose up -d` starts them with Caddy and Mosquitto.

| Container | Image | Networks | Memory | Notes |
|---|---|---|---|---|
| `db` | `timescale/timescaledb:2.30.2-pg17` | `rmx_backend` | `mem_limit 256m` (~60 MB used) | No ports. User and database `app`. Tuned small: `shared_buffers=32MB`, `work_mem=2MB`, `max_connections=20`, no parallel workers, `timescaledb.max_background_workers=3`, `timescaledb.telemetry_level=off`. Data in `app/data/db/` |
| `app` | `ghcr.io/rmx-lt/rmx-server-app:${APP_TAG}` | `rmx_edge` + `rmx_backend` | `mem_limit 64m` | No ports; Caddy proxies to `app:8080`. Health check every 5 s (`/app/rmx-server healthcheck`, i.e. `GET /health`). A static Go binary on `distroless/static`, `GOMEMLIMIT=40MiB` inside the 64 MB limit. Environment: `DATABASE_URL`, `MQTT_HOST=mosquitto`, `MQTT_PORT=1883`, `MQTT_USERNAME=app`, `MQTT_PASSWORD`, `ALLOWED_ORIGINS=https://app.rmx.lt`, `LOG_LEVEL=info`, `FIRMWARE_KEY_SHA256` (empty for now, see [Firmware images](#firmware-images-ota)), `DIRECT_CERT_DIR=/direct-certs` (the [certificates of the mowers](#mower-names-and-certificates-directrmxlt), read-only), `DEVICE_CA_DIR=/device-ca` (the [CA of the mowers](#device-certificates-ca-and-revocation-list)), and `NTRIP_HOST`, `NTRIP_PORT`, `NTRIP_MOUNTPOINT`, `NTRIP_USER`, `NTRIP_PASSWORD` (from `app/.env`, empty = no caster; see [NTRIP settings](#ntrip-settings)). `BIND_ADDR` and `STATIC_DIR` are set in the image; `MQTT_CLIENT_ID`, `MQTT_TOPIC_PREFIX` and `DB_MAX_CONNECTIONS` use the app's defaults |

> **The app and its database are always on.** Do not stop `app` or `db` unless the owner asks.

**Where the values come from** (all server only, gitignored). Compose reads `app/.env` automatically for the included `app/compose.yaml`, because it sits next to it. If it is missing, only `app` and `db` fail, and the rest of the stack keeps working. That's also why the compose files use no `${VAR:?}` checks.

| File | Owner / mode | Contents |
|---|---|---|
| `app/.env` | rmx, `0600` | `APP_DB_PASSWORD`, `APP_MQTT_PASSWORD`, the `NTRIP_*` settings (see [NTRIP settings](#ntrip-settings)) and `APP_TAG`, the deployed image (`production` on a fresh server, then `sha-…`; template: [`.env.example`](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/app/.env.example)). **Only the deploy script changes `APP_TAG`**: a deploy is just "rewrite that line + recreate app". rmx owns the file because `docker compose` (run as rmx) must read it |
| `app/data/credentials.txt` | root, `0600` | Plain-text copies: the app logins, DB password |
| `app/data/device-ca/` | uid 65532, `0700` | The app's [CA for the mowers: key, certificate and revocation list](#device-certificates-ca-and-revocation-list) |
| `mosquitto/data/credentials.txt` | root, `0600` | Also holds `app` |

### NTRIP settings

The correction caster the app tells the mowers to use (wiki [Server-App](Server-App), Corrections). The five variables `NTRIP_HOST`, `NTRIP_PORT`, `NTRIP_MOUNTPOINT`, `NTRIP_USER` and `NTRIP_PASSWORD` live **only in `services/app/.env` on the server**, not in the vault and not in the repo. A person fills them in by hand; later they move to the app's database ([rmx-server-app issue 98](https://github.com/rmx-lt/rmx-server-app/issues/98)). The app wants all of host, mountpoint, user and password, or none; an empty `NTRIP_PORT` means 2101. With all of them empty the app starts and sends no caster.

The play creates `app/.env` once with the five keys empty and never touches them afterwards (it only rewrites the two password lines). A server whose `app/.env` already exists does not get the keys by itself: add the five lines by hand, then recreate the app so it reads them:

```bash
sudoedit /opt/rmx-vps/services/app/.env      # add NTRIP_HOST=…, NTRIP_PORT=, NTRIP_MOUNTPOINT=…, NTRIP_USER=…, NTRIP_PASSWORD=…
cd /opt/rmx-vps/services && docker compose up -d app
```

Compose passes the keys with empty defaults (`${NTRIP_HOST:-}`), so a missing line is the same as an empty one. `app/.env` is part of the pre-deploy backup and comes back with `rmx-ci restore`.

Vault variables: `vault_app_db_password` (letters and digits only: it goes into a URL), `vault_app_users` (login → password, the app's own web logins) and the MQTT password `vault_mosquitto_users['app']`.

**Routes**

| URL | Goes to | Login |
|---|---|---|
| `https://app.rmx.lt/` | app: the page with its login form (public), `/api/…`, `/ws` | The app's own login (session cookie) |
| `https://app.rmx.lt/health` | app health JSON (200 / 503) | None (only up/down and the version) |
| `mqtts://mqtt.rmx.lt:8883` | Mosquitto (password logins: `mower-test`; `app` uses plain 1883 inside Docker) | Password |
| `mqtts://mqtt.rmx.lt:8884` | Mosquitto (device client certificates) | Certificate CN, no password |

**Login:** the app has its own login page and server-side sessions. After login the browser holds an `HttpOnly`, `Secure`, `SameSite=Strict` cookie (`__Host-app_session`, `Path=/`); the app checks it on every API request and on the WebSocket handshake. Requests that change something and WebSocket handshakes must come from `https://app.rmx.lt` (`ALLOWED_ORIGINS` in `app/compose.yaml`), and failed logins slow down (per username and IP). Why each choice: [Server-App → Login and sessions](Server-App#login-and-sessions).

**Users** (no sign-up page). The playbook creates every login in `vault_app_users` after `app` is healthy (`create-user`, password on stdin; a login that exists is left alone, so changing a password in the vault does not change the app's). By hand, on the server in `/opt/rmx-vps/services`; the password is piped in from stdin, so it never appears on a command line:

```bash
PW=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 24)
printf '%s\n' "$PW" | docker compose exec -T app /app/rmx-server create-user NAME    # or set-password NAME (logs out everywhere)
# then update vault_app_users in the vault (and the line in app/data/credentials.txt) with the new password
docker compose exec -T app /app/rmx-server delete-user NAME                           # remove a login
```

**Passwords** (read them on the server; never paste them into the repo or a chat):

```bash
sudo cat /opt/rmx-vps/services/app/data/credentials.txt          # app logins, DB password
```

**Everyday commands** (on the server, in `/opt/rmx-vps/services`):

```bash
docker compose up -d                  # start (or apply compose changes)
docker compose ps -a app db           # state
docker compose logs -f app            # logs
docker compose stop app db            # only when the owner asks; name the services
```

⚠️ Don't use `docker compose stop` or `down` without service names: that stops Caddy and Mosquitto too.

#### Auto-deploy (CD)

Every push to `production` in rmx-server-app deploys (pushes to `development` only build and test). After the image is pushed to GHCR, the `deploy` job sends **only the tag** over SSH:

```
GitHub Actions --ssh deploy@45.81.252.43 "sha-1234abc"--> forced command
  sudo -n /usr/local/sbin/rmx-deploy-app "sha-1234abc"   (root, via sudoers)
```

- **User `deploy`** (uid 1001): no password (locked), not in `sudo` or `docker`. Its shell is `/bin/bash` only because sshd runs forced commands through the login shell; it never gets an interactive shell.
- **`/home/deploy/.ssh/authorized_keys`**: one key with `restrict,command="sudo -n /usr/local/sbin/rmx-deploy-app \"$SSH_ORIGINAL_COMMAND\""` (template: [`deploy/authorized_keys.example`](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/app/deploy/authorized_keys.example)). `restrict` blocks the terminal and all forwarding; `command` replaces whatever the client asks to run. Tested: `id`, `sha-…; id`, no command and `-L` port forwarding are all refused.
- **`/etc/sudoers.d/deploy`** ([source](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/app/deploy/sudoers-deploy)): `deploy` may run that one script as root, and only with an argument matching `^sha-[0-9a-f]{7}$`. Anything else is refused by sudo before the script runs ("a password is required").
- **`/usr/local/sbin/rmx-deploy-app`** ([source](https://github.com/rmx-lt/rmx-server-infra/blob/development/services/app/deploy/rmx-deploy-app.sh)): checks the tag again, takes a lock (one deploy at a time), pulls the image (a failed pull changes nothing), rewrites the `APP_TAG` line in `app/.env` (atomically, keeping owner and mode), recreates `app` and waits up to 90 s for `healthy`. If it isn't healthy, it writes the previous tag back, recreates again and exits 1, so the GitHub job fails. Old app images are pruned after a good deploy. The app is always on, so a deploy always recreates it (and starts it if it was stopped). Tested: good deploy, unknown tag, and a rollback (DB stopped on purpose).
- **Log**: `/var/log/rmx-deploy-app.log` (root:adm) and the journal: `sudo journalctl -t rmx-deploy-app`.
- **Deploy by hand** (as rmx): `sudo rmx-deploy-app sha-1234abc`. Roll back the same way, with an older tag.
- **Compose file changes** (the playbook, not an image deploy): the app is part of the stack, so the play's `docker compose up -d` recreates `app` when `app/compose.yaml` changed, then waits up to 200 s for `healthy` and creates the logins from `vault_app_users`. `APP_TAG` stays the line already in `app/.env`.
- **GitHub side** (rmx-server-app → Settings → Secrets and variables → Actions): `DEPLOY_HOST` (`45.81.252.43`), `DEPLOY_SSH_KEY` (private key, exists only there), `DEPLOY_KNOWN_HOSTS` (this server's ed25519 host-key line, pinned: fingerprint in the table at the top). The job retries up to 3 times on SSH connection errors only (exit 255): new SSH connections to this VPS are sometimes dropped before they reach sshd.

**Rotate the deploy key** (from the Windows PC, in Git Bash, because PowerShell can't pass an empty passphrase to ssh-keygen):

```bash
ssh-keygen -t ed25519 -N "" -C rmx-server-app-deploy -f ./deploy_key
gh secret set DEPLOY_SSH_KEY -R rmx-lt/rmx-server-app < ./deploy_key
```

Then on the server, replace the key part of the one line in `/home/deploy/.ssh/authorized_keys` (keep the `restrict,command=…` prefix) with the content of `deploy_key.pub`, and delete both local files. The old key stops working as soon as the line is replaced.

**If the server's host key ever changes:** `DEPLOY_KNOWN_HOSTS` must be updated (`echo "45.81.252.43 $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"`), or every deploy fails with a host-key error. That is on purpose.

#### Remove

- Stop and delete the containers: `docker compose rm -sf app db`; the data: `sudo rm -rf app/data`. That deletes the live copy. Restore it from the encrypted deploy backup ([Server-Infra-Ansible](Server-Infra-Ansible)).
- Deploy access: `sudo rm /etc/sudoers.d/deploy /usr/local/sbin/rmx-deploy-app && sudo userdel -r deploy`; delete the three `DEPLOY_*` secrets on GitHub (and disable the `deploy` job).
- MQTT: drop `app` from the vault (the playbook deletes the login), and remove the `app` entry from `config/acl`.
- Caddy: remove the `@app` handle.
- Remove the `app/compose.yaml` include from `services/compose.yaml`.

### Undo

| Undo | How |
|---|---|
| Stop all services (keep everything) | `cd /opt/rmx-vps/services && docker compose down` |
| Stop only Mosquitto | `docker compose stop mosquitto` |
| Close 8883 | `sudo ufw delete allow 8883/tcp`. Also stop Mosquitto, because Docker keeps the port open without ufw |
| Close 8884 | `sudo ufw delete allow 8884/tcp`. Also stop Mosquitto, because Docker keeps the port open without ufw |
| Remove Mosquitto completely | `docker compose rm -sf mosquitto`; `sudo systemctl disable --now rmx-mqtt-cert-sync.timer`; `sudo rm /etc/systemd/system/rmx-mqtt-cert-sync.* /usr/local/sbin/rmx-mqtt-cert-sync && sudo systemctl daemon-reload`; `sudo rm -rf /opt/rmx-vps/services/mosquitto/data` (logins and retained messages are lost); remove the `mqtt.rmx.lt` block from the Caddyfile and the `include` line from `services/compose.yaml` |
| Close 53 | `docker compose rm -sf dns`, then remove the two lines from `public_ports` and the `include` line from `services/compose.yaml`. The certificates of the mowers are then no longer renewed |
| Close 80/443 | `sudo ufw delete allow 80/tcp && sudo ufw delete allow 443/tcp`. Also stop Caddy, because Docker keeps the ports open without ufw |
| Remove the app completely | See [App → Remove](#remove) |
| Delete Caddy's certificates and state | `sudo rm -rf /opt/rmx-vps/services/caddy/data` (after `down`) |
| Remove Docker completely | `docker compose down`, then `sudo apt purge docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras`, `sudo rm -rf /var/lib/docker /var/lib/containerd /etc/docker /etc/apt/sources.list.d/docker.sources /etc/apt/keyrings/docker.asc`, `sudo gpasswd -d rmx docker` |

---

## 11. Setup as code (Ansible)

[`ansible/`](https://github.com/rmx-lt/rmx-server-infra/tree/development/ansible) describes everything in §3–§10 as code: users, sshd, ufw, fail2ban, swap, unattended security updates, Docker, the Compose stack and its server-only files, cert-sync, the certificates of the mowers and the deploy script. Its secrets (SSH host keys, Mosquitto and app passwords, deploy key) are in `ansible/group_vars/all/vault.yml`, encrypted with Ansible Vault.

```bash
# empty Ubuntu 24.04 VPS, as root (provider dashboard terminal):
curl -fsSL https://raw.githubusercontent.com/rmx-lt/rmx-server-infra/production/ansible/bootstrap.sh | bash
# later, on the server: preview, then apply
cd /opt/rmx-vps/ansible && ./bootstrap.sh --check --diff && ./bootstrap.sh
```

Branches are `feat/*` → `development` → `production`; a push to `production` backs up (encrypted), checks and applies the playbook automatically, and CI builds the server from empty in a container on every PR to and push to `development`. Details, one-time setup and restore: [Server-Infra-Ansible](Server-Infra-Ansible#cicd-github-actions). Full runbook and limits: [Server-Infra-Ansible](Server-Infra-Ansible). Once the live server has been rebuilt this way, change the server only through this repo; `config/` then documents what Ansible writes (it is no longer pulled from the server, §9).
