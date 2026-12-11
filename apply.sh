#!/bin/bash
# Apply CardputerZero optimizations on top of a stock M5 image.
# Idempotent: safe to re-run (e.g. after a reflash). Run as the device user
# (nemanjan00); uses sudo where needed. Reboots at the end for the config.txt change.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
USER_NAME="${SUDO_USER:-$(id -un)}"

echo "== 1. GPU memory: gpu_mem 128 -> 16 (reclaim ~112 MB), keep cma-64 =="
sudo cp /boot/firmware/config.txt "/boot/firmware/config.txt.bak-$(date +%s)"
sudo sed -i 's/^gpu_mem=128/gpu_mem=16/' /boot/firmware/config.txt
sudo sed -i 's/^dtoverlay=vc4-kms-v3d,cma-32/dtoverlay=vc4-kms-v3d,cma-64/' /boot/firmware/config.txt
grep -E '^gpu_mem|vc4-kms-v3d' /boot/firmware/config.txt

echo "== 2. Desktop on HDMI-hotplug (start-only), disable at boot =="
sudo install -m 0755 "$HERE/usr/local/bin/hdmi-desktop-start" /usr/local/bin/hdmi-desktop-start
sudo install -m 0644 "$HERE/etc/systemd/system/hdmi-desktop.service" /etc/systemd/system/hdmi-desktop.service
sudo install -m 0644 "$HERE/etc/udev/rules.d/99-hdmi-desktop.rules" /etc/udev/rules.d/99-hdmi-desktop.rules
sudo systemctl daemon-reload
sudo systemctl enable hdmi-desktop.service
sudo systemctl disable lightdm || true
sudo udevadm control --reload-rules

echo "== 3. Key-only SSH (ensure your key is in ~/.ssh/authorized_keys FIRST) =="
if [ -s "$HOME/.ssh/authorized_keys" ]; then
  sudo install -m 0644 "$HERE/etc/ssh/sshd_config.d/99-no-password.conf" /etc/ssh/sshd_config.d/99-no-password.conf
  sudo systemctl reload ssh || sudo systemctl reload sshd
  sudo sshd -T | grep -iE '^passwordauthentication|^kbdinteractiveauthentication'
else
  echo "  SKIPPED: no ~/.ssh/authorized_keys — add your pubkey first, then re-run, or you'll lock yourself out."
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

echo "== 7. Power tuning (USB autosuspend persistent; schedutil governor via udev) =="
sudo install -m 0755 "$HERE/usr/local/bin/power-tuning" /usr/local/bin/power-tuning
sudo install -m 0644 "$HERE/etc/systemd/system/power-tuning.service" /etc/systemd/system/power-tuning.service
sudo install -m 0644 "$HERE/etc/udev/rules.d/60-cpu-governor.rules" /etc/udev/rules.d/60-cpu-governor.rules
sudo systemctl daemon-reload
sudo systemctl enable --now power-tuning.service
for c in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo schedutil | sudo tee "$c" >/dev/null; done
echo "  governor now: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
# Bluetooth: intentionally NOT disabled here. Hard-disabling saves ~90 mA but removes
# org.bluez from D-Bus and breaks the launcher's on-screen Bluetooth menu. Power it off
# from Settings -> Bluetooth when idle instead (keeps control + most of the saving).

echo "== 10. VM/zram tuning + flash-wear trims (see README; Gh0st-OS-inspired) =="
sudo install -m 0644 "$HERE/etc/sysctl.d/50-cardputer.conf" /etc/sysctl.d/50-cardputer.conf
sudo install -m 0644 "$HERE/etc/systemd/zram-generator.conf.d/50-cardputer.conf" /etc/systemd/zram-generator.conf.d/50-cardputer.conf
sudo sysctl --system >/dev/null 2>&1
sudo sed -i -E 's/(ext4[[:space:]]+)defaults,noatime/\1defaults,noatime,commit=60/' /etc/fstab   # batch fs-journal writes
sudo mount -o remount,commit=60 / 2>/dev/null || true
grep -qE '[[:space:]]/tmp[[:space:]]' /etc/fstab || echo 'tmpfs /tmp tmpfs defaults,noatime,nosuid,nodev,size=32M 0 0' | sudo tee -a /etc/fstab >/dev/null
sudo systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1 || true
echo "  swappiness=$(cat /proc/sys/vm/swappiness) page-cluster=$(cat /proc/sys/vm/page-cluster)"

echo "== 8. SD-write reduction: logs to RAM (journald volatile) =="
sudo install -m 0644 "$HERE/etc/systemd/journald.conf.d/volatile.conf" /etc/systemd/journald.conf.d/volatile.conf
sudo systemctl restart systemd-journald
sudo rm -rf /var/log/journal
echo "  journal now: $(journalctl --header 2>/dev/null | grep -m1 -i 'File path' || echo '/run (RAM)')"
# noatime is already the stock root mount option (verify: findmnt -no OPTIONS /).
# zram + /var/swap overflow set up in sections above. rsyslog is not installed.

echo "== 9. zram primary + /var/swap overflow (stability, see README) =="
SW=/var/swap
[ -f "$SW" ] || { sudo fallocate -l 462M "$SW" 2>/dev/null || sudo dd if=/dev/zero of="$SW" bs=1M count=462; }
sudo chmod 600 "$SW"; sudo swaplabel "$SW" >/dev/null 2>&1 || sudo mkswap "$SW"
grep -q '^/var/swap ' /etc/fstab || echo '/var/swap none swap sw,pri=-2 0 0' | sudo tee -a /etc/fstab >/dev/null
sudo swapon -p -2 "$SW" 2>/dev/null || true

echo
echo "Done. Rebooting for the gpu_mem change..."
sudo systemctl reboot
