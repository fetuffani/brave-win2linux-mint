#!/usr/bin/env bash
# Migrates a Brave profile (Windows) to Brave Origin on Linux Mint.
# Usage: bash brave-migrate.sh      (in a desktop terminal, WITHOUT sudo)
# The source can be a mounted Windows disk or a copy of the BraveSoftware folder.
set -euo pipefail

REPO=https://github.com/fetuffani/brave-win2linux-mint
DIR="$HOME/brave-win2linux"
LAUNCHER="$HOME/.local/share/brave-migrate.py"
DEST="$HOME/.config/BraveSoftware/Brave-Origin"
RESULT="$HOME/.cache/brave-migrate.result"

[ "$(id -u)" -ne 0 ] || { echo "Run without sudo."; exit 1; }
[ -n "${DISPLAY:-}" ] || { echo "Run from a terminal inside the desktop session."; exit 1; }

echo "== 1/4 Dependencies and Brave Origin"
sudo apt-get update -qq
sudo apt-get -o Dpkg::Use-Pty=0 install -y -qq curl
sudo curl -fsSLo /usr/share/keyrings/brave-browser-archive-keyring.gpg \
  https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg
sudo curl -fsSLo /etc/apt/sources.list.d/brave-browser-release.sources \
  https://brave-browser-apt-release.s3.brave.com/brave-browser.sources
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Use-Pty=0 install -y -qq \
  brave-origin git kdialog python3-cryptography python3-secretstorage

echo "== 2/4 Migration tool"
# Use the copy shipped next to this script (repository or external drive), else download it.
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ ! -d "$DIR/brave_migrate" ]; then
  if [ -d "$HERE/brave_migrate" ]; then mkdir -p "$DIR"; cp -r "$HERE/brave_migrate" "$DIR/"
  elif [ -d "$HERE/brave-win2linux/brave_migrate" ]; then mkdir -p "$DIR"; cp -r "$HERE/brave-win2linux/brave_migrate" "$DIR/"
  else git clone -q "$REPO" "$DIR"; fi
fi

mkdir -p "$(dirname "$LAUNCHER")"
cat > "$LAUNCHER" <<'PY'
"""Runs the brave-win2linux wizard with Linux Mint workarounds and a full verification."""
import json, os, shutil, sqlite3, sys, threading
from pathlib import Path

sys.path.insert(0, os.path.expanduser("~/brave-win2linux"))
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from brave_migrate.core import keyring_v11 as k, fsutil, convert
from brave_migrate.ui import cli

RESULT = os.path.expanduser("~/.cache/brave-migrate.result")
PREFS = ("Preferences", "Secure Preferences")

# Cinnamon: Brave uses the Secret Service; KWallet (pulled in by kdialog) gets in the way.
def _no_kwallet():
    raise k._BackendUnavailable("KWallet ignored")
k.v11_key_from_kwallet = _no_kwallet

# ---- progress bar -----------------------------------------------------------
_copy = fsutil.copytree_filtered

def _size(folder, skip=()):
    total = 0
    for root, dirs, files in os.walk(folder):
        dirs[:] = [d for d in dirs if d not in skip]
        for name in files:
            if name not in skip:
                try:
                    total += os.lstat(os.path.join(root, name)).st_size
                except OSError:
                    pass
    return total

def _bar(done, total):
    frac = min(done / total, 1.0) if total else 1.0
    full = int(frac * 30)
    print("\r[%s%s] %3d%%  %d of %d MB " % ("#" * full, "-" * (30 - full), frac * 100,
          done >> 20, total >> 20), end="", flush=True)

def _copy_with_bar(src, dst, skip):
    print("Measuring the profile size (this can take a while)...", flush=True)
    total = _size(src, skip)
    stop = threading.Event()
    def watch():
        while not stop.wait(1):
            _bar(_size(dst), total)
    t = threading.Thread(target=watch, daemon=True)
    t.start()
    try:
        _copy(src, dst, skip)
    finally:
        stop.set()
        t.join()
    _bar(_size(dst), total)
    print("\nCopy finished. Re-encrypting...", flush=True)

fsutil.copytree_filtered = _copy_with_bar

