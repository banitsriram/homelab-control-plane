# ⚡ Homelab Control Plane

A recycled **Dell Latitude 3410** turned into a 24/7 headless Ubuntu server — the always-on **"Brain"** of a home lab: reachable from anywhere over Tailscale SSH, running with the lid closed, with a physical-screen ops dashboard and application workloads in Docker.

The design goal is a **Brain / Brawn split**: cheap local hardware stays on 24/7 to handle orchestration, state, and long-running processes, while heavy ML compute bursts out to on-demand cloud GPUs. This repo is the *control plane* — the always-on node that makes that possible — plus the tooling that runs on it.

![Architecture: a macOS client reaches the headless Dell Latitude over Tailscale SSH; the node runs the tmux dashboard, Docker/Kairos, a health timer and a hardened perimeter, and is built to burst ML jobs to cloud GPUs](docs/architecture.svg)

> **Reproducible, not just described.** One command (`sudo ./setup.sh`) takes a fresh Ubuntu box to the state pictured above: packages, lid-close override, SSH hardening, firewall, the auto-starting dashboard, and a health-check timer. Every claim below is a file in this repo, not a story about one.

## Contents

- [Status — built vs. planned](#status--built-vs-planned)
- [Quickstart](#quickstart)
- [Repo layout](#repo-layout)
- [The hardware](#the-hardware)
- [The ops dashboard](#the-ops-dashboard)
- [Remote access (Tailscale)](#remote-access-tailscale)
- [Security](#security)
- [Health & alerting](#health--alerting)
- [Nightly Mac backup](#nightly-mac-backup)
- [Application host (Kairos)](#application-host-kairos)
- [Node services — job queue & ingress](#node-services--job-queue--ingress)
- [Deep dive](#deep-dive)

## Status — built vs. planned

Honest scope. ✅ is running today, with the file that makes it real; ⏸️ is set up but switched off for now; 🧩 has a working skeleton in-repo but isn't deployed yet; 🧭 is roadmap.

| Layer | What | Where | State |
|---|---|---|---|
| Compute node | Headless Ubuntu on a Dell Latitude 3410, lid-closed, 24/7 | [`configs/logind.conf.d/`](configs/logind.conf.d) | ✅ Running |
| Remote access | Tailscale SSH from macOS — no port forwarding | [ENGINEERING §2](docs/ENGINEERING.md#2-remote-access-tailscale) | ✅ Running |
| Ops dashboard | `tmux` triple-pane physical-screen telemetry | [`smart_display.sh`](smart_display.sh) | ✅ Running |
| Boots itself | Dashboard auto-starts on reboot (tty1 autologin) | [`configs/getty@tty1.service.d/`](configs/getty@tty1.service.d) | ✅ Running |
| Application host | **Kairos** (FastAPI + Caddy) via Docker Compose, bound to the tailnet | [Kairos repo](https://github.com/banitsriram/Kairos) | ⏸️ Paused |
| Hardened perimeter | Key-only SSH, `ufw` deny-in, Tailscale ACLs | [`configs/sshd_config.d/`](configs/sshd_config.d) | ✅ Running |
| Health & alerting | systemd timer → probe → mail (or ntfy) on failure, plus a daily summary | [`healthcheck.sh`](healthcheck.sh) | ✅ Running |
| Mac backup | Nightly encrypted restic copy, sandboxed on the Mac, capped on the server | [`mac-backup.sh`](mac-backup.sh) | ✅ Running |
| One-command bootstrap | Fresh box → this node, idempotent | [`setup.sh`](setup.sh) | ✅ Running |
| Public ingress | Cloudflare Tunnel (`cloudflared`) for firewall-friendly HTTP | [`docker-compose.yml`](docker-compose.yml) | 🧩 Scaffolded |
| Job queue | Redis-backed async worker (Brain→Brawn dispatch) | [`examples/jobqueue/`](examples/jobqueue) | 🧩 Scaffolded |
| Cloud burst | Dispatch ML jobs to GCP Compute / RunPod GPUs | [`examples/jobqueue/`](examples/jobqueue) | 🧭 Planned |

## Quickstart

On a fresh Ubuntu Server box (as the user who'll own the dashboard):

```bash
git clone https://github.com/banitsriram/homelab-control-plane.git
cd homelab-control-plane
sudo ./setup.sh            # idempotent — safe to re-run; prompts before changes
```

`setup.sh` is modular — run just the parts you want:

```bash
sudo ./setup.sh packages dashboard   # only those steps
sudo ./setup.sh --yes                # everything, non-interactive
```

Everything is also reachable through `make`:

```bash
make            # list targets
make dashboard  # launch the ops board now
make health     # run the health check once
make up         # start the Kairos app layer
```

## Repo layout

```
setup.sh              one-command, idempotent bootstrap (packages → hardening → autostart → health)
smart_display.sh      the tmux physical-screen ops dashboard
healthcheck.sh        node + app probe: alerts on failure, --daily mails a summary
setup-mail.sh         turns on the alert and summary mail (Gmail app password)
mac-backup.sh         runs on the Mac: nightly restic backup to this node
setup-mac-backup.sh   server side of that backup: capped space + SFTP-only account
docker-compose.yml    node-level infra services — redis job queue, cloudflared ingress
examples/jobqueue/    minimal Brain→Brawn dispatch (enqueue + worker) over redis
Makefile              one entrypoint for the common tasks
configs/              system drop-ins setup.sh installs (logind, getty autologin, sshd, ufw, health timer, Tailscale ACL)
docs/ENGINEERING.md   full build log — headless config, Tailscale, the dashboard, and five real bugs
docs/architecture.svg the diagram above
```

## The hardware

An old **Dell Latitude 3410** running a minimal Ubuntu Server install, mounted lid-closed as an always-on node. Repurposing e-waste into a real 24/7 server — no cloud bill, full control of the box.

Running headless with the lid shut means overriding the default suspend-on-lid behavior. That override ships as a drop-in ([`configs/logind.conf.d/10-homelab-lid.conf`](configs/logind.conf.d/10-homelab-lid.conf)) that `setup.sh` installs; details in [ENGINEERING §1](docs/ENGINEERING.md#1-headless-hardware-configuration).

## The ops dashboard

![The smart_display.sh dashboard running on the Dell Latitude — btop, gping, and tty-clock in a tmux triple-pane layout](docs/dashboard.jpg)

*The real thing: `smart_display.sh` running headless on the Latitude's own screen.*

`smart_display.sh` turns the laptop's own screen into a live telemetry board using `tmux`:

- **Left** — `btop`: CPU / RAM / disk / network vitals
- **Top-right** — `gping`: link pulse to a target host
- **Bottom-right** — `tty-clock`

```bash
TARGET_IP=<your-host> ./smart_display.sh
```

The panes run inside self-healing loops with `SIGINT` traps, so a dropped host or a stray `Ctrl-C` can't leave a dead shell on the screen. And it **survives a reboot**: `setup.sh` installs a tty1 autologin drop-in plus a `.bash_profile` hook, so the board comes back on its own after a power blip — no keyboard needed. The full build story, including five real bugs and their fixes, is in [`docs/ENGINEERING.md`](docs/ENGINEERING.md).

## Remote access (Tailscale)

The node joins a private Tailscale mesh, so the macOS client can SSH in over any network — including restrictive campus/NAT setups — with no inbound ports opened. Setup and the headless-authentication tradeoff are in [ENGINEERING §2](docs/ENGINEERING.md#2-remote-access-tailscale); a ready-to-paste ACL for the preferred tagged-node approach is in [`configs/tailscale-acl.hujson`](configs/tailscale-acl.hujson).

## Security

A box you can reach from anywhere needs a real perimeter, so `setup.sh` applies one:

- **SSH** — key-only, no root, no passwords ([`configs/sshd_config.d/10-homelab-hardening.conf`](configs/sshd_config.d/10-homelab-hardening.conf)). The bootstrap refuses to apply this until it confirms you have key auth or Tailscale SSH, so it can't lock you out.
- **Firewall** — `ufw` defaults to deny-inbound and trusts only the tailnet, with a LAN-SSH fallback.
- **Tailnet** — the [ACL example](configs/tailscale-acl.hujson) moves the node from a non-expiring personal key to a tagged node with scoped access.

## Health & alerting

An ops node should tell *you* when it's unhealthy, not wait to be noticed. [`healthcheck.sh`](healthcheck.sh) runs from a systemd timer every 5 minutes and checks disk, the charger, the Docker daemon and its containers, failed services, the Tailscale link, and the [Mac backup](#nightly-mac-backup). On failure it pushes to [ntfy](https://ntfy.sh) and logs to syslog. Point it at your topic in `/etc/homelab/health.env`:

```bash
# /etc/homelab/health.env
NTFY_URL=https://ntfy.sh/your-secret-topic
```

It can also mail you through Gmail: once when a problem appears, once when it clears, and a short summary every morning at 08:00. This asks for your address and a Google [app password](https://myaccount.google.com/apppasswords), and keeps both in root-only files:

```bash
sudo ./setup-mail.sh
```

If the morning mail stops arriving, the node is off or offline.

## Nightly Mac backup

[`mac-backup.sh`](mac-backup.sh) sends an encrypted [restic](https://restic.net) copy of the Mac's `~/Projects` to this node and adds a report to the daily mail. It keeps 7 daily, 4 weekly and 6 monthly versions.

- **On the Mac**, restic runs in a [sandbox](configs/mac-backup.sb): it can read the contents of `~/Projects` and its own SSH key and settings, write only its cache and a temp folder, and connect only on the SSH port.
- **On the server**, the backup lives in an 80 GB disk image, so it can't fill the disk. Its account can only transfer files, inside that space.

Set it up once:

```bash
# Mac: a key just for this, copied to the server
ssh-keygen -t ed25519 -N '' -f ~/.ssh/homelab_backup
scp ~/.ssh/homelab_backup.pub <server>:mac-backup.pub

# Server
sudo ./setup-mac-backup.sh ~/mac-backup.pub

# Mac: add a "homelab-backup" host to ~/.ssh/config (HostName <server>, User macbackup,
# IdentityFile ~/.ssh/homelab_backup), then choose a password and create the backup
brew install restic
security add-generic-password -s homelab-backup -a restic -w
export RESTIC_REPOSITORY=sftp:homelab-backup:/data/repo
export RESTIC_PASSWORD_COMMAND="security find-generic-password -s homelab-backup -w"
restic init
./mac-backup.sh
```

Schedule `mac-backup.sh` with a launchd agent (`StartCalendarInterval`); a run missed during sleep starts at the next wake. Keep a second copy of the password somewhere safe: without it, the backup can't be opened.

To restore, use the same two `export` lines and a new folder:

```bash
restic restore latest --target ~/restored --include "$HOME/Projects/<name>"
```

## Application host (Kairos)

*Paused for now: its containers are stopped and its data is kept.*

The node hosts **[Kairos](https://github.com/banitsriram/Kairos)** (a personal life dashboard) — a FastAPI backend behind a Caddy reverse proxy, bound to the tailnet and never exposed to the public internet. Kairos ships its own `docker-compose.yml`, so the node just runs it from source:

```bash
git clone https://github.com/banitsriram/Kairos.git && cd Kairos
cp .env.example .env    # fill in (see ENGINEERING §5)
docker compose up -d
```

This repo doesn't re-declare Kairos (that would only drift from its source of truth) — it carries the *node-level* infrastructure around it.

## Node services — job queue & ingress

[`docker-compose.yml`](docker-compose.yml) here is the shared Brain/Brawn plumbing:

- **Redis** — the job queue the always-on Brain pushes work onto. A ~40-line dispatch skeleton (enqueue + worker) lives in [`examples/jobqueue/`](examples/jobqueue); its `run_job` is the seam where a job bursts out to a cloud GPU.
- **Cloudflare Tunnel** (`cloudflared`, off by default behind a profile) — public ingress for selected HTTP services with no inbound ports.

```bash
docker compose up -d redis
docker compose --profile ingress up -d cloudflared   # needs TUNNEL_TOKEN in .env
```

## Deep dive

[`docs/ENGINEERING.md`](docs/ENGINEERING.md) — full build log: headless configuration, the Tailscale ingress layer, the dashboard, the security perimeter, and the debugging log behind it.

## License

[MIT](LICENSE)
