# QEMU sandbox for the CardputerZero image

Boot the **stock M5 image** in QEMU so you can break and re-break the boot/systemd
config (userconfig, cloud-init, service ordering) with **zero device risk** — no
lockouts, no reflashes, snapshot and retry freely.

```bash
./setup.sh ~/Downloads/2026-11-19-cardputerzero-trixie-arm64.img.xz   # build inputs
./run-vm.sh                                                           # boot it
# serial console = this terminal; SSH: ssh -p 5555 pi@localhost
```

`setup.sh`/`run-vm.sh` are self-contained; they need only userspace tools
(`qemu-system-aarch64`, `xz`, `debugfs`, `dpkg-deb`, `cpio`, `curl`) — **no sudo,
no loop-mounting.** Build artifacts (`vm.img`, `cloud-vmlinuz`, `myinitrd.gz`) are
large and git-ignored.

## How it works (and why it's fiddly)

The stock **Pi kernel** (`kernel8.img`, `6.18.39+rpt`) does **not** boot in QEMU:

- `-machine raspi3b` (the Pi-3-class machine) silently fails to start this kernel.
- `-machine virt` boots the kernel fine, but it then can't find any disk — its
  storage drivers are **built-in Pi-hardware** ones (mmc/sdhost, dwc2-usb); it has
  **no virtio/nvme/usb-xhci/scsi at all** (checked `modules.dep`: only vsock-virtio).

So instead we boot the image's **rootfs** with a generic Debian **cloud** arm64
kernel. The kernel is irrelevant for optimizing *systemd services* — the userspace
(the thing we're tuning) is byte-identical. The cloud kernel has `virtio_blk=m`
but `virtio_pci`/`ext4` built-in, so a **one-module initrd** (load `virtio_blk`,
mount `/dev/vda2`, `switch_root`) is all it takes.

`setup.sh` also does three **offline** edits to the rootfs via `debugfs` (no mount):

1. **fstab** → keep only `proc` + root. The image's `/boot/firmware` (vfat) and the
   `rpi-swap` zram chain don't exist in the VM; left in, they fail `local-fs.target`
   and the boot drops to **emergency mode** (and root is locked, so you're stuck).
2. **SSH key** for user `pi` (uid 1000) with correct ownership/perms.
3. **sshd** `UseDNS no` (the SLIRP client IP has no PTR record).

## Status / caveats

- ✅ **Boots the real image** to a login prompt — genuine systemd + cloud-init,
  "Detected virtualization qemu … Hostname cardputerzero … first boot". The exact
  boot sequence we optimize (userconfig, cloud-init, the user-session/network gate)
  runs here faithfully.
- ⚠️ **x86 host = full TCG emulation** (no KVM for aarch64-on-x86): boot takes
  ~2–3 min and **sshd can stall pre-banner** under the emulation load. Interactive
  **serial login works**; scripted SSH is flaky *on an x86 host*. On an **arm64
  host with KVM** (`-enable-kvm -cpu host`) it's near-native and SSH is snappy.
- The stock default user is **pi** (uid 1000); `userconfig` renames it on first
  real boot. Root is locked in the stock image.

## What it's for

Iterating on the boot optimizations in [`../README.md`](../README.md) §8 without
touching the hardware — e.g. reproduce the `userconfig` wizard hang, try a
`systemd-user-sessions`/`user@1000` decouple, measure with `systemd-analyze`,
`systemctl reboot`, repeat. Break it as hard as you like; `./setup.sh` rebuilds a
pristine image in a minute.