# ---- extension fixes --------------------------------------------------------
def _settings(profile, name):
    path = profile / name
    if not path.exists():
        return {}, {}
    cfg = json.loads(path.read_text(encoding="utf-8"))
    return cfg, cfg.get("extensions", {}).get("settings", {})

def _reasons(entry):
    r = entry.get("disable_reasons") or []
    if isinstance(r, int):  # old format: bit mask
        r = [1 << b for b in range(r.bit_length()) if r >> b & 1]
    return r

def fix_extensions(src, dst):
    """The tool keeps Windows paths ("id\\version"): Brave cannot find the folders and DELETES
    them on start. It also skips ScriptCache (extension background code). Fix both."""
    if (src / "Extensions").is_dir():
        shutil.copytree(src / "Extensions", dst / "Extensions", dirs_exist_ok=True)
        fsutil.normalize_perms(dst / "Extensions")
    for part in ("Database", "ScriptCache"):
        a, b = src / "Service Worker" / part, dst / "Service Worker" / part
        if a.is_dir():
            shutil.rmtree(b, ignore_errors=True)
            shutil.copytree(a, b)
            fsutil.normalize_perms(b)
    before = {}
    for name in PREFS:
        for i, v in _settings(src, name)[1].items():
            before.setdefault(i, []).extend(_reasons(v))
    for name in PREFS:
        cfg, settings = _settings(dst, name)
        if not cfg:
            continue
        for i, v in settings.items():
            p = v.get("path", "")
            if "\\" in p and ":" not in p:
                v["path"] = p.replace("\\", "/")
            # 1024 = "corrupted": clear it only if it was not set on Windows
            if 1024 in _reasons(v) and 1024 not in before.get(i, []):
                v["disable_reasons"] = [r for r in _reasons(v) if r != 1024]
        (dst / name).write_text(json.dumps(cfg), encoding="utf-8")

# ---- verification (runs before Brave is ever started) -----------------------
def _rows(db, sql):
    if not db.exists():
        return []
    con = fsutil.connect_ro(db)
    try:
        return con.execute(sql).fetchall()
    finally:
        con.close()

def _decrypts(blob, key):
    dec = Cipher(algorithms.AES(key), modes.CBC(k.V11_IV)).decryptor()
    try:
        plain = dec.update(blob[3:]) + dec.finalize()
    except ValueError:
        return False
    n = plain[-1] if plain else 0
    return 1 <= n <= 16 and plain.endswith(bytes([n]) * n)

def _check_secrets(src_db, dst_db, table, column, key):
    sql = "SELECT %s FROM %s" % (column, table)
    a = [bytes(r[0] or b"") for r in _rows(src_db, sql)]
    b = [bytes(r[0] or b"") for r in _rows(dst_db, sql)]
    windows = sum(x[:3] in (b"v10", b"v20") for x in a)
    good = sum(x[:3] == b"v11" and _decrypts(x, key) for x in b)
    ok = len(a) == len(b) and good == windows
    return ok, "%d of %d rows, %d of %d secrets decrypt on Linux" % (len(b), len(a), good, windows)

def _check_files(src, dst, subdirs):
    total, bad = 0, []
    for sub in subdirs:
        for root, _dirs, files in os.walk(src / sub):
            for name in files:
                a = Path(root) / name
                b = dst / a.relative_to(src)
                total += 1
                if not b.is_file() or b.stat().st_size != a.stat().st_size:
                    bad.append(str(a.relative_to(src)))
    return not bad, "%d of %d files" % (total - len(bad), total)

def _check_paths(src, dst):
    total, bad = 0, []
    for name in PREFS:
        for i, v in _settings(dst, name)[1].items():
            p = v.get("path", "")
            if not p or p.startswith("/") or ":" in p or v.get("location") in (5, 10):
                continue
            if not (src / "Extensions" / p.replace("\\", "/") / "manifest.json").is_file():
                continue
            total += 1
            if "\\" in p or not (dst / "Extensions" / p / "manifest.json").is_file():
                bad.append(i)
    return not bad, "%d of %d extensions can be loaded" % (total - len(bad), total)

