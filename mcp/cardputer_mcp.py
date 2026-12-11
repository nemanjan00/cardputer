#!/usr/bin/env -S uv run --quiet
# /// script
# requires-python = ">=3.10"
# dependencies = ["mcp>=1.2,<2"]
# ///
"""
Cardputer MCP — control an M5Stack CardputerZero over SSH.

Primitives (all verified against the stock M5 image):
  * screenshot : ffmpeg grabs /dev/fb0 (320x170 RGB565) -> PNG on stdout
  * keys       : write input_event structs to /dev/input/event3 (the tca8418
                 keyboard). The kernel's evdev_write -> input_inject_event
                 propagates to ALL readers, including the launcher. No uinput,
                 no daemon, no sudo (device user is in group `input`), physical
                 keyboard untouched.
  * list/logs  : dpkg / journalctl
  * install    : scp/curl a .deb and `apt install ./x.deb`

Everything device-side is sent inline over SSH, so nothing is installed on the
Cardputer — a reflash cannot break this MCP.

Config via env:
  CARDPUTER_HOST       default 100.74.228.125
  CARDPUTER_USER       default nemanjan00
  CARDPUTER_SSH_OPTS   extra ssh options (space separated)
  CARDPUTER_SUDO_PASS  sudo password for install_deb (unset by default; stock M5 pw is pi)
"""
import os, subprocess, shlex
from mcp.server.fastmcp import FastMCP, Image

HOST = os.environ.get("CARDPUTER_HOST", "100.74.228.125")
USER = os.environ.get("CARDPUTER_USER", "nemanjan00")
# No default — install_deb needs sudo; set CARDPUTER_SUDO_PASS in the MCP
# registration env (the stock M5 password is "pi"). Kept out of source so this
# file is safe to publish.
SUDO_PASS = os.environ.get("CARDPUTER_SUDO_PASS", "")
SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
       *shlex.split(os.environ.get("CARDPUTER_SSH_OPTS", "")),
       f"{USER}@{HOST}"]
EVNODE = "/dev/input/event3"  # tca8418c keyboard

mcp = FastMCP("cardputer")

# ---- evdev key map (friendly name -> linux keycode) ----
KEYCODES = {
    "esc": 1, "back": 1, "enter": 28, "ok": 28, "return": 28,
    "space": 57, "tab": 15, "backspace": 14, "delete": 111,
    "up": 103, "down": 108, "left": 105, "right": 106,
    "fn": 464, "shift": 42, "ctrl": 29, "alt": 56,
    "minus": 12, "equal": 13, "dot": 52, "comma": 51, "slash": 53,
    "semicolon": 39, "apostrophe": 40, "grave": 41, "backslash": 43,
    "leftbrace": 26, "rightbrace": 27,
}
for _i, _c in enumerate("1234567890"):
    KEYCODES[_c] = 2 + _i
_LETTER = [30,48,46,32,18,33,34,35,23,36,37,38,50,49,24,25,16,19,31,20,22,47,17,45,21,44]
for _i, _c in enumerate("abcdefghijklmnopqrstuvwxyz"):
    KEYCODES[_c] = _LETTER[_i]

# shared device-side preamble: open the keyboard node, and if the panel has
# idle-blanked (backlight brightness 0) tap SHIFT first so the real keys land
# on a lit, redrawn screen (SHIFT is a modifier -> no navigation side effect).
_PREAMBLE = r"""
import os,struct,sys,time
EV=%r
fd=os.open(EV,os.O_WRONLY)
def ev(t,c,v): os.write(fd,struct.pack('@llHHi',0,0,t,c,v))
def wake():
    try: b=int(open('/sys/class/backlight/backlight/brightness').read())
    except Exception: b=100
    if b==0:
        ev(1,42,1); ev(0,0,0); time.sleep(0.04); ev(1,42,0); ev(0,0,0); time.sleep(0.5)
""" % EVNODE

# injector: reads codes from argv, taps each (down,syn,up,syn)
_INJECT = _PREAMBLE + r"""
wake()
for a in sys.argv[1:]:
    c=int(a); ev(1,c,1); ev(0,0,0); time.sleep(0.04); ev(1,c,0); ev(0,0,0); time.sleep(0.22)
os.close(fd)
"""

# hold one key with autorepeat for N seconds (used for the 3s ESC->home gesture)
_HOLD = _PREAMBLE + r"""
code=int(sys.argv[1]); dur=float(sys.argv[2])
ev(1,code,1); ev(0,0,0); t0=time.time()
while time.time()-t0<dur: ev(1,code,2); ev(0,0,0); time.sleep(0.09)
ev(1,code,0); ev(0,0,0); os.close(fd)
"""

