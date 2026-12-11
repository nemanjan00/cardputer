# Cardputer MCP

An MCP server that lets Claude drive an **M5Stack CardputerZero** over SSH —
screenshots, keystrokes, app listing/installing, logs, and a raw exec hatch.

It is **fully self-contained**: every device-side action is sent inline over
SSH, nothing is installed on the Cardputer, so a reflash can't break it. Point
it at a new box and it just works.

## Tools

| Tool | What |
|---|---|
| `screenshot` | Grab `/dev/fb0` (320×170) → PNG. Wakes the backlight first if idle-blanked. |
| `press(keys)` | Tap keys in order, e.g. `"right right enter"`, `"esc"`. Returns a screenshot. |
| `home` | Hold ESC ~3.6 s → the launcher's built-in "ESC held 3000 ms → home" gesture. |
| `unlock` | After idle-lock (aurora "Press TAB to unlock" screen): wake + TAB→ENTER. |
| `type_text(text)` | Type a literal string (shift for caps/symbols); optional trailing Enter. |
| `list_apps` | Installed M5/Cardputer apps + versions (`dpkg`). |
| `logs(unit,lines)` | `journalctl` — defaults to the launcher (`APPLaunch`, a *user* service). |
| `install_deb(source)` | Install a `.deb` from a local path (scp'd) or an http(s) URL (`apt install`). |
| `exec(command)` | Arbitrary shell command — the escape hatch; it's a real Linux box. |

## How it actually works (the non-obvious bits)

- **Keystrokes = direct evdev injection.** We write `input_event` structs to
  `/dev/input/event3` (the `tca8418c` keyboard). The kernel's `evdev_write` →
  `input_inject_event` propagates them to **every** reader of that node,
  including the launcher. No uinput, no daemon, no symlink games — and the
  physical keyboard keeps working. No sudo either: the device user is in group
  `input`, and the node is `root:input 0660`.
  - *Why not uinput?* The launcher binds **only** to the hardware keyboard by
    its i2c by-path (`platform-3f804000.i2c-event`). A virtual uinput device is
    created (event5) but never discovered/read, so uinput is a dead end here.
- **Screenshots** = `ffmpeg -f fbdev -i /dev/fb0 … -f image2pipe -vcodec png -`
  piped to stdout (no temp file). RGB565 → PNG.
- **Idle behaviour.** After idle the panel blanks (`backlight/brightness` → 0)
  **and** locks. Any key wakes the backlight; the device-side preamble taps
  SHIFT (a modifier, no navigation side-effect) when it sees brightness 0 so
  real keys land on a lit screen. Unlocking is a separate **TAB→ENTER** gesture
  (`unlock`), which must be sent in one quick burst — split across SSH calls it
  re-arms.
- **The login shell is fish** (set during the box's hardening). So every remote
  script is piped to `bash -s` over stdin — bash syntax works and there's no
  remote-quoting to get wrong.

## Run / configure

Launched by Claude Code via `uv run` (PEP-723 inline deps pin `mcp<2`; FastMCP
was renamed in 2.x). Registered at user scope:

```
claude mcp add -s user cardputer \
  --env CARDPUTER_SUDO_PASS=pi \
  -- uv run --quiet --no-project /path/to/public/mcp/cardputer_mcp.py
```

Environment overrides:

| Var | Default | |
|---|---|---|
| `CARDPUTER_HOST` | `100.74.228.125` | the device's (Tailscale) address |
| `CARDPUTER_USER` | `nemanjan00` | |
| `CARDPUTER_SSH_OPTS` | *(none)* | extra ssh options |
| `CARDPUTER_SUDO_PASS` | *(unset)* | required only for `install_deb`; stock M5 password is `pi`. Kept out of source — pass it in the registration env. |