def _count_bookmarks(profile):
    path = profile / "Bookmarks"
    if not path.exists():
        return 0
    stack = list(json.loads(path.read_text(encoding="utf-8")).get("roots", {}).values())
    n = 0
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            n += node.get("type") == "url"
            stack.extend(node.get("children", []))
    return n

def verify(src, dst):
    print("\nVerifying the migrated profile...", flush=True)
    key = k.read_v11_key()
    src_ck, dst_ck = convert.find_cookie_db(src), convert.find_cookie_db(dst)
    results = []
    def check(label, fn):
        try:
            ok, detail = fn()
        except Exception as e:
            ok, detail = False, "could not check: %s" % e
        results.append(ok)
        print("  [%s] %-26s %s" % (" OK " if ok else "FAIL", label, detail), flush=True)
    if src_ck:
        check("Cookies", lambda: _check_secrets(src / src_ck, dst / (dst_ck or src_ck),
                                                "cookies", "encrypted_value", key))
    if (src / "Login Data").exists():
        check("Saved passwords", lambda: _check_secrets(src / "Login Data", dst / "Login Data",
                                                        "logins", "password_value", key))
    check("Bookmarks", lambda: (_count_bookmarks(src) == _count_bookmarks(dst),
          "%d of %d" % (_count_bookmarks(dst), _count_bookmarks(src))))
    def history():
        a, b = (_rows(p / "History", "SELECT count(*) FROM urls") for p in (src, dst))
        return a == b, "%d of %d URLs" % (b[0][0] if b else 0, a[0][0] if a else 0)
    check("History", history)
    check("Open tabs (sessions)", lambda: _check_files(src, dst, ["Sessions"]))
    check("Extension paths", lambda: _check_paths(src, dst))
    check("Extension files", lambda: _check_files(src, dst, ["Extensions"]))
    check("Extension background code", lambda: _check_files(src, dst,
          ["Service Worker/Database", "Service Worker/ScriptCache"]))
    def data():
        subs = ["Local Extension Settings", "Sync Extension Settings"]
        subs += ["IndexedDB/" + p.name for p in (src / "IndexedDB").glob("chrome-extension_*")]
        return _check_files(src, dst, subs)
    check("Extension settings/data", data)
    with open(RESULT, "a") as f:
        f.write("OK\n" if all(results) else "FAIL\n")
    return all(results)

_migrate = convert.migrate_profile

def _migrate_fix_verify(src_profile, dst_profile, *a, **kw):
    backup = _migrate(src_profile, dst_profile, *a, **kw)
    src, dst = Path(src_profile), Path(dst_profile)
    fix_extensions(src, dst)
    verify(src, dst)
    return backup

convert.migrate_profile = _migrate_fix_verify

if __name__ == "__main__":
    sys.exit(cli.main(["--gui"]))
PY

echo "== 3/4 Destination profile"
# Mounted NTFS partitions become read-only.
{ findmnt -rn -t fuseblk,ntfs,ntfs3 -o TARGET || true; } | while read -r m; do
  m=$(printf '%b' "$m")
  sudo mount -o remount,ro "$m" && echo "read-only: $m"
done

if [ ! -f "$DEST/Default/Preferences" ]; then
  kdialog --msgbox "Brave Origin will open now.\nAccept 'Proceed with Origin for free on Linux', create the keyring password if asked, then CLOSE Brave."
  brave-origin >/dev/null 2>&1 || true
fi
while pgrep -u "$(id -u)" -f 'brave-origin/brave' >/dev/null; do
  echo "waiting for Brave Origin to close..."; sleep 3
done

echo "== 4/4 Migration wizard"
mkdir -p "$HOME/.cache"; rm -f "$RESULT"
python3 "$LAUNCHER" || true

if [ ! -f "$RESULT" ]; then
  echo "No profile was migrated."; exit 1
elif grep -q FAIL "$RESULT"; then
  echo "WARNING: some checks FAILED (see above). Do NOT open Brave yet: it deletes extension folders it cannot find."
  exit 1
fi
echo "All checks passed. Starting Brave Origin..."
setsid -f brave-origin >/dev/null 2>&1
