#!/bin/bash
# Build a QEMU-bootable sandbox from the stock CardputerZero image, so you can
# break and re-break the boot/systemd config with ZERO device risk.
#
# Why this is non-trivial: the stock Pi kernel (kernel8.img, 6.18.39+rpt) will
# NOT boot in QEMU — `raspi3b` mismatches it, and `-machine virt` boots the kernel
# but it has no driver for any disk virt offers (its storage drivers are built-in
# Pi-hardware ones: mmc/dwc2; virtio/nvme/usb/scsi are absent). So we boot the
# image's ROOTFS with a generic Debian *cloud* arm64 kernel (virtio-blk=m) plus a
# one-module initrd that loads virtio_blk and switch_roots into it. The kernel is
# irrelevant for optimizing systemd services — the userspace is identical.
#
# Usage: ./setup.sh /path/to/2026-11-19-cardputerzero-trixie-arm64.img.xz
# Produces, in ./ :  vm.img  cloud-vmlinuz  myinitrd.gz   (then run ./run-vm.sh)
set -euo pipefail
IMGXZ="${1:?usage: setup.sh IMAGE.img.xz}"
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"

echo "== 1. decompress image =="
xz -dc "$IMGXZ" > cardputer.img
# partition 2 (ext4 rootfs) starts at sector 1064960 = 520 MiB
ROOT_OFF_MiB=520

echo "== 2. extract rootfs partition (for offline edits via debugfs, no sudo) =="
dd if=cardputer.img of=root.ext4 bs=1M skip=$ROOT_OFF_MiB status=none

echo "== 3. download Debian trixie CLOUD arm64 kernel (virtio built-in-ish) =="
DEB=$(curl -s https://deb.debian.org/debian/dists/trixie/main/binary-arm64/Packages.xz | xz -dc \
  | awk '/^Package: linux-image-[0-9].*-cloud-arm64$/{p=1} p&&/^Filename:/{print $2; exit}')
curl -s -o cloudk.deb "https://deb.debian.org/debian/$DEB"; dpkg-deb -x cloudk.deb kdeb
cp "$(find kdeb/boot -name 'vmlinuz-*')" cloud-vmlinuz
KV=$(basename "$(find kdeb -maxdepth 3 -name 'virtio_blk.ko*')" | sed 's/.*modules.//' ) # noop; KV below
MODDIR=$(dirname "$(find kdeb -name 'virtio_blk.ko*')")

echo "== 4. static aarch64 busybox (for the initrd /init) =="
BBDEB=$(curl -s https://deb.debian.org/debian/dists/trixie/main/binary-arm64/Packages.xz | xz -dc \
  | awk '/^Package: busybox-static$/{p=1} p&&/^Filename:/{print $2; exit}')
curl -s -o bbs.deb "https://deb.debian.org/debian/$BBDEB"; dpkg-deb -x bbs.deb bbs

echo "== 5. build one-module initrd (load virtio_blk, mount vda2, switch_root) =="
rm -rf irdbuild; mkdir -p irdbuild/bin
cp bbs/usr/bin/busybox irdbuild/bin/busybox
xz -dc "$MODDIR/virtio_blk.ko.xz" > irdbuild/virtio_blk.ko
cat > irdbuild/init <<'INIT'
#!/bin/busybox sh
BB=/bin/busybox
$BB mkdir -p /proc /sys /dev /newroot
$BB mount -t proc proc /proc; $BB mount -t sysfs sysfs /sys; $BB mount -t devtmpfs devtmpfs /dev
$BB insmod /virtio_blk.ko
i=0; while [ ! -b /dev/vda2 ] && [ $i -lt 100 ]; do $BB sleep 0.1; i=$((i+1)); done
$BB mount -t ext4 -o rw /dev/vda2 /newroot
$BB mount --move /proc /newroot/proc; $BB mount --move /sys /newroot/sys; $BB mount --move /dev /newroot/dev
exec $BB switch_root /newroot /sbin/init
INIT
chmod +x irdbuild/init
( cd irdbuild && find . | cpio -o -H newc 2>/dev/null | gzip ) > myinitrd.gz

echo "== 6. offline image fixups via debugfs (no sudo, no mount) =="
# a) /boot/firmware (vfat) and zram swap don't exist in the VM -> drop them or the
#    boot drops to emergency on local-fs.target. Keep only proc + root.
printf 'proc /proc proc defaults 0 0\nPARTUUID=20575228-02 / ext4 defaults,noatime 0 1\n' > newfstab
# b) inject your SSH key for user pi (uid 1000) with correct ownership/perms.
cp "${PUBKEY:-$HOME/.ssh/id_ed25519.pub}" vmkey.pub 2>/dev/null || cp "$HOME"/.ssh/id_*.pub vmkey.pub
# c) sshd: UseDNS no + allow root (SLIRP client has no PTR).
printf 'UseDNS no\nGSSAPIAuthentication no\nPermitRootLogin yes\n' > vmssh.conf
debugfs -w root.ext4 >/dev/null 2>&1 <<EOF
rm /etc/fstab
write newfstab /etc/fstab
mkdir /home/pi/.ssh
write vmkey.pub /home/pi/.ssh/authorized_keys
set_inode_field /home/pi/.ssh uid 1000
set_inode_field /home/pi/.ssh gid 1000
set_inode_field /home/pi/.ssh mode 040700
set_inode_field /home/pi/.ssh/authorized_keys uid 1000
set_inode_field /home/pi/.ssh/authorized_keys gid 1000
set_inode_field /home/pi/.ssh/authorized_keys mode 0100600
write vmssh.conf /etc/ssh/sshd_config.d/00-vm.conf
quit
EOF

echo "== 7. assemble vm.img (write edited rootfs back into partition 2) =="
cp cardputer.img vm.img
dd if=root.ext4 of=vm.img bs=1M seek=$ROOT_OFF_MiB conv=notrunc status=none

echo "Done. Boot with ./run-vm.sh   (serial console; SSH on localhost:5555 as pi)"
