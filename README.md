# CardputerZero optimizations

What it takes to turn a stock **M5Stack CardputerZero** (Raspberry Pi CM0, Debian
trixie, 512 MB RAM) from a box that **swaps at idle** into one that idles with
~267 MB free — plus the SSH/shell/network hardening that makes it a machine you
own instead of an appliance you endure.

Applied on top of the stock M5 image (`2026-11-19-cardputerzero-trixie-arm64`,
launcher 0.6.111, kernel 6.18.39). **A reflash wipes all of it** — re-run
`apply.sh` after flashing. Nothing here is load-bearing on the author; it leans on
stock Debian + the in-tree drivers, so it keeps working across package updates and
anyone can carry it forward.

## Result

| State | `used` | `available` | notes |
|---|---:|---:|---|
| Stock (desktop on, `gpu_mem=128`) | ~289 MB | ~145 MB | swaps at idle |
| + `gpu_mem=16` | — | — | `MemTotal` 361 MB → **463 MB** (+112 MB physical) |
| + desktop hotplug-off (handheld) | **~195 MB** | **~267 MB** | launcher + Tailscale ≈ the whole footprint |

The launcher you actually use is ~21 MB; Tailscale ~30 MB. Everything reclaimed was
a legacy GPU memory split and a headless Wayland desktop for an HDMI port that
wasn't plugged in.

## Repo layout

| Path | Goes to | What |
|---|---|---|
| `boot/firmware/config.txt.changes` | edit `/boot/firmware/config.txt` | the one-line GPU-memory fix |
| `usr/local/bin/hdmi-desktop-start` | `/usr/local/bin/` | starts desktop when HDMI connects |
| `etc/systemd/system/hdmi-desktop.service` | `/etc/systemd/system/` | oneshot that runs the start script |
| `etc/udev/rules.d/99-hdmi-desktop.rules` | `/etc/udev/rules.d/` | fires the service on DRM hotplug |
| `etc/ssh/sshd_config.d/99-no-password.conf` | `/etc/ssh/sshd_config.d/` | key-only SSH |
| `usr/local/bin/power-tuning` | `/usr/local/bin/` | CPU governor + USB autosuspend (persistent) |
| `etc/systemd/system/power-tuning.service` | `/etc/systemd/system/` | runs power-tuning at boot |
| `etc/systemd/journald.conf.d/volatile.conf` | `/etc/systemd/journald.conf.d/` | logs to RAM, not SD (no wear) |
| `etc/sysctl.d/50-cardputer.conf` | `/etc/sysctl.d/` | VM/zram tuning + core-dumps off |
| `apply.sh` | run as the device user | applies everything, idempotent |

## 1. GPU memory — reclaim ~112 MB (`config.txt`)

The stock image ships **two** graphics memory reservations stacked on a 512 MB box:

- `gpu_mem=128` — the **legacy VideoCore firmware split**: 128 MB carved off
  *before Linux boots*. This is **obsolete under `vc4-kms-v3d`** (the KMS driver the
  image uses), which takes all its memory from CMA. So 128 MB was reserved for a
  graphics path that isn't active. Pure dead loss — it's why `free` showed ~352 MB
  on a 512 MB machine.
- `dtoverlay=vc4-kms-v3d,cma-64` — 64 MB CMA for the KMS driver. This one is fine
  (covers the 320×170 panel + 1080p HDMI), leave it.

**Fix:** `gpu_mem=128` → `gpu_mem=16`. Kernel-managed RAM goes `384 MB → 496 MB`;
`MemTotal` `361 MB → 463 MB`.

> ⚠️ **Do not set `cma` below 64.** `cma-32` (and lower) is below this board's CMA
> floor; with a low `gpu_mem` the firmware silently ignores it and defaults CMA to
> **256 MB** (half your RAM, movable-only — worse than stock). `cma-64` is the
> right value and sticks. Verify with `grep CmaTotal /proc/meminfo` → `65536 kB`.

## 2. Desktop on HDMI-hotplug — reclaim ~90 MB when handheld