# screenshot: wake if blanked, then pipe one PNG frame to stdout
_WAKE_1LINER = (
    'import os,struct,time;'
    'fd=os.open("' + EVNODE + '",os.O_WRONLY);'
    'w=lambda t,c,v:os.write(fd,struct.pack("@llHHi",0,0,t,c,v));'
    'w(1,42,1);w(0,0,0);time.sleep(0.04);w(1,42,0);w(0,0,0);os.close(fd)'
)
_SHOT_SH = (
    'b=$(cat /sys/class/backlight/backlight/brightness 2>/dev/null||echo 100); '
    '[ "$b" = 0 ] && { python3 -c \'' + _WAKE_1LINER + '\'; sleep 0.5; }; '
    'ffmpeg -hide_banner -loglevel error -f fbdev -i /dev/fb0 '
    '-frames:v 1 -f image2pipe -vcodec png -'
)


def _clean(s: str) -> str:
    """Drop the stock RPi 'SSH may not work...' banner lines from output."""
    bad = ("SSH may not work until a valid user", "rptl.io/newuser")
    lines = [ln for ln in s.splitlines() if not any(b in ln for b in bad)]
    return "\n".join(lines).strip()


def _sh(script, timeout=120):
    """Run a bash script on the device. The login shell is fish, so pipe the
    script to `bash -s` over stdin — bash-syntax works and there's no remote
    quoting to get wrong."""
    return subprocess.run(SSH + ["bash", "-s"], input=script,
                          capture_output=True, text=True, timeout=timeout)


def _grab_png() -> bytes:
    r = subprocess.run(SSH + ["bash", "-s"], input=_SHOT_SH.encode(),
                       capture_output=True, timeout=40)
    if not r.stdout:
        raise RuntimeError("screenshot failed: " +
                           _clean(r.stderr.decode(errors="replace"))[:300])
    return r.stdout


@mcp.tool()
def screenshot():
    """Capture the Cardputer's screen (320x170) as a PNG."""
    return Image(data=_grab_png(), format="png")


@mcp.tool()
def press(keys: str, shoot: bool = True):
    """Tap one or more keys on the Cardputer, in order.

    keys: space-separated key names, e.g. "right right enter" or "esc".
    Names: up down left right enter(ok) esc(back) tab space backspace delete,
    letters a-z, digits 0-9, or a raw evdev keycode number.
    Returns a screenshot afterwards unless shoot=False.
    """
    codes = []
    for tok in keys.split():
        t = tok.lower()
        if t in KEYCODES:
            codes.append(str(KEYCODES[t]))
        elif t.isdigit() and len(tok) > 1:   # raw keycode (multi-digit)
            codes.append(t)
        elif t in "0123456789":
            codes.append(str(KEYCODES[t]))
        else:
            return f"unknown key: {tok}"
    r = subprocess.run(SSH + ["python3", "-", *codes],
                       input=_INJECT.encode(), capture_output=True, timeout=60)
    if r.returncode != 0:
        return "inject failed: " + _clean(r.stderr.decode(errors="replace"))[:300]
    if shoot:
        return Image(data=_grab_png(), format="png")
    return f"pressed: {keys}"


@mcp.tool()
def home(shoot: bool = True):
    """Force the launcher to its home screen (holds ESC ~3.6s, the built-in
    'ESC held 3000ms -> home' gesture). The reliable way back from any app."""
    r = subprocess.run(SSH + ["python3", "-", "1", "3.6"],
                       input=_HOLD.encode(), capture_output=True, timeout=30)
    if r.returncode != 0:
        return "home failed: " + _clean(r.stderr.decode(errors="replace"))[:300]
    return Image(data=_grab_png(), format="png") if shoot else "home"


@mcp.tool()
def unlock(shoot: bool = True):
    """Unlock the screen after it idle-locks (wakes the backlight, then the
    TAB->ENTER gesture). Only needed when a screenshot shows the aurora lock
    screen ('Press TAB to unlock'); harmless to skip during active use. Do NOT
    use on the home carousel — TAB/ENTER there navigate instead."""
    return press("tab enter", shoot=shoot)


