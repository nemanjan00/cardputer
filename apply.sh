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

echo "== 5. Tailscale transport-only (if installed) =="
command -v tailscale >/dev/null && sudo tailscale set --accept-dns=false || echo "  tailscale not installed; skipping"

echo "== 6. Store region + timezone =="
command -v M5CardputerZero-AppStore >/dev/null && M5CardputerZero-AppStore --set-region default || true
sudo timedatectl set-timezone Europe/Belgrade || true

echo
echo "Done. Rebooting for the gpu_mem change..."
sudo systemctl reboot
