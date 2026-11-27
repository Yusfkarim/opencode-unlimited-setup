# OpenCode Unlimited — Linux Setup (no systemd)

A reproducible setup for running **OpenCode CLI** and **OpenCode Desktop** through a
Cloudflare WARP egress lane that rotates the public IPv6 `/64` when a free-tier
quota wall is hit, then resumes the session automatically.

This repository captures a working install on a Linux container **without systemd
as PID 1** — the case where the upstream `install.sh` bails at its
`systemd-run --user` gate. Every service is started as a plain background process
instead of a systemd unit.

> Upstream project: [ShadowySphinX/Opencode-Unlimited-Limit-Bypass-](https://github.com/ShadowySphinX/Opencode-Unlimited-Limit-Bypass-)
> — created & maintained by Avatar (ShadowySphinX). This repo is a setup
> wrapper and does not re-brand or redistribute the upstream project.

---

## How the bypass works

OpenCode's free-tier allowance is metered on the **public IP address** the server
sees (`/64` on IPv6, `/32` on IPv4). When the wall is hit, rotating that address
presents a fresh bucket.

```
 OpenCode CLI / Desktop
        │
        ▼
 local HTTP CONNECT proxy  (zen_proxy.py)
   CLI:      ephemeral port per launch
   Desktop:  127.0.0.1:41987 (persistent)
        │
        ▼
 Cloudflare WARP SOCKS  (127.0.0.1:40000)
   proxy mode · MASQUE · fresh /64
        │
        ▼
 opencode.ai  →  quota checked against egress IP
```

Two layers of state are cleared on a rotation:

1. **Server-side** — the egress `/64` changes, so the upstream bucket resets.
2. **Client-side** — the `free-limit` / `go-upsell` keys in the Desktop
   `drafts.sqlite` are deleted so the input bar unlocks.

---

## What's in this repo

| File | Purpose |
| --- | --- |
| `install.sh` | One-shot, systemd-free installer. Clones upstream, deploys scripts, installs WARP, wires both CLI and Desktop, starts keeper + guard. |
| `scripts/opencode` | CLI shim — launches the real binary through the per-launch lane proxy. |
| `scripts/opencode-desktop` | Desktop wrapper — launches Electron with `--proxy-server` plus proxy env vars. |
| `scripts/service-proxy.sh` | Start/stop the persistent `41987` service proxy. |

---

## Requirements

- Linux with `python3`, `curl`, `git`
- Passwordless `sudo` for `warp-cli`, `warp-svc`, and package install
- `/dev/net/tun` present
- OpenCode CLI and/or OpenCode Desktop installed
- Cloudflare WARP (the installer adds the apt repo if missing)

---

## Install

```bash
bash install.sh
```

What it does, in order:

1. Clones upstream into `~/opencode-unlimited-src` (override with `OUC_SRC`).
2. Deploys scripts to `~/.local/share/opencode-unlimited/scripts` and python
   proxy modules to `~/.local/share/opencode-unlimited/python`.
3. Installs `cloudflare-warp` via apt if `warp-cli` is missing.
4. Starts `warp-svc` directly (no systemd), registers, sets **MASQUE** protocol,
   **proxy mode**, port **40000**, and connects.
5. Creates `~/.local/bin/opencode` → `zen-lane.sh`.
6. Starts the persistent service proxy on **127.0.0.1:41987**.
7. Merges proxy keys into `~/.config/opencode/service.json`.
8. Creates `~/.local/bin/opencode-desktop` with `--proxy-server`.
9. Starts `warp-keeper` and `zen-guard` as background processes.

Then:

```bash
export PATH="$HOME/.local/bin:$PATH"   # add to ~/.bashrc
opencode            # CLI through the lane
opencode-desktop    # Desktop through the lane
```

---

## Why MASQUE, not WireGuard

Cloudflare WARP **proxy mode only supports MASQUE**. Setting
`tunnel protocol set WireGuard` while in proxy mode fails with:

```
InvalidKey("Proxy mode only supports MASQUE")
```

The tunnel then loops `Disconnected → Connecting → Unable`. The fix is:

```bash
warp-cli --accept-tos tunnel protocol set MASQUE
```

WireGuard is only valid for full **TUN** mode (`mode warp`), which is not used
here because it would reroute the whole host and can cut SSH on a VPS.

---

## Components

### Keeper (`warp-keeper.sh`)

Keeps the tunnel connected. Normally a root systemd unit; here a background
process. Respects `$DEST/keeper.pause` so a rotation can stop it safely.

### Guard (`zen-guard.sh`)

Tails `~/.local/share/opencode/log/opencode.log` for quota errors. On a wall:

1. Blacklists the current `/64`.
2. Pauses the keeper (pause file; `systemctl` calls fail silently without
   systemd, which the script already tolerates).
3. Rotates WARP keys → fresh `/64`.
4. Clears the Desktop lockout keys in `drafts.sqlite`.
5. Sends `continue` to the active session.
6. Retries up to 4 times; recycles the oldest blacklist entry when everything
   is burnt. 75s cooldown, 200-entry blacklist cap.

### Service proxy (`41987`)

A persistent `zen_proxy.py` instance. The Desktop talks to this over HTTP
CONNECT; it forwards to WARP's SOCKS listener. The CLI does not use it — the
shim starts an ephemeral proxy per launch instead.

---

## Manual operations

```bash
DEST="$HOME/.local/share/opencode-unlimited"
export OUC_DEST="$DEST" OUC_WARP_MODE=proxy \
       OUC_PAUSE_FILE="$DEST/keeper.pause" OUC_WARP_BIN=/usr/bin/warp-cli

# health
bash "$DEST/scripts/doctor.sh"

# force a rotation now
bash "$DEST/scripts/zen-hop.sh"

# restart the background pieces after a reboot
nohup bash "$DEST/scripts/warp-keeper.sh" > "$DEST/keeper.out" 2>&1 &
nohup bash "$DEST/scripts/zen-guard.sh"  > "$DEST/guard.out"  2>&1 &
PYTHONPATH="$DEST/python" nohup python3 "$DEST/python/zen_proxy.py" 41987 \
  > "$DEST/service-proxy.log" 2>&1 &
```

---

## Verification

Check the live egress:

```bash
curl -x socks5h://127.0.0.1:40000 -s https://cloudflare.com/cdn-cgi/trace \
  | grep -E '^(ip|warp)='
```

Expected:

```
ip=2a09:bac5:....:....        # a Cloudflare WARP /64
warp=on
```

Check the Desktop path:

```bash
curl -x http://127.0.0.1:41987 -s https://cloudflare.com/cdn-cgi/trace \
  | grep -E '^(ip|warp)='
```

---

## Doctor output on a systemd-less box

`doctor.sh` reports `keeper down` and `zen-guard down` because it checks
`systemctl is-active`. On a box without systemd those checks fail on the lookup,
not on liveness. Confirm with:

```bash
pgrep -af 'warp-keeper|zen-guard|zen_proxy'
```

If the processes are present, the lane is up.

---

## Reboot persistence

Without systemd the background processes do not survive a reboot. Add the three
`nohup` lines above to a login script, `~/.bashrc`, or a cron `@reboot` entry.
On a real systemd host, run the upstream `install.sh` instead and it installs
proper units.

---

## Credits

- **Upstream:** Avatar (ShadowySphinX) —
  [Opencode-Unlimited-Limit-Bypass-](https://github.com/ShadowySphinX/Opencode-Unlimited-Limit-Bypass-)
- This setup wrapper: MIT, same spirit — give proper credits, do not re-brand.