The image autologins into the full Raspberry Pi **labwc Wayland desktop** at boot
and runs it **always** — even with no monitor attached. It exists only for the
"dock to an HDMI monitor" feature: the launcher draws to the SPI panel
(`/dev/fb0`, `card1-SPI`), while labwc renders on HDMI (`card0`, vc4). So when
you're handheld, ~90 MB of compositor + panel + file-manager + portals is running
for a screen that isn't there.

**Fix:** don't start the desktop at boot; start it only when HDMI is connected;
**never stop it on unplug** (so a brief unplug or open work on the docked desktop
isn't killed).

Safe because the **launcher is fully independent of the desktop** — it runs as a
lingering user service and gets `/dev/fb0` + `/dev/input/event3` via **group
membership** (`nemanjan00` ∈ `video`,`input`; devices are `root:video`/`root:input`
group-rw), not a login seat. Verified: stopping `lightdm` leaves the launcher
running with its framebuffer and input fds intact.

- `systemctl disable lightdm` — no desktop at boot
- `hdmi-desktop-start` reads `/sys/class/drm/card0-HDMI-A-1/status`; if `connected`
  and lightdm isn't up, starts it
- udev `SUBSYSTEM=="drm", ACTION=="change"` → runs the oneshot (non-blocking)
- the oneshot is also `WantedBy=multi-user.target` so an HDMI-at-boot is caught

## 3. Key-only SSH

Stock enables password auth with the default `pi` password. Add your pubkey to
`~/.ssh/authorized_keys`, then disable passwords **via a drop-in** (not the main
`sshd_config` — the image's `Include /etc/ssh/sshd_config.d/*.conf` means a drop-in
wins, and editing `ssh_config` instead of `sshd_config` is a classic no-op):

`etc/ssh/sshd_config.d/99-no-password.conf` →
`PasswordAuthentication no` + `KbdInteractiveAuthentication no`. The second line
matters — without it PAM can still allow a password. Always confirm key login in a
fresh session *before* reloading, and verify with `sudo sshd -T | grep -i passwordauth`.

## 4. fish shell

`apt install fish` + `chsh -s /usr/bin/fish nemanjan00`.

> Note: this only takes effect **over SSH** (sshd honors your passwd shell). The
> **on-device launcher terminal hardcodes `bash`** (`ui_app_st_session.cpp` calls
> `start_command("bash", …)`), and its exec allowlist omits fish — so the Cardputer's
> own on-screen terminal stays bash regardless. Fixable only by patching the
> (MIT, auto-updating) launcher binary.

## 5. Tailscale — transport only

Keep Tailscale a dumb wire; it must own none of your host services:

- `tailscale set --accept-dns=false` — do **not** let MagicDNS overwrite
  `/etc/resolv.conf` (it points it at `100.100.100.100` by default)
- do **not** use `--ssh` — your `sshd` + keys stay the authority, not the VPN ACLs

## 6. Store region + timezone (quality-of-life)

- `M5CardputerZero-AppStore --set-region default` — the `auto` default resolves to
  the **China mirror** (Aliyun Shenzhen) regardless of timezone; `default` is the
  GitHub registry. Cuts catalog sync from ~1m44s to ~42s.
- `sudo timedatectl set-timezone Europe/Belgrade` — stock ships `Etc/GMT+1`.

## 7. Power / battery

Measured idle draw via the BQ27220 gauge: stock ~**315 mA @ 3.96 V (~1.25 W)** →
after tuning ~**200 mA (~0.8 W)**, i.e. ~5 h → ~6.5–7 h on the 1750 mAh cell.
What moved the needle, and what didn't:

- **Bluetooth off = the real win (~90 mA)** — its radio draws even idle. But *how*
  you turn it off matters: `systemctl disable bluetooth` + `rfkill block` saves the
  most, yet it removes **`org.bluez` from D-Bus**, which **breaks the launcher's
  on-screen Bluetooth menu** (that menu is a raw libdbus client of `org.bluez`). So
  `apply.sh` does **not** hard-disable it — power the radio off from
  **Settings → Bluetooth** when idle instead: keeps the menu working *and* most of
  the saving.
- **Wi-Fi power save** — already on by default (Broadcom); persisted via
  `nmcli … wifi.powersave 3` so a reconnect can't drop it.
- **CPU governor → `schedutil`** + **USB autosuspend** — applied at boot by
  `power-tuning.service`. (A udev rule on cpu0-add races cpufreq init and silently
  reverts to `ondemand`, so a oneshot service is used instead. Also: do **not** put
  `After=multi-user.target` on a unit that's `WantedBy=multi-user.target` — systemd
  skips it.)
- **Backlight** is the usual big lever, but it's already 0/blanked here — only a
  factor once the screen is actually on.

### Swap — leave it to `rpi-swap` (do NOT add your own)

The stock image's **`rpi-swap`** package already manages a coordinated **zram + file**
swap: `zram0` (~50% RAM, **priority 100**) as primary, plus the `/var/swap` file as
overflow, wired together by generated units (`dev-zram0.swap`). It already *is* "zram
primary + SD overflow" — there is nothing to add.

> ⚠️ **Do not add `/var/swap` (or any swap) to `/etc/fstab`, and do not drop a
> `zram-generator` override.** `/var/swap` is rpi-swap's *own* file — a manual fstab
> entry creates a conflicting `var-swap.swap` unit that breaks rpi-swap's dependency
> chain and **takes zram0 down entirely** (disksize 0; swapping falls to the SD card —
> the opposite of the goal). This repo learned that over an evening of reboots; the swap
> config here is deliberately empty.

The only swap tuning applied — and it's safe, in `sysctl.d/50-cardputer.conf` — is
**`vm.swappiness=100`** (lean on compressed RAM swap) and **`vm.page-cluster=0`** (no
read-ahead, pointless for zram). Sizing and compression are rpi-swap's job; don't fight it.

### SD-write reduction

The CM0 is Pi Zero 2 W silicon (RP3A0), so the usual Zero-2-W flash-wear advice applies:

- **`noatime`** — already the stock root mount option (`findmnt -no OPTIONS /` → `rw,noatime`),
  so reads don't rewrite access timestamps. Nothing to do.
- **journald → RAM** — M5 ships `Storage=persistent`, logging to `/var/log/journal` **on the
  SD** continuously (was ~30 MB). `volatile.conf` overrides it to `Storage=volatile`, so the
  journal lives in `/run` (tmpfs/RAM): **zero log-driven SD writes**, capped at 16 MB RAM.
  Trade-off: logs don't survive a reboot; `journalctl` still works live for the current boot.
  (`rsyslog` isn't installed, so journald was the only writer.)
- **ext4 `commit=60`** on root — batches the fs-journal flush 5 s → 60 s (~6× fewer metadata
  writes). Tradeoff: up to 60 s of writes lost on a hard power-cut (fine for a wear-first toy).
- **`/tmp` → tmpfs** (`size=32M`) — temp files in RAM, off the card.
- **core dumps off** (`kernel.core_pattern=|/bin/false`) — no crash dumps written to SD.

(The `commit=60` / `/tmp` tmpfs / page-cluster / swappiness / core-dump set was cross-checked
against therezor's [Gh0st OS](https://github.com/therezor/CardPuterZeroOS) tuning layer.
`gpu_mem` stays at 16 here since this box is headless, where Gh0st uses 64 for the camera.
zstd and a custom zram size were **not** adopted — on this image's `rpi-swap` they break zram
entirely; see the swap note above.)

## 8. Boot speed — `userconfig` first-boot wizard hang

Stock boot **never finishes.** `systemd-analyze` reports *"Bootup is not yet
finished"* indefinitely, and `systemctl list-jobs` shows `multi-user.target` and
`graphical.target` stuck in `waiting`, because:

```
userconfig.service   ─ activating (start) for 3min+ ─
  └─ 1610 whiptail --inputbox "Please enter new username:" 20 60
```

`userconfig.service` (`/usr/lib/userconf-pi/userconf-service`) is the Raspberry Pi
**first-boot setup wizard**. It prompts on the console for a username — but this
device has **no interactive console** (GUI launcher on the SPI panel), so the
`whiptail` dialog blocks **forever**. `multi-user.target`/`graphical.target` are
ordered *after* it, so systemd considers boot unfinished and anything gated on
those targets waits. The device is already provisioned (`nemanjan00`, uid 1000) —
the wizard is pointless.

**Fix:** `systemctl mask userconfig.service`. Boot goes from *never completes* to
**~25 s to `graphical.target`** (5.2 s kernel + ~20 s userspace). Also disable
`rp1-test.service` (a ~0.6 s one-shot RP1 I/O self-test; disposable).

Verify after a reboot: `systemd-analyze time` (now returns a number) and
`systemd-analyze critical-chain`. The remaining serial path is
`NetworkManager (~6.7 s) → tailscaled (~2.5 s)` — both wanted, both load-bearing.

> ⚠️ **Do NOT disable `cloud-init`.** It *looks* like removable Pi-image bloat
> (~10 s on the critical path via `cloud-init-local`/`cloud-init-network`), but on
> this image **cloud-init owns the wifi auto-connect at boot.** Disabling it (or
> `touch /etc/cloud/cloud-init.disabled`) leaves the device with **no network** on
> the next boot — and `nmcli con up <wifi>` won't recover it (the profile mis-binds
> to `eth0`). The only fix is to re-enable cloud-init and reboot, on the device.
> This cost a remote lockout and a manual recovery. `userconfig` was the real win;
> cloud-init is a trap.

### Why the launcher still waits for wifi (investigated, left alone)

After the `userconfig` fix the launcher still comes up at ~20–25 s, because the UI
is a **lingering user session** gated behind the network from two directions:

```
APPLaunch → user@1000 → systemd-user-sessions.service → network.target → NetworkManager
```

- Debian ships `systemd-user-sessions.service` with `After=network.target` (legacy
  "no logins before network" convention).
- cloud-init declares `Before=systemd-user-sessions.service` — it deliberately
  holds all user sessions until its network stage completes.

So the lingering launcher (`Linger=yes` notwithstanding) waits for the full network
bring-up. Attempts to sever it with drop-ins (`After=` reset on
`systemd-user-sessions`; dropping cloud-init-network's `Before=`) **did not work** —
the ordering is imposed by *other* units' `Before=`, which this side can't override;
after a reboot the critical chain still ran through `network.target`. A real fix
needs either restructuring how the launcher starts (not a `systemd-user-sessions`
session) or deeper cloud-init changes (the lockout trap). Given boot time varies
±5 s from wifi-association noise, a ~7 s theoretical gain isn't worth it. Left as-is.

## Not done here (deliberate)

- **No kernel changes / no `apt-mark unhold`.** The device overlays
  (`cardputerzero-v5`, `bq27220`, keyboard/display) are welded to kernel 6.18.39;
  leave the hold. `apt upgrade` is fine (kernel stays pinned).
- **The desktop stack is kept, not purged** — it's a real feature (HDMI dock), just
  made on-demand. Purge it only if you'll never dock.

## Driving it remotely — `mcp/`

[`mcp/`](mcp/) is an MCP server that lets an AI assistant (Claude Code) **drive
the Cardputer over SSH** — screenshots, keystrokes, app listing/installing, logs,
and a raw exec hatch. It's self-contained (all device-side logic is sent inline
over SSH, nothing installed on the device, so a reflash can't break it).

The interesting bit: **keystrokes are injected by writing `input_event` structs
straight to `/dev/input/event3`** (the tca8418 keyboard). The kernel's
`evdev_write` → `input_inject_event` delivers them to every reader, including the
launcher — so no uinput, no daemon, no sudo, and the physical keyboard keeps
working. See [`mcp/README.md`](mcp/README.md) for the full story (idle lock/unlock,
the fish-shell gotcha, why uinput is a dead end here).
