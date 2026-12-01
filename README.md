# Reg-Manager

Keeps a registry area in a `.reg` file under version control.

- **Export** the configured key(s) to a `.reg` file
- **Watch** the key(s) and rewrite the file on every change, optionally committing and pushing it
- **Status** shows how the live registry differs from the saved file
- **Import** applies the saved file to the registry, after backing up the current state

## Setup

Edit `regmanager.json`:

```json
{
    "Keys": [ "HKCU\\Software\\YourApp" ],
    "OutputFile": "registry\\snapshot.reg",
    "DebounceMs": 1000
}
```

`Keys` accepts one or more keys (`HKLM`, `HKCU`, `HKCR`, `HKU`, `HKCC`, or the full hive names). All keys go into one file. A relative `OutputFile` is resolved from the folder that holds the config file.

## Usage

```powershell
.\RegManager.ps1 Export                 # snapshot the registry to the file
.\RegManager.ps1 Export -Commit -Push   # ...and commit/push it if it changed
.\RegManager.ps1 Watch -Commit -Push    # keep the file in sync with live changes (Ctrl+C to stop)
.\RegManager.ps1 Status                 # diff live registry vs. file (exit code 1 if different)
.\RegManager.ps1 Import                 # apply the file to the registry
```

`-Key` and `-OutFile` override the config. `-ConfigPath` selects a different config file.

## Notes

- `HKLM` keys need an elevated PowerShell to import (and sometimes to export).
- `Import` merges: it adds and updates keys and values but **does not delete** anything that is missing from the file. Before importing, the current state is saved to `backups\` next to the `.reg` file. That folder is ignored by git.
- `.reg` files are stored on disk as UTF-16LE, which is what `reg.exe` and regedit expect. `.gitattributes` makes git store them as UTF-8, so diffs are readable.
