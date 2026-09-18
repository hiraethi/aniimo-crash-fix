# Aniimo Linux crash fix

Aniimo crashes about 20 seconds after launch on Linux, right as it logs in. No error box — the
window just disappears.

**It is not the anticheat and it is not your GPU driver.** It is a bug in Wine's crypto DLL, and
two registry values inside the game's own Proton prefix work around it.

Switching Proton versions does not help. The bug is in every current Wine build.

## Quick fix

```bash
git clone https://github.com/SleepyCatHiraeth/aniimo-crash-fix.git
cd aniimo-crash-fix
bash aniimo-fix.sh
```

Close Aniimo first; Steam can stay open. The script finds your Steam install, finds Aniimo's
prefix on whichever drive it lives, backs up the registry, applies the change and verifies it.

To undo:

```bash
bash aniimo-fix.sh --undo
```

## Is this your crash?

Check before you change anything. Your crash reports are real files:

```
<prefix>/pfx/drive_c/users/steamuser/AppData/Local/Temp/Aniimo/Aniimo/Crashes/
```

Open the newest `crashinfo.txt`. You have this bug if you see all three:

- `exceptionCode:0xC0000005` (access violation)
- `accessAddress:0x0000000000000060`
- a call stack reading `rsaenh` → `advapi32` → `fpxsteam`

Find `<prefix>` with:

```bash
find ~ /mnt /run/media -maxdepth 6 -type d -path "*compatdata/4126040" 2>/dev/null
```

`4126040` is Aniimo's Steam app ID.

## Manual fix

If you would rather not run a script, or the script fails, do it by hand. `aniimo.reg` in this
repo is the same change:

1. Close Aniimo. Steam can stay open.
2. Find your prefix with the `find` command above.
3. Find the Proton you launch Aniimo with — Steam → right-click Aniimo → Properties →
   Compatibility. It lives in `steamapps/common/` (or `compatibilitytools.d/` for Proton-GE).
4. Import, substituting both paths:

```bash
STEAM_COMPAT_DATA_PATH=/your/path/steamapps/compatdata/4126040 \
STEAM_COMPAT_CLIENT_INSTALL_PATH=$HOME/.local/share/Steam \
"/your/path/steamapps/common/Proton - Experimental/proton" run regedit aniimo.reg
```

Almost no output means it worked. On Flatpak Steam the middle path is
`$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam`.

`aniimo-undo.reg` reverses it.

If you already use **protontricks** (or winetricks against a Proton prefix), importing the `.reg`
through that works just as well — it is the same registry change either way.

## What it changes, exactly

Two values, both inside Aniimo's own Wine prefix:

| Key | Value | Becomes |
|---|---|---|
| `Defaults\Provider\Microsoft Enhanced RSA and AES Cryptographic Provider (Prototype)` | `Type` | `1` |
| `Defaults\Provider Types\Type 001` | `Name` | `...(Prototype)` |

Nothing outside that prefix is touched. No system files, no other game, no other Steam prefix.
The script backs up `system.reg` before every change.

**A Proton update reverts it.** Those keys are written by Wine's own DLL registration when a
prefix is created or updated. If the crash comes back after updating Proton, run the script
again.

## Why it happens

The game's Steam login code (`FPXSteam.dll`) computes an HMAC-SHA256 through the legacy
CryptoAPI, asking for a `PROV_RSA_FULL` provider.

Wine's `rsaenh.dll` splits its crypto into "personalities", each with its own algorithm table.
`CALG_SHA_256` appears in only one of them — the AES personality. `PROV_RSA_FULL` resolves to the
Enhanced personality, which does not have it.

So three things go wrong in sequence:

1. `init_hash()` looks up the HMAC's inner hash in the personality's table, misses, and returns
   `FALSE` with `NTE_BAD_ALGID`.
2. `RSAENH_CPSetHashParam`, case `HP_HMAC_INFO`, discards that result and returns `TRUE` anyway.
3. `init_hash_impl()` had left the hash descriptor `NULL`, so `update_hash_impl` executes
   `mov (%rcx),%rax; call *0x60(%rax)` on it — the access violation at address `0x60`.

The game is not at fault. It checks `CryptSetHashParam`'s return value and has a cleanup path for
failure; Wine simply never reports the failure.

This fix points `PROV_RSA_FULL` at the personality that does have SHA-256, so the hash succeeds.

## The proper fix

This belongs upstream in Wine, `dlls/rsaenh/rsaenh.c`:

1. `RSAENH_CPSetHashParam`, case `HP_HMAC_INFO`: return `init_hash()`'s result rather than
   unconditionally returning `TRUE`. This alone turns the crash into a clean error the game
   already handles.
2. `init_hash()`, case `CALG_HMAC`: accept any inner hash algorithm `init_hash_impl()` supports,
   instead of only those listed in the provider personality's table. Windows does not restrict it
   that way. This is what makes HMAC-SHA256 work under `PROV_RSA_FULL`.
3. `init_hash_impl()`: return `FALSE` for an unhandled algorithm ID instead of `TRUE` with a NULL
   descriptor.

## A simpler variant

[u/Emodzmods](https://www.reddit.com/user/Emodzmods/) found independently that setting the
*Enhanced* provider's `Type` to `24` also stops the crash:

```
[HKEY_LOCAL_MACHINE\Software\Microsoft\Cryptography\Defaults\Provider\Microsoft Enhanced Cryptographic Provider v1.0]
"Image Path"="rsaenh.dll"
"Type"=dword:00000018
```

That works for a different reason: Wine then refuses the provider outright with
`NTE_PROV_TYPE_NO_MATCH`, the game's failure path runs, and the hash is never attempted.

It is effective and harmless to try. The difference is that it disables the signature instead of
computing it, and it makes every `PROV_RSA_FULL` request in that prefix fail. This repo uses the
other approach so the code path keeps working.

## Tested on

CachyOS · Linux 7.2 · Radeon RX 9070 XT (RADV) · Proton Experimental 11.0 and Proton 10.0

The bug is in wine-11.0 and in the Wine inside Proton 10.0, with identical provider tables in
both, so it is not distro- or hardware-specific.

The **fix** is Proton- and hardware-independent — it is prefix state, not a patched binary. The
**script's** detection logic has only been exercised on native Steam with stock Proton. Flatpak
and Snap Steam, Steam Deck, and Proton-GE paths are implemented but untested. Reports welcome in
the issues.

## License

MIT. See [LICENSE](LICENSE).