@mcp.tool()
def type_text(text: str, enter: bool = False, shoot: bool = True):
    """Type a literal string (maps chars to keystrokes, shift for uppercase/
    symbols). Optionally press Enter after. For text fields inside apps."""
    pairs = {'!':'1','@':'2','#':'3','$':'4','%':'5','^':'6','&':'7','*':'8',
             '(':'9',')':'0','_':'minus','+':'equal','{':'leftbrace',
             '}':'rightbrace','|':'backslash',':':'semicolon','"':'apostrophe',
             '<':'comma','>':'dot','?':'slash','~':'grave'}
    codes = []
    SHIFT = KEYCODES["shift"]
    for ch in text:
        shift = ch.isupper() or ch in pairs
        base = ch.lower()
        if ch in pairs: base = pairs[ch]
        elif ch == ' ': base = 'space'
        elif ch == '.': base = 'dot'
        elif ch == ',': base = 'comma'
        elif ch == '/': base = 'slash'
        elif ch == '-': base = 'minus'
        if base not in KEYCODES:
            return f"cannot type character: {ch!r}"
        # encode as "shift:code" or "code"; use a dedicated injector below
        codes.append((SHIFT if shift else 0, KEYCODES[base]))
    script = _PREAMBLE + r"""
wake()
for a in sys.argv[1:]:
    m,c=a.split(':'); m=int(m); c=int(c)
    if m: ev(1,m,1); ev(0,0,0)
    ev(1,c,1); ev(0,0,0); time.sleep(0.02); ev(1,c,0); ev(0,0,0)
    if m: ev(1,m,0); ev(0,0,0)
    time.sleep(0.05)
os.close(fd)
"""
    args = [f"{m}:{c}" for m, c in codes]
    if enter:
        args.append(f"0:{KEYCODES['enter']}")
    r = subprocess.run(SSH + ["python3", "-", *args],
                       input=script.encode(), capture_output=True, timeout=60)
    if r.returncode != 0:
        return "type failed: " + _clean(r.stderr.decode(errors="replace"))[:300]
    return Image(data=_grab_png(), format="png") if shoot else f"typed: {text}"


@mcp.tool()
def list_apps() -> str:
    """List installed Cardputer/M5 apps and their versions (dpkg)."""
    r = _sh("dpkg-query -W -f='${Package}\\t${Version}\\t${Status}\\n' "
              "'m5cardputerzero-*' 'applaunch' 'camera' 'rfid' 'subghz' "
              "'tailzero' 'zerotube' 'factorytest' 2>/dev/null | "
              "grep 'install ok installed' | awk -F'\\t' '{print $1\"  \"$2}'")
    return _clean(r.stdout) or _clean(r.stderr) or "(no apps found)"


@mcp.tool()
def logs(unit: str = "APPLaunch", lines: int = 50, user: bool = True) -> str:
    """Read journald logs. unit defaults to the launcher (APPLaunch, a user
    service). Set user=False for a system unit. Use unit='*' for the whole
    journal."""
    scope = "--user " if user else ""
    sel = "" if unit in ("*", "", "all") else f"-u {shlex.quote(unit)} "
    r = _sh(f"journalctl {scope}{sel}-n {int(lines)} --no-pager 2>&1")
    return _clean(r.stdout) or "(no log output)"


@mcp.tool()
def install_deb(source: str, reinstall: bool = False) -> str:
    """Install a .deb onto the Cardputer. source is a local file path (scp'd)
    or an http(s) URL (fetched on the device). Uses apt so dependencies
    resolve."""
    if not SUDO_PASS:
        return "install_deb needs sudo: set CARDPUTER_SUDO_PASS in the MCP env."
    flags = "--reinstall " if reinstall else ""
    if source.startswith(("http://", "https://")):
        fetch = (f"cd /tmp && rm -f pkg.deb && curl -fL -o pkg.deb {shlex.quote(source)}")
        target = "/tmp/pkg.deb"
    else:
        if not os.path.isfile(source):
            return f"local file not found: {source}"
        scp = subprocess.run(["scp", "-o", "BatchMode=yes", source,
                              f"{USER}@{HOST}:/tmp/pkg.deb"],
                             capture_output=True, text=True, timeout=120)
        if scp.returncode != 0:
            return "scp failed: " + scp.stderr[:300]
        fetch = "true"
        target = "/tmp/pkg.deb"
    cmd = (f"{fetch} && echo {shlex.quote(SUDO_PASS)} | sudo -S -p '' "
           f"apt-get install -y {flags}{target} 2>&1 | tail -30")
    r = _sh(cmd, timeout=300)
    return _clean(r.stdout) or _clean(r.stderr) or "(no output)"


@mcp.tool()
def exec(command: str, timeout: int = 60) -> str:
    """Run an arbitrary shell command on the Cardputer over SSH and return its
    combined output. The escape hatch — it's a real Linux box."""
    r = _sh(command, timeout=timeout)
    err = _clean(r.stderr or "")
    out = _clean(r.stdout or "") + (("\n[stderr] " + err) if err else "")
    return out.strip() or f"(exit {r.returncode}, no output)"


if __name__ == "__main__":
    mcp.run()
