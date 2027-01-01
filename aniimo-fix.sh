#!/usr/bin/env bash
# Aniimo Linux crash fix — automatic installer.
#
# The game crashes ~20s after launch because Wine's rsaenh.dll reports success
# after failing to set up HMAC-SHA256, and the game then hashes with an
# uninitialised context. This points PROV_RSA_FULL at the provider personality
# that actually has SHA-256, inside Aniimo's own Wine prefix. Nothing else on
# your system is touched.
#
# Usage:   bash aniimo-fix.sh            apply the fix
#          bash aniimo-fix.sh --undo     put it back the way it was
set -uo pipefail

APPID=4126040
UNDO=0
[ "${1:-}" = "--undo" ] && UNDO=1

say()  { printf '%s\n' "$*"; }
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33mnote\033[0m %s\n' "$*"; }
die()  { printf '  \033[31mFAIL\033[0m %s\n' "$*" >&2; exit 1; }

# Wine holds the registry in memory and writes system.reg when wineserver
# exits, so the change can land a moment after regedit returns.
wait_for() {   # wait_for <grep-pattern> <seconds>
    local i=0
    local attempts=$(( $2 * 10 ))
    while [ "$i" -lt "$attempts" ]; do
        grep -qF "$1" "$SYSREG" && return 0
        sleep 0.1; i=$((i + 1))
    done
    return 1
}

wait_for_wineserver_exit() {
    local i=0
    while [ "$i" -lt 200 ]; do
        pgrep -x wineserver >/dev/null 2>&1 || return 0
        sleep 0.1; i=$((i + 1))
    done
    return 0
}

say "Aniimo Linux crash fix"
say "======================"

# --- 1. game must not be running -------------------------------------------
if pgrep -f '[A]niimo.exe' >/dev/null 2>&1; then
    die "Aniimo is running. Close it completely, then run this again."
fi
ok "Aniimo is not running"

# --- 2. find the Steam root -------------------------------------------------
STEAM_ROOT=""
for c in "$HOME/.local/share/Steam" "$HOME/.steam/steam" "$HOME/.steam/root" \
         "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam" \
         "$HOME/.var/app/com.valvesoftware.Steam/data/Steam" \
         "$HOME/snap/steam/common/.local/share/Steam"; do
    [ -f "$c/steamapps/libraryfolders.vdf" ] && { STEAM_ROOT="$c"; break; }
done
[ -n "$STEAM_ROOT" ] || die "Could not find your Steam installation."
ok "Steam root: $STEAM_ROOT"

# --- 3. find the prefix, across every Steam library --------------------------
PREFIX_PARENT=""
while read -r lib; do
    [ -d "$lib/steamapps/compatdata/$APPID" ] && { PREFIX_PARENT="$lib/steamapps/compatdata/$APPID"; break; }
done < <(grep -oE '"path"[[:space:]]*"[^"]+"' "$STEAM_ROOT/steamapps/libraryfolders.vdf" \
         | sed -E 's/.*"path"[[:space:]]*"([^"]+)"/\1/')

if [ -z "$PREFIX_PARENT" ]; then
    PREFIX_PARENT=$(find "$HOME" /mnt /run/media -maxdepth 6 -type d -path "*compatdata/$APPID" 2>/dev/null | head -1)
fi
[ -n "$PREFIX_PARENT" ] || die "Could not find Aniimo's Proton prefix. Has the game been run at least once?"
SYSREG="$PREFIX_PARENT/pfx/system.reg"
[ -f "$SYSREG" ] || die "Prefix at $PREFIX_PARENT looks incomplete (no system.reg)."
ok "Prefix: $PREFIX_PARENT"

# --- 4. work out which Proton this prefix uses ------------------------------
# config_info line 2 points inside the Proton build that last touched the prefix.
PROTON=""
if [ -f "$PREFIX_PARENT/config_info" ]; then
    d=$(sed -n '2p' "$PREFIX_PARENT/config_info")
    d=${d%/files/share/fonts/}
    [ -x "$d/proton" ] && PROTON="$d/proton"
fi
if [ -z "$PROTON" ]; then
    # Proton-GE / TKG / CachyOS builds live in compatibilitytools.d, stock ones in common/
    for d in "$STEAM_ROOT/compatibilitytools.d" "$HOME/.steam/root/compatibilitytools.d" \
             "$STEAM_ROOT/steamapps/common"; do
        [ -d "$d" ] || continue
        PROTON=$(find "$d" -maxdepth 2 -name proton -type f 2>/dev/null | head -1)
        [ -n "$PROTON" ] && break
    done
fi
[ -n "$PROTON" ] && ok "Proton: $(basename "$(dirname "$PROTON")")" \
                 || warn "No Proton runner found — will edit the registry directly"

# --- 5. build the .reg ------------------------------------------------------
ALIAS='Microsoft Enhanced RSA and AES Cryptographic Provider (Prototype)'
if [ "$UNDO" = 1 ]; then
    TYPE_VAL="dword:00000018"; NAME_VAL='Microsoft Enhanced Cryptographic Provider v1.0'
    say ""; say "Undoing the fix..."
else
    TYPE_VAL="dword:00000001"; NAME_VAL="$ALIAS"
    say ""; say "Applying the fix..."
fi

REG=$(mktemp --suffix=.reg)
trap 'rm -f "$REG"' EXIT
cat > "$REG" <<EOF
Windows Registry Editor Version 5.00

[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Cryptography\\Defaults\\Provider\\$ALIAS]
"Type"=$TYPE_VAL

[HKEY_LOCAL_MACHINE\\Software\\Microsoft\\Cryptography\\Defaults\\Provider Types\\Type 001]
"Name"="$NAME_VAL"
EOF

# --- 6. back up, then apply --------------------------------------------------
BACKUP="$SYSREG.bak-$(date +%Y%m%d-%H%M%S)"
cp "$SYSREG" "$BACKUP" || die "Could not back up the registry."
ok "Registry backed up: $BACKUP"

EXPECT="\"Name\"=\"$NAME_VAL\""

applied=0
if [ -n "$PROTON" ]; then
    STEAM_COMPAT_DATA_PATH="$PREFIX_PARENT" \
    STEAM_COMPAT_CLIENT_INSTALL_PATH="$STEAM_ROOT" \
    "$PROTON" run regedit "$REG" >/dev/null 2>&1
    if wait_for "$EXPECT" 30; then
        applied=1
    else
        warn "Proton import did not take within 30s"
    fi
fi

if [ "$applied" = 0 ]; then
    command -v python3 >/dev/null 2>&1 || die "Could not apply via Proton, and python3 is not installed for the fallback."
    warn "Editing the registry file directly instead"
    wait_for_wineserver_exit
    python3 - "$SYSREG" "$ALIAS" "$TYPE_VAL" "$NAME_VAL" <<'PY' || die "Direct edit failed. Your backup is intact."
import re, sys
path, alias, typeval, nameval = sys.argv[1:5]
text = open(path, encoding="utf-8", errors="surrogateescape").read()
dword = '"Type"=' + typeval.replace("dword:", "dword:")

def patch(section_re, key, value, text):
    m = re.search(section_re, text, re.M)
    if not m:
        return text, False
    start = m.end()
    end = text.find("\n[", start)
    end = len(text) if end == -1 else end
    body = text[start:end]
    if re.search(r'^"%s"=' % key, body, re.M):
        body = re.sub(r'^"%s"=.*$' % key, '"%s"=%s' % (key, value), body, count=1, flags=re.M)
    else:
        body = body.rstrip("\n") + '\n"%s"=%s\n' % (key, value)
    return text[:start] + body + text[end:], True

esc = re.escape(alias.replace("\\", "\\\\"))
text, a = patch(r'^\[Software\\\\Microsoft\\\\Cryptography\\\\Defaults\\\\Provider\\\\%s\].*$' % esc,
                "Type", typeval, text)
text, b = patch(r'^\[Software\\\\Microsoft\\\\Cryptography\\\\Defaults\\\\Provider Types\\\\Type 001\].*$',
                "Name", '"%s"' % nameval, text)
if not a:   # some prefixes never registered the alias provider; create it
    text = text.rstrip("\n") + (
        '\n\n[Software\\\\Microsoft\\\\Cryptography\\\\Defaults\\\\Provider\\\\%s] 0\n'
        '"Image Path"="C:\\\\windows\\\\system32\\\\rsaenh.dll"\n'
        '"Type"=%s\n' % (alias.replace("\\", "\\\\"), typeval))
    a = True
if not b:
    sys.exit("could not locate the Provider Types\\Type 001 section")
open(path, "w", encoding="utf-8", errors="surrogateescape").write(text)
PY
fi

# --- 7. verify ---------------------------------------------------------------
if wait_for "$EXPECT" 15; then
    [ "$UNDO" = 1 ] && ok "Reverted to Wine's default." || ok "Fix applied and verified."
else
    die "The change could not be verified. Your backup is at: $BACKUP"
fi

say ""
say "Done. Launch Aniimo normally."
say ""
say "Notes:"
say "  * Only this game's Proton prefix changed. Nothing system-wide."
say "  * A Proton update can undo it — just run this script again."
say "  * To revert by hand:  bash $0 --undo"
