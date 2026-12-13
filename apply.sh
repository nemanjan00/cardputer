#!/bin/bash
# Apply CardputerZero optimizations on top of a stock M5 image.
# Idempotent; run as the device user (uses sudo). Reboots at the end for the
# gpu_mem change. See README.md for the rationale behind each step.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
USER_NAME="${SUDO_USER:-$(id -un)}"

echo "== 1. GPU memory: gpu_mem 128 -> 16 (reclaim ~112 MB), keep cma-64 =="
sudo cp /boot/firmware/config.txt "/boot/firmware/config.txt.bak-$(date +%s)"
sudo sed -i 's/^gpu_mem=128/gpu_mem=16/' /boot/firmware/config.txt
grep -E '^gpu_mem|vc4-kms-v3d' /boot/firmware/config.txt

echo "== 2. Desktop on HDMI-hotplug (start-only), disabled at boot =="
sudo install -m 0755 "$HERE/usr/local/bin/hdmi-desktop-start" /usr/local/bin/hdmi-desktop-start
sudo install -m 0644 "$HERE/etc/systemd/system/hdmi-desktop.service" /etc/systemd/system/hdmi-desktop.service
sudo install -m 0644 "$HERE/etc/udev/rules.d/99-hdmi-desktop.rules" /etc/udev/rules.d/99-hdmi-desktop.rules
sudo systemctl daemon-reload
sudo systemctl enable hdmi-desktop.service
sudo systemctl disable lightdm || true
sudo udevadm control --reload-rules

echo "== 3. Key-only SSH (add your key to ~/.ssh/authorized_keys FIRST) =="
if [ -s "$HOME/.ssh/authorized_keys" ]; then
  sudo install -m 0644 "$HERE/etc/ssh/sshd_config.d/99-no-password.conf" /etc/ssh/sshd_config.d/99-no-password.conf
  sudo systemctl reload ssh || sudo systemctl reload sshd
  sudo sshd -T | grep -iE '^passwordauthentication|^kbdinteractiveauthentication'
else
  echo "  SKIPPED: no ~/.ssh/authorized_keys — add your pubkey first, or you'll lock yourself out."
fi

echo "== 4. fish shell =="
sudo apt-get install -y fish
sudo chsh -s /usr/bin/fish "$USER_NAME"

echo "== 5. Tailscale transport-only + Wi-Fi power save =="
command -v tailscale >/dev/null && sudo tailscale set --accept-dns=false || echo "  tailscale not installed; skipping"
WCON=$(nmcli -t -f NAME,TYPE c show --active 2>/dev/null | awk -F: '$2=="802-11-wireless"{print $1; exit}')
[ -n "$WCON" ] && sudo nmcli c modify "$WCON" wifi.powersave 3 && echo "  Wi-Fi power save persisted on '$WCON'"

echo "== 6. Store region + timezone =="
command -v M5CardputerZero-AppStore >/dev/null && M5CardputerZero-AppStore --set-region default || true
sudo timedatectl set-timezone Europe/Belgrade || true

echo "== 7. Logs to RAM (journald volatile) =="
sudo install -m 0644 "$HERE/etc/systemd/journald.conf.d/volatile.conf" /etc/systemd/journald.conf.d/volatile.conf
sudo systemctl restart systemd-journald
sudo rm -rf /var/log/journal

echo "== 8. VM tuning + flash-wear trims =="
sudo install -m 0644 "$HERE/etc/sysctl.d/50-cardputer.conf" /etc/sysctl.d/50-cardputer.conf
sudo sysctl --system >/dev/null 2>&1
sudo sed -i -E 's/(ext4[[:space:]]+)defaults,noatime/\1defaults,noatime,commit=60/' /etc/fstab   # batch fs-journal writes
sudo mount -o remount,commit=60 / 2>/dev/null || true
grep -qE '[[:space:]]/tmp[[:space:]]' /etc/fstab || echo 'tmpfs /tmp tmpfs defaults,noatime,nosuid,nodev,size=32M 0 0' | sudo tee -a /etc/fstab >/dev/null
sudo systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1 || true

echo "== 9. CPU governor (schedutil) + USB autosuspend, persistent =="
sudo install -m 0755 "$HERE/usr/local/bin/power-tuning" /usr/local/bin/power-tuning
sudo install -m 0644 "$HERE/etc/systemd/system/power-tuning.service" /etc/systemd/system/power-tuning.service
sudo systemctl daemon-reload
sudo systemctl enable --now power-tuning.service
echo "  governor now: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"

echo "== 10. Boot speed: kill the first-boot wizard hang =="
# userconfig.service runs `whiptail "Please enter new username"` on a device with
# no interactive console -> it hangs FOREVER, and multi-user.target + graphical
# .target are ordered after it, so systemd reports 'boot not finished' for MINUTES.
# The device is already provisioned (user exists), so the wizard is pointless. This
# is THE boot fix: 'never finishes' -> ~25s to graphical.target.
sudo systemctl disable userconfig.service 2>/dev/null || true
sudo systemctl mask userconfig.service
sudo pkill -f userconf-service 2>/dev/null || true   # clear a live hang right now
# rp1-test: a one-shot RP1 I/O self-test; disposable on a configured device (~0.6s).
sudo systemctl disable rp1-test.service 2>/dev/null || true
echo "  userconfig: $(systemctl is-enabled userconfig.service 2>/dev/null)"
# !!! DO NOT disable cloud-init !!! On this image cloud-init OWNS the wifi
# auto-connect at boot (its cloud-init-network stage). Disabling it (or touching
# /etc/cloud/cloud-init.disabled) leaves the device with NO network on boot --
# `nmcli con up <wifi>` won't save you (the profile mis-binds to eth0). Learned
# the hard way: it cost a lockout + a manual on-device recovery + reboot.

# !!! SWAP IS DELIBERATELY NOT TOUCHED !!!
# The stock image uses the `rpi-swap` package, which manages a *coordinated* swap
# chain: zram0 (primary, ~50% RAM, priority 100) PLUS the /var/swap file as overflow,
# wired together via generated units (dev-zram0.swap). It already IS "zram primary +
# file overflow". Do NOT:
#   - add /var/swap (or any swap) to /etc/fstab  -> creates a conflicting var-swap.swap
#     unit that breaks rpi-swap's dependency chain and takes zram0 DOWN (disksize 0).
#   - drop a zram-generator.conf(.d) override     -> same result, zram ends up disabled.
# The correct zram tunings live in sysctl (swappiness=100, page-cluster=0); leave the
# rest to rpi-swap. This cost an evening of reboots to learn — don't re-break it.
#
# Bluetooth: not disabled here — hard-disabling removes org.bluez from D-Bus and breaks
# the launcher's on-screen Bluetooth menu. Power the radio off from Settings -> Bluetooth
# when idle instead.

echo
echo "Done. Rebooting for the gpu_mem change..."
sudo systemctl reboot
