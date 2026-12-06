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

## Main menu

Double-click `RegManager.cmd`, or run `.\RegManager.ps1` with no arguments. The `.cmd` launcher works even where PowerShell's execution policy blocks scripts.

```
Reg-Manager
  Working file: ...\registry\csi.reg
  Key:          HKLM\SOFTWARE\WOW6432Node\Computer Systems, Inc\County Recorder System

  1  Show available .reg files
  2  Show installed printers
  3  Show current PC registry key
  4  Edit the working .reg file
  5  Compare the working file with the registry
  6  Apply the working file to the registry (Import)
  7  Open a .reg file from another folder
  8  Save the working file to the registry folder
  Q  Quit
```

- **1** lists the `.reg` files in the `registry` folder, including any in subfolders, with the keys each one contains. Pick one by number to make it the working file for this session.
- **2** lists the printers installed on this PC, numbered, with driver, port, default and share name.
  - Press `A` to put a printer into the registry. Pick the printer by number, then the key (the same list as option 3), then the value, such as `LabelPrinter` or `ReceiptPrinter`. The list shows the key's printer values and their current settings; `N` lets you type another value name. The value is imported straight away, with the Windows administrator prompt for `HKLM`, and the key is created if it isn't on the PC yet. If the working file holds that key, the file is updated too, and you're offered a git commit.
  - Press `S` to save the list. By default it saves a `.csv` (opens in Excel) to `reports\printers-<PC>-<date>.csv`. Type a name ending in `.txt` to save a plain table instead, or type a full path to save anywhere. The `reports` folder isn't tracked by git.
- **3** lists the keys in `ViewKeys` in `regmanager.json`, plus the working file's key, and marks any that aren't on this PC. Pick one by number to see its live values and subkeys, or type any other key as `HKLM\...`, `HKEY_LOCAL_MACHINE\...` or `HKLM:\...`. Press Enter to go back. From there, open a subkey by number or go up with `..`. Press `S` to save the key and its subkeys in one of three formats:
  1. `.reg` file in the `registry` folder. It can be edited and imported, and you can make it the working file.
  2. CSV in `reports`, one row per value (Computer, Key, Name, Type, Value). Opens in Excel.
  3. Text in `reports`, a readable table grouped by key.

  If the key isn't on this PC, for example where the County Recorder software isn't installed, it says so and offers to show the key's values as saved in the working file.
- **4** opens the editor below.
- **7** opens a `.reg` file from anywhere, for example one exported with regedit or copied from another PC. Type its path, or drag the file into the window. You can also give a folder and pick a file from it. It becomes the working file, so you can edit it (4), compare it (5) and import it (6). You work on a copy, and the original file is never changed. The file must be a regedit "Windows Registry Editor Version 5.00" file.
- **8** saves the working file, including your edits, into the `registry` folder. It suggests the original file name, and you can type another. The saved file becomes the working file, and you're offered a git commit and push. If you quit with an opened file that hasn't been saved, it asks whether to save it first. For a file that's already in the `registry` folder, 8 saves a copy under a new name.

## Interactive editor

Open it from the main menu (option 4), or run `.\RegManager.ps1 Edit`.

```
[HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Computer Systems, Inc\County Recorder System]
    1  TwainSource            DWord        -1 (0xffffffff)
    2  ReceiptPrinter         String       ""
   ...
  <number> edit   A add value   D <number> delete value   K change key   Q finish
```

- Pick a value by number. For printer values (`*Printer`), you get a list of the printers installed on this PC. For port values (`*Port`), you get the COM ports. Choose one by number, or type any other value.
- Other values prompt for text or a number. Numbers accept decimal, `-1` or `0x` hex. Press Enter to keep the current value, or type `~` to clear it.
- Each change is saved to the `.reg` file straight away. When you quit, it asks whether to Import into this PC's registry and whether to commit and push.

Which values get a list comes from `Pickers` in `regmanager.json`. Patterns are matched in order and the first match wins. `Printers` and `SerialPorts` are read from the PC. Any other list name refers to a fixed list under `Lists`:

```json
"Pickers": {
    "*PrinterType": "PrinterTypes",
    "*Printer": "Printers",
    "*Port": "SerialPorts"
},
"Lists": {
    "PrinterTypes": [
        "Generic",
        { "Value": "Eltron", "Detail": "Eltron/Zebra label printer" }
    ]
}
```

If a list is empty, the editor falls back to typing the value.

## Usage

```powershell
.\RegManager.ps1 Export                 # snapshot the registry to the file
.\RegManager.ps1 Export -Commit -Push   # ...and commit/push it if it changed
.\RegManager.ps1 Watch -Commit -Push    # keep the file in sync with live changes (Ctrl+C to stop)
.\RegManager.ps1 Status                 # diff live registry vs. file (exit code 1 if different)
.\RegManager.ps1 Import                 # apply the file to the registry
```

`-Key` and `-OutFile` override the config. `-ConfigPath` selects a different config file.

## Editing the saved file

These commands change only the `.reg` file. The registry stays as it is until you run `Import`, so you can review the diff, commit or push first.

`-Path` is either a full key path or a path relative to the first key in `Keys`. If you leave it out, the first key is used.

```powershell
.\RegManager.ps1 Show                                    # print the saved key and its subkeys
.\RegManager.ps1 Show -Path Settings

.\RegManager.ps1 Set -Name Theme -Value Dark             # String (or keeps the existing value's type)
.\RegManager.ps1 Set -Path Settings -Name Timeout -Value 30 -Type DWord
.\RegManager.ps1 Set -Name Mask -Value 0xFF -Type DWord
.\RegManager.ps1 Set -Name Servers -Value alpha,beta -Type MultiString
.\RegManager.ps1 Set -Name Data -Value 01,ff,a0 -Type Binary
.\RegManager.ps1 Set -Name '' -Value 'x'                 # the (Default) value

.\RegManager.ps1 RemoveValue -Path Settings -Name Old    # writes "Old"=-
.\RegManager.ps1 RemoveKey -Path Settings\Legacy         # writes [-...\Legacy]

.\RegManager.ps1 Status                                  # review pending changes
.\RegManager.ps1 Import                                  # apply them
```

Types: `String`, `ExpandString`, `MultiString`, `DWord`, `QWord`, `Binary`. Add `-Commit` / `-Push` to any edit to commit it with a message that describes the change.

- Edits can only target keys inside `Keys`.
- Edited values are written in exactly the format `reg export` uses, so applying and re-exporting doesn't produce diff noise.
- After `Import`, the file is refreshed from the registry, and the deletion markers drop out once they have been applied.
- `Watch` never overwrites a file that has edits you haven't imported yet. It warns instead. `Export` always overwrites, so use it to throw away edits.

## Notes

- `HKLM` keys need an elevated PowerShell to import (and sometimes to export).
- `Import` merges: it adds and updates keys and values but **does not delete** anything that is missing from the file. No backup is made, so export the key first (option 3, then S) if you want one.
- Import into `HKLM` needs administrator rights. If RegManager isn't running as administrator, Windows asks for permission (UAC) just for the import.
- `.reg` files are stored on disk as UTF-16LE, which is what `reg.exe` and regedit expect. `.gitattributes` makes git store them as UTF-8, so diffs are readable.
