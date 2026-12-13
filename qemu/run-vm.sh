#!/bin/bash
# Boot the CardputerZero image sandbox in QEMU (see setup.sh to build the inputs).
# Serial console is this terminal; SSH is forwarded to localhost:5555 (user pi,
# key-based). Ctrl-A X to quit the serial console.
#
# NOTE ON SPEED: on an x86 host this is full TCG emulation of aarch64 (no KVM),
# ~6x slower than the real device — boot takes ~2-3 min and sshd can be sluggish.
# On an arm64 host with /dev/kvm, add `-enable-kvm -cpu host` for near-native speed.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"; cd "$HERE"
exec qemu-system-aarch64 \
  -machine virt -cpu cortex-a53 -smp 2 -m 1536 \
  -kernel cloud-vmlinuz -initrd myinitrd.gz -append "console=ttyAMA0 rw" \
  -drive if=none,id=d,file=vm.img,format=raw -device virtio-blk-pci,drive=d \
  -netdev user,id=n0,hostfwd=tcp::5555-:22 -device virtio-net-pci,netdev=n0 \
  -nographic
