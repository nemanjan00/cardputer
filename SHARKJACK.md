# Provisioning a Hak5 Shark Jack from the CardputerZero

The trick: use the **CardputerZero as a pocket provisioning host** for a Shark
Jack — plug the implant straight into the Cardputer's Ethernet, configure it in
the field, no laptop. Because the Cardputer is itself reachable over Tailscale/SSH,
you get a clean chain **your box → Cardputer → Shark Jack**, agent-forwarded.

Tested against a **Shark Jack Display** (MediaTek MT7628AN, MIPS, OpenWRT, fw
`1.0.2 Stable`, ~19 MB overlay). Use only on networks/engagements you're
authorized to test.

## Wiring

- Shark Jack switched to **arming mode**, Ethernet cable **straight into the
  Cardputer's Ethernet port** (on this unit that's `eth0`, a Realtek `r8152`
  USB-Ethernet — watch its carrier flap while the Jack boots).
- The Jack is `172.16.24.1`; it serves the host `172.16.24.x`.

## Gotcha #1 — arming-mode DHCP hijacks your default route

In arming mode the Shark Jack runs a DHCP server that hands out a **default
route via 172.16.24.1**. The Cardputer's DHCP client takes it as the lowest-metric
default, so **Tailscale/wifi egress out the dead Jack link** and you lose remote
access to the Cardputer the instant you plug in. Symptom: SSH to the Cardputer
times out; on it, `ip route` shows `default via 172.16.24.1` on top.

**Fix it at the source — on the Shark Jack** (OpenWRT, `/etc/config/dhcp`):

```sh
# A) disable the DHCP server entirely (then set a static IP on the host, below):
uci set dhcp.lan.ignore='1'; uci commit dhcp; /etc/init.d/dnsmasq restart
# ...or B) keep DHCP but stop it advertising a gateway:
uci add_list dhcp.lan.dhcp_option='3'   # option 3 (router), empty = no gateway
uci commit dhcp; /etc/init.d/dnsmasq restart
```

(Recovery if you're already locked out of the Cardputer: on the Cardputer,
`sudo nmcli con modify "<jack-conn>" ipv4.never-default yes ipv4.route-metric 500`
or the blunt `sudo ip route del default via 172.16.24.1`. NetworkManager also
needs a few seconds to re-settle Tailscale after the interface appears — a timed-out
SSH often recovers on the 3rd try.)

## Reach it from the Cardputer

With DHCP disabled (option A), give the Cardputer a static address on the link:

```sh
sudo ip link set eth0 up
sudo ip addr replace 172.16.24.2/24 dev eth0
ping -c2 172.16.24.1      # expect replies once carrier is up
```

Then SSH in. **Default creds are `root` / `hak5shark`** — assume it's on the
default until proven otherwise, and **add your key immediately** (dropbear reads
`/etc/dropbear/authorized_keys`):

```sh
cat ~/.ssh/id_*.pub | ssh ...jack... \
  'cat >> /etc/dropbear/authorized_keys; sort -u -o /etc/dropbear/authorized_keys \
   /etc/dropbear/authorized_keys; chmod 600 /etc/dropbear/authorized_keys'
```

The full agent-forwarded chain (so onward auth works from the Jack too):

```sh
ssh -A nemanjan00@<cardputer> \
  "ssh -A -o StrictHostKeyChecking=no root@172.16.24.1 'id; uname -a'"
```

> ⚠️ A Shark Jack on the **default password** is wide open on any wire it touches.
> Change it (`passwd`) once your key works, so you don't lock yourself out.

## Config layout (Display variant)

The Display is **single-payload + button** (not the 3-switch classic):

| Path | What |
|------|------|
| `/root/payload/payload.txt` | the payload script that runs |
| `/root/config.txt` | device config (network, loot, display/arming behavior) |
| `/root/loot/` | where captured data lands |
| `/root/library/` | stock payloads to crib from |
| `/etc/dropbear/authorized_keys` | your SSH keys |

## Payload hygiene (generic)

Whatever you drop in `/root/payload/payload.txt`, **audit its exfil destination
before arming** — community payloads routinely ship with the *author's* hardcoded
credentials (API tokens, webhook/channel ids, callback hosts). Left in, they send
your results to a stranger. Always swap in your own, treat any shared secret as
burned (it lives in plaintext in the overlay), and confirm its dependencies are
installed (`opkg list-installed`) or the exfil step silently no-ops.

## Why this is the right way

A Shark Jack is normally armed from a laptop. The Cardputer does it from your
pocket, over the same SSH you already use for everything else here — stage the
payload, rotate creds, pull loot, all field-side. The only friction is the
arming-mode DHCP route, which you kill once (above) and forget.
