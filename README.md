# brave-win2linux-mint

Migrate a **Brave profile from Windows to Brave Origin on Linux Mint**: bookmarks, history,
cookies (you stay signed in), open tabs, extensions and their data.

## Credit

All the migration code (`brave_migrate/` and `windows/`) was written by
**[davidedg/brave-win2linux](https://github.com/davidedg/brave-win2linux)** and is MIT licensed
(see [LICENSE](LICENSE) and [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)).
This repository is a standalone copy (not a fork) that keeps the original commit history.
The author's documentation is in [README.original.md](README.original.md).

Added here: [`brave-migrate.sh`](brave-migrate.sh), a one-command runner for Linux Mint, and this guide.

## What `brave-migrate.sh` does

1. Installs Brave Origin and the dependencies.
2. Uses the tool sitting next to it (or clones this repository).
3. Remounts already mounted NTFS partitions read-only and opens Brave Origin once.
4. Opens the migration wizard, with a progress bar in the terminal.
5. Fixes the extensions, verifies the result (below) and starts Brave only if every check passes.

## Verification

Before Brave is started for the first time, the script compares the migrated profile with the source:

| Check | Passes when |
|---|---|
| Cookies and saved passwords | same row count, and every Windows secret decrypts with the Linux key |
| Bookmarks and history | same counts |
| Open tabs | all session files present, same size |
| Extensions | all paths resolve and all files are present, same size |
| Extension background code | `Service Worker` database and `ScriptCache` complete |
| Extension settings and data | local and sync storage and extension IndexedDB complete |

It does not test behaviour inside the browser: still check that your sites are signed in and that
your extensions open.

Workarounds for problems seen on Mint 27 (Cinnamon) with Brave 159:

| Problem observed | Workaround |
|---|---|
| Extension paths kept Windows `\` and Brave **deleted** the folders on start | Converts them to `/` and copies the extensions again |
| Extension option pages opened broken (`ScriptCache` was not copied) | Copies `Service Worker/Database` and `ScriptCache` |
| KWallet (pulled in by `kdialog`) was queried before the keyring | Uses the Secret Service only |

The script applies these at run time. The original code is unchanged, so running
`python3 -m brave_migrate` directly does **not** include them.

## Step by step

### 1. On Windows (before wiping it)

Without the key exported here, **cookies and logins cannot be recovered later**.

1. Install Python 3 (python.org) and run `py -m pip install comtypes`.
2. Download this repository and **close Brave**.
3. In PowerShell **as administrator**, signed in as your own user, inside the `windows` folder
   (`E:` is the external drive):
   ```powershell
   powershell -ExecutionPolicy Bypass -File brave-export-key.ps1 -OutDir E:\brave-keys
   ```
4. With Brave still closed, copy the profile:
   ```cmd
   robocopy "%LOCALAPPDATA%\BraveSoftware" "E:\BraveSoftware" /E /R:1 /W:1
   ```
5. Copy this repository to the drive too.

Expected layout:

```
External drive/
├── BraveSoftware/          copied profile
├── brave-keys/           .hex key files
├── brave-migrate.sh
└── brave-win2linux/        (or the brave_migrate/ folder next to the script)
```

### 2. On Linux Mint

In a desktop terminal, **without sudo**:

```bash
bash "/media/$USER/DRIVE_NAME/brave-migrate.sh"    # live session: /run/media/mint/DRIVE_NAME/
```

In the wizard, pick the profile on the drive and, for the key, `brave-keys/brave_appbound_key.hex`.

## Warnings

- The profile plus the `.hex` files **give access to your accounts**. Never publish them; delete them afterwards.
- **Brave Sync** is not migrated: keep your sync code.
- Crypto wallets were not tested: keep your recovery phrase.
- Protected settings (search engine, home page) may need to be set again.
- Some extensions may ask for "Allow User Scripts" (Tampermonkey).
- The verification was tested with a real migration on Mint 27; the latest script has not been run
  end to end through the wizard, including the automatic Brave start.
- Unofficial project, not affiliated with Brave Software. No warranty.
