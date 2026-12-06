<#
.SYNOPSIS
    Snapshot a registry area to a .reg file, edit the file, and apply it back to the registry.

.DESCRIPTION
    Menu        - (default) Main menu: list .reg files, show installed printers, read any
                  registry key (and save it to a .reg file), edit, compare, import.
    Edit        - Interactive editor: browse values, pick installed printers / ports from
                  a list, add or remove values, then optionally import and commit.
    Export      - Read the configured key(s) and write them to the .reg file (overwrites any edits).
    Watch       - Keep the .reg file in sync with live registry changes (Ctrl+C to stop).
                  Never overwrites edits that haven't been imported yet.
    Status      - Compare the live registry with the saved .reg file and show the differences.
    Import      - Apply the saved .reg file to the registry (asking for administrator rights if needed),
                  then refresh the file from the registry.

    Edits to the .reg file only (nothing touches the registry until Import):
    Show        - Print a key (and its subkeys) as saved in the file.
    Set         - Add or change a value.
    RemoveValue - Mark a value for deletion.
    RemoveKey   - Mark a key and all its subkeys for deletion.

    Settings come from regmanager.json; -Key / -OutFile override it.

.EXAMPLE
    .\RegManager.ps1
.EXAMPLE
    .\RegManager.ps1 Export
.EXAMPLE
    .\RegManager.ps1 Set -Path Settings -Name Timeout -Value 30 -Type DWord
.EXAMPLE
    .\RegManager.ps1 Set -Path 'HKCU\Software\MyApp' -Name Servers -Value alpha,beta -Type MultiString
.EXAMPLE
    .\RegManager.ps1 RemoveKey -Path Settings\Old -Commit -Push
.EXAMPLE
    .\RegManager.ps1 Import
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Menu', 'Edit', 'Export', 'Watch', 'Status', 'Import', 'Show', 'Set', 'RemoveValue', 'RemoveKey')]
    [string]$Action = 'Menu',

    # Registry key(s) to manage, e.g. 'HKCU\Software\MyApp'.
    [string[]]$Key,

    # The .reg file to read/write.
    [string]$OutFile,

    # Defaults to regmanager.json next to this script.
    [string]$ConfigPath,

    # Key to show/edit: a full path ('HKCU\Software\MyApp\Sub') or a path relative to the
    # first managed key ('Sub'). Defaults to the first managed key.
    [string]$Path,

    # Value name to set/remove. Use '' or '@' for the key's (Default) value.
    [string]$Name,

    # Data to set. Several strings for MultiString; decimal or 0x-hex for DWord/QWord;
    # hex bytes ('01,ff,a0' or '01ffa0') for Binary.
    [string[]]$Value,

    # Value type. Defaults to the existing value's type, or String for a new value.
    [ValidateSet('String', 'ExpandString', 'MultiString', 'DWord', 'QWord', 'Binary')]
    [string]$Type,

    # Git-commit the .reg file after it changes.
    [switch]$Commit,

    # Git-push after committing (implies -Commit).
    [switch]$Push,

    # Quiet period to wait after a change before re-exporting (Watch).
    [int]$DebounceMs
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- configuration

# Built as RegManager.exe (build-exe.ps1) there is no script path, so use the .exe's folder.
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot }
             else { Split-Path -Parent ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) }
if (-not $ConfigPath) { $ConfigPath = Join-Path $scriptDir 'regmanager.json' }

$config = [pscustomobject]@{
    Keys       = @()
    OutputFile = 'registry\snapshot.reg'
    DebounceMs = 1000
    # Value-name pattern -> list to pick from in the Edit menu (first match wins). A list is
    # either built in (Printers, SerialPorts) or named under Lists.
    Pickers    = [pscustomobject][ordered]@{ '*PrinterType' = 'PrinterTypes'; '*Printer' = 'Printers'; '*Port' = 'SerialPorts' }
    # Fixed choices: each entry is a string, or { "Value": "...", "Detail": "..." }.
    Lists      = [pscustomobject]@{ PrinterTypes = @() }
    # Keys offered by "Show current PC registry key" (the working file's keys are added too).
    ViewKeys   = @()
}
$configDir = $scriptDir
if (Test-Path -LiteralPath $ConfigPath) {
    $loaded = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    foreach ($p in $loaded.PSObject.Properties) { $config.($p.Name) = $p.Value }
    $configDir = Split-Path -Parent (Resolve-Path -LiteralPath $ConfigPath)
}

# @() keeps a single key as an array, so $keys[0] is the key rather than its first letter.
$keys = @(@(if ($Key) { $Key } else { $config.Keys }) | Where-Object { $_ })
if (-not $keys) { throw "No registry keys specified. Set 'Keys' in $ConfigPath or pass -Key." }

$file = if ($OutFile) { $OutFile } else { $config.OutputFile }
if (-not [IO.Path]::IsPathRooted($file)) {
    # -OutFile is relative to the current directory; the config value is relative to the config file.
    $base = if ($OutFile) { (Get-Location).ProviderPath } else { $configDir }
    $file = Join-Path $base $file
}
$file = [IO.Path]::GetFullPath($file)

if (-not $PSBoundParameters.ContainsKey('DebounceMs')) { $DebounceMs = [int]$config.DebounceMs }
if ($Push) { $Commit = $true }

# ---------------------------------------------------------------- registry helpers

$hives = @{
    'HKLM' = 'LocalMachine'; 'HKEY_LOCAL_MACHINE' = 'LocalMachine'
    'HKCU' = 'CurrentUser';  'HKEY_CURRENT_USER'  = 'CurrentUser'
    'HKCR' = 'ClassesRoot';  'HKEY_CLASSES_ROOT'  = 'ClassesRoot'
    'HKU'  = 'Users';        'HKEY_USERS'         = 'Users'
    'HKCC' = 'CurrentConfig'; 'HKEY_CURRENT_CONFIG' = 'CurrentConfig'
}

# Hive names as they appear inside .reg files.
$longHives = @{
    'HKLM' = 'HKEY_LOCAL_MACHINE'; 'HKCU' = 'HKEY_CURRENT_USER'; 'HKCR' = 'HKEY_CLASSES_ROOT'
    'HKU'  = 'HKEY_USERS';         'HKCC' = 'HKEY_CURRENT_CONFIG'
}

function Open-RegKey([string]$Path) {
    $hive, $sub = $Path -split '\\', 2
    $hiveName = $hives[$hive.ToUpperInvariant()]
    if (-not $hiveName) { throw "Unknown registry hive '$hive' in '$Path'." }
    $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hiveName, [Microsoft.Win32.RegistryView]::Default)
    if (-not $sub) { return $baseKey }
    $subKey = $baseKey.OpenSubKey($sub, $false)
    $baseKey.Dispose()
    if (-not $subKey) { throw "Registry key not found: $Path" }
    $subKey
}

# reg.exe writes status (even success) to stderr; under 'Stop' that would throw in Windows PowerShell.
function Invoke-Reg {
    $ErrorActionPreference = 'Continue'
    $out = & reg.exe @args 2>&1 | ForEach-Object { "$_" }
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out -join ' ').Trim() }
}

# Returns the .reg text for all keys, in a single file with one header.
function Get-RegSnapshot([string[]]$Paths) {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('Windows Registry Editor Version 5.00')
    foreach ($path in $Paths) {
        $tmp = [IO.Path]::GetTempFileName()
        try {
            $r = Invoke-Reg export $path $tmp /y
            if ($r.ExitCode -ne 0) { throw "reg export failed for '$path': $($r.Output)" }
            Get-Content -LiteralPath $tmp -Encoding Unicode | Select-Object -Skip 1 | ForEach-Object { $lines.Add($_) }
        }
        finally {
            Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
        }
    }
    ($lines -join "`r`n").TrimEnd() + "`r`n"
}

function Read-RegFile([string]$Path) {
    if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { $null }
}

# .reg files are written as UTF-16LE with BOM, which is what regedit/reg import expect.
function Write-RegFile([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, [Text.Encoding]::Unicode)
}

# ---------------------------------------------------------------- git

function Invoke-GitSync([string]$Message = "Registry snapshot $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')") {
    $dir = Split-Path -Parent $file
    $root = git -C $dir rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Warning "$file is not inside a git repository; skipping commit."; return }

    git -C $root add -- $file
    git -C $root diff --cached --quiet -- $file
    if ($LASTEXITCODE -eq 0) { return }

    git -C $root commit --quiet -m $Message -- $file
    if ($LASTEXITCODE -ne 0) { Write-Warning 'git commit failed.'; return }
    Write-Host 'Committed.'

    if ($Push) {
        git -C $root push --quiet
        if ($LASTEXITCODE -ne 0) { Write-Warning 'git push failed.' } else { Write-Host 'Pushed.' }
    }
}

# ---------------------------------------------------------------- snapshot / watch

# Text Watch last saw in the file; anything else on disk is an edit that hasn't been imported.
$script:lastSynced = $null

# Exports the registry to the file if it changed. With -Protect (Watch), a file holding
# un-imported edits is left alone.
function Update-Snapshot([switch]$Protect) {
    $stamp = Get-Date -Format 'HH:mm:ss'
    $live = Get-RegSnapshot $keys
    $disk = Read-RegFile $file

    if ($live -ceq $disk) {
        $script:lastSynced = $disk
        Write-Host "[$stamp] No changes."
        return
    }
    if ($Protect -and $null -ne $disk -and $disk -cne $script:lastSynced) {
        Write-Warning "[$stamp] $file has edits that haven't been imported; not overwriting. Run Import to apply them or Export to discard them."
        return
    }

    Write-RegFile $file $live
    $script:lastSynced = $live
    Write-Host "[$stamp] Saved $file"
    if ($Commit) { Invoke-GitSync }
}

function Watch-Registry {
    if (-not ('RegManager.Native' -as [type])) {
        Add-Type -Namespace RegManager -Name Native -MemberDefinition @'
[DllImport("advapi32.dll")]
public static extern int RegNotifyChangeKeyValue(
    Microsoft.Win32.SafeHandles.SafeRegistryHandle hKey, bool bWatchSubtree, int dwNotifyFilter,
    Microsoft.Win32.SafeHandles.SafeWaitHandle hEvent, bool fAsynchronous);
'@
    }
    # REG_NOTIFY_CHANGE_NAME (subkeys added/removed) | REG_NOTIFY_CHANGE_LAST_SET (values changed)
    $filter = 0x1 -bor 0x4

    $watchers = @(foreach ($path in $keys) {
        [pscustomobject]@{ Path = $path; Key = (Open-RegKey $path); Event = (New-Object Threading.AutoResetEvent $false) }
    })
    $events = [Threading.WaitHandle[]]@($watchers.Event)

    $arm = {
        param($w)
        $rc = [RegManager.Native]::RegNotifyChangeKeyValue($w.Key.Handle, $true, $filter, $w.Event.SafeWaitHandle, $true)
        if ($rc -ne 0) { throw "Cannot watch '$($w.Path)' (error $rc). Was the key deleted?" }
    }

    try {
        foreach ($w in $watchers) { & $arm $w }
        Update-Snapshot -Protect
        Write-Host "Watching $($keys -join ', ') - press Ctrl+C to stop."

        while ($true) {
            # Short timeout keeps Ctrl+C responsive.
            $hit = [Threading.WaitHandle]::WaitAny($events, 500)
            if ($hit -eq [Threading.WaitHandle]::WaitTimeout) { continue }
            & $arm $watchers[$hit]

            # Let a burst of changes settle before exporting.
            do {
                Start-Sleep -Milliseconds $DebounceMs
                $more = $false
                foreach ($w in $watchers) {
                    if ($w.Event.WaitOne(0)) { & $arm $w; $more = $true }
                }
            } while ($more)

            Update-Snapshot -Protect
        }
    }
    finally {
        foreach ($w in $watchers) { $w.Key.Dispose(); $w.Event.Dispose() }
    }
}

# ---------------------------------------------------------------- .reg file editing

# 'HKCU\Software\X' -> 'HKEY_CURRENT_USER\Software\X'; $null if it doesn't start with a hive.
function ConvertTo-FullRegPath([string]$P) {
    $hive, $rest = $P.Trim().Trim('\') -split '\\', 2
    $h = $hive.ToUpperInvariant()
    if ($longHives.ContainsKey($h)) { $h = $longHives[$h] }
    elseif ($longHives.Values -notcontains $h) { return $null }
    if ($rest) { "$h\$rest" } else { $h }
}

function Test-UnderPath([string]$P, [string]$Root) {
    $P -ieq $Root -or $P.StartsWith("$Root\", [StringComparison]::OrdinalIgnoreCase)
}

$managedRoots = @($keys | ForEach-Object { ConvertTo-FullRegPath $_ })

# Resolves -Path to a full key path inside one of the managed keys.
function Resolve-EditPath([string]$P) {
    $full = if (-not $P) { $managedRoots[0] } else { ConvertTo-FullRegPath $P }
    if (-not $full) { $full = "$($managedRoots[0])\$($P.Trim().Trim('\'))" }
    if (-not ($managedRoots | Where-Object { Test-UnderPath $full $_ })) {
        throw "'$full' is outside the managed key(s): $($managedRoots -join ', ')"
    }
    $full
}

# Value name of a .reg entry line: '' for '@=', $null if the line isn't a value.
function Get-EntryName([string]$Line) {
    if ($Line.StartsWith('@=')) { return '' }
    if ($Line -match '^"((?:[^"\\]|\\.)*)"=') { return ($Matches[1] -replace '\\(.)', '$1') }
    $null
}

function Get-EntryType([string]$Text) {
    $data = $Text -replace '^(?:@|"(?:[^"\\]|\\.)*")=', ''
    if ($data -match '^"') { return 'String' }
    if ($data -match '^dword:') { return 'DWord' }
    if ($data -match '^hex\(2\):') { return 'ExpandString' }
    if ($data -match '^hex\(7\):') { return 'MultiString' }
    if ($data -match '^hex\(b\):') { return 'QWord' }
    if ($data -match '^hex:') { return 'Binary' }
    $null
}

function New-Section([string]$P, [bool]$Delete) {
    [pscustomobject]@{ Path = $P; Delete = $Delete; Entries = (New-Object System.Collections.Generic.List[object]) }
}

# Parses the working .reg file into sections: [Path], Delete ([-Path]), Entries (Name + raw Text).
function Read-RegDocument {
    $text = Read-RegFile $file
    if ($null -eq $text) { throw "No saved file at $file. Run Export first." }
    ConvertFrom-RegText $text $file
}

function ConvertFrom-RegText([string]$Text, [string]$Source) {
    $sections = New-Object System.Collections.Generic.List[object]
    $section = $null
    $continued = $null
    foreach ($line in @($Text -split "`r?`n" | Select-Object -Skip 1)) {
        if ($continued) {
            $continued.Text += "`r`n" + $line
            if (-not $line.EndsWith('\')) { $continued = $null }
            continue
        }
        if ($line -eq '') { continue }
        if ($line -match '^\[(-?)(.+)\]$') {
            $section = New-Section $Matches[2] ($Matches[1] -eq '-')
            $sections.Add($section)
            continue
        }
        if (-not $section) { throw "Unexpected line before the first key in ${Source}: $line" }

        $entry = [pscustomobject]@{ Name = (Get-EntryName $line); Text = $line }
        $section.Entries.Add($entry)
        # Long hex values continue onto the next line after a trailing backslash.
        if ($null -ne $entry.Name -and $line.EndsWith('\')) { $continued = $entry }
    }
    , $sections
}

function Write-RegDocument($Sections) {
    $parts = foreach ($s in $Sections) {
        $head = '[' + $(if ($s.Delete) { '-' } else { '' }) + $s.Path + ']'
        (@($head) + @($s.Entries | ForEach-Object { $_.Text })) -join "`r`n"
    }
    Write-RegFile $file ("Windows Registry Editor Version 5.00`r`n`r`n" + ($parts -join "`r`n`r`n") + "`r`n")
}

# Orders keys the way reg export does: parents before children, siblings by name.
function Compare-RegPath([string]$A, [string]$B) {
    $x = $A -split '\\'; $y = $B -split '\\'
    for ($i = 0; $i -lt [Math]::Min($x.Count, $y.Count); $i++) {
        $c = [string]::Compare($x[$i], $y[$i], [StringComparison]::OrdinalIgnoreCase)
        if ($c -ne 0) { return $c }
    }
    $x.Count - $y.Count
}

function Add-Section($Sections, [string]$P, [bool]$Delete) {
    $s = New-Section $P $Delete
    $i = 0
    # Equal paths sort after the existing one, so [-Key] stays ahead of a re-created [Key].
    while ($i -lt $Sections.Count -and (Compare-RegPath $Sections[$i].Path $P) -le 0) { $i++ }
    $Sections.Insert($i, $s)
    $s
}

function Find-ValueSection($Sections, [string]$P) {
    foreach ($s in $Sections) { if (-not $s.Delete -and $s.Path -ieq $P) { return $s } }
    $null
}

# The section holding values for a key, created if needed. Missing parent keys get empty
# sections too, as reg export lists every key.
function Get-ValueSection($Sections, [string]$P) {
    $existing = Find-ValueSection $Sections $P
    if ($existing) { return $existing }

    $root = $managedRoots | Where-Object { Test-UnderPath $P $_ } | Select-Object -First 1
    $parts = $P.Substring($root.Length).Trim('\') -split '\\' | Where-Object { $_ }
    $parent = $root
    foreach ($part in @($parts | Select-Object -SkipLast 1)) {
        $parent = "$parent\$part"
        if (-not (Find-ValueSection $Sections $parent)) { [void](Add-Section $Sections $parent $false) }
    }
    Add-Section $Sections $P $false
}

function Find-Entry($Section, [string]$ValueName) {
    for ($i = 0; $i -lt $Section.Entries.Count; $i++) {
        $n = $Section.Entries[$i].Name
        if ($null -ne $n -and $n -ieq $ValueName) { return $i }
    }
    -1
}

function Format-RegName([string]$ValueName) {
    if ($ValueName -eq '') { '@' } else { '"' + ($ValueName -replace '([\\"])', '\$1') + '"' }
}

# Hex data wrapped exactly as reg export does it, so later exports don't produce diff noise.
function Format-RegHex([string]$Prefix, [byte[]]$Bytes) {
    $sb = New-Object System.Text.StringBuilder $Prefix
    $lineLength = $Prefix.Length
    for ($i = 0; $i -lt $Bytes.Count; $i++) {
        [void]$sb.Append($Bytes[$i].ToString('x2'))
        $lineLength += 2
        if ($i -lt $Bytes.Count - 1) {
            [void]$sb.Append(',')
            $lineLength++
            if ($lineLength -ge 77) { [void]$sb.Append("\`r`n  "); $lineLength = 2 }
        }
    }
    $sb.ToString()
}

function ConvertTo-Number([string[]]$Data, [int]$Bits) {
    $s = ($Data -join '').Trim()
    $style = [Globalization.NumberStyles]::Integer
    if ($s -match '^0x([0-9a-f]+)$') { $s = $Matches[1]; $style = [Globalization.NumberStyles]::HexNumber }
    try {
        # Negative numbers are stored as their two's complement (-1 -> 0xffffffff).
        if ($s.StartsWith('-')) {
            if ($Bits -eq 32) { [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]::Parse($s)), 0) }
            else { [BitConverter]::ToUInt64([BitConverter]::GetBytes([int64]::Parse($s)), 0) }
        }
        elseif ($Bits -eq 32) { [uint32]::Parse($s, $style) }
        else { [uint64]::Parse($s, $style) }
    }
    catch {
        throw "'$($Data -join '')' is not a valid $Bits-bit number (use decimal, -1, or 0x hex)."
    }
}

function ConvertTo-Bytes([string[]]$Data) {
    $tokens = @(($Data -join ',') -split '[\s,]+' | Where-Object { $_ })
    if ($tokens.Count -eq 1 -and $tokens[0].Length -gt 2) {
        $t = $tokens[0]
        if ($t.Length % 2) { throw "Binary value '$t' has an odd number of hex digits." }
        $tokens = for ($i = 0; $i -lt $t.Length; $i += 2) { $t.Substring($i, 2) }
    }
    try {
        , [byte[]]@($tokens | ForEach-Object { [Convert]::ToByte($_, 16) })
    }
    catch {
        throw "Binary value must be hex bytes, e.g. 01,ff,a0 or 01ffa0."
    }
}

function Format-RegEntry([string]$ValueName, [string]$ValueType, [string[]]$Data) {
    $prefix = (Format-RegName $ValueName) + '='
    switch ($ValueType) {
        'String'       { $prefix + '"' + (($Data -join '') -replace '([\\"])', '\$1') + '"' }
        'DWord'        { $prefix + 'dword:' + (ConvertTo-Number $Data 32).ToString('x8') }
        'QWord'        { Format-RegHex ($prefix + 'hex(b):') ([BitConverter]::GetBytes([uint64](ConvertTo-Number $Data 64))) }
        'ExpandString' { Format-RegHex ($prefix + 'hex(2):') ([Text.Encoding]::Unicode.GetBytes(($Data -join '') + "`0")) }
        'MultiString'  { Format-RegHex ($prefix + 'hex(7):') ([Text.Encoding]::Unicode.GetBytes((($Data | ForEach-Object { "$_`0" }) -join '') + "`0")) }
        'Binary'       { Format-RegHex ($prefix + 'hex:') (ConvertTo-Bytes $Data) }
    }
}

# ---------------------------------------------------------------- edit operations

function Get-ValueLabel([string]$ValueName) {
    if ($ValueName -eq '') { '(Default)' } else { $ValueName }
}

# Each operation changes the parsed file and returns a one-line description of the change.
function Set-RegValue($Sections, [string]$KeyPath, [string]$ValueName, [string]$ValueType, [string[]]$Data) {
    $section = Get-ValueSection $Sections $KeyPath
    $index = Find-Entry $section $ValueName
    if (-not $ValueType) {
        $existing = if ($index -ge 0) { Get-EntryType $section.Entries[$index].Text }
        $ValueType = if ($existing) { $existing } else { 'String' }
    }
    if ($Data.Count -gt 1 -and $ValueType -notin 'MultiString', 'Binary') {
        throw "Only MultiString and Binary values take several items (type is $ValueType)."
    }

    $entry = [pscustomobject]@{ Name = $ValueName; Text = (Format-RegEntry $ValueName $ValueType $Data) }
    if ($index -ge 0) { $section.Entries[$index] = $entry } else { $section.Entries.Add($entry) }
    "Set $KeyPath\$(Get-ValueLabel $ValueName) ($ValueType) = $($Data -join ', ')"
}

function Remove-RegValue($Sections, [string]$KeyPath, [string]$ValueName) {
    $section = Get-ValueSection $Sections $KeyPath
    $index = Find-Entry $section $ValueName
    $entry = [pscustomobject]@{ Name = $ValueName; Text = (Format-RegName $ValueName) + '=-' }
    if ($index -ge 0) { $section.Entries[$index] = $entry } else { $section.Entries.Add($entry) }
    "Remove value $KeyPath\$(Get-ValueLabel $ValueName)"
}

function Remove-RegKey($Sections, [string]$KeyPath) {
    if ($managedRoots -contains $KeyPath) {
        throw "$KeyPath is a managed root key. Remove it from 'Keys' in the config instead."
    }
    foreach ($s in @($Sections | Where-Object { Test-UnderPath $_.Path $KeyPath })) { [void]$Sections.Remove($s) }
    [void](Add-Section $Sections $KeyPath $true)
    "Remove key $KeyPath"
}

# Runs reg import on a .reg file. HKLM needs administrator rights, so without them just the
# import runs elevated (Windows asks first).
function Invoke-RegImport([string]$RegPath, [bool]$NeedsAdmin) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($NeedsAdmin -and -not $isAdmin) {
        Write-Host 'Writing to HKLM needs administrator rights. Approve the Windows prompt to continue.'
        try {
            $proc = Start-Process reg.exe -ArgumentList 'import', "`"$RegPath`"" -Verb RunAs -WindowStyle Hidden -Wait -PassThru
        }
        catch { throw "Not imported: administrator rights weren't granted." }
        if ($proc.ExitCode -ne 0) { throw "reg import failed (exit code $($proc.ExitCode))." }
    }
    else {
        $r = Invoke-Reg import $RegPath
        if ($r.ExitCode -ne 0) { throw "reg import failed: $($r.Output)" }
    }
}

function Invoke-Import {
    if (-not (Test-Path -LiteralPath $file)) { throw "File not found: $file" }
    Invoke-RegImport $file ([bool]($managedRoots -match '^HKEY_LOCAL_MACHINE'))
    Write-Host "Imported $file"

    # The file now mirrors the registry again (deletion markers drop out).
    Update-Snapshot
}

# ---------------------------------------------------------------- interactive editor

# Decodes a .reg entry for display.
function ConvertFrom-RegEntry([string]$Text) {
    $data = $Text -replace '^(?:@|"(?:[^"\\]|\\.)*")=', ''
    $type = Get-EntryType $Text
    $display = switch ($type) {
        'String' { '"' + ($data.Substring(1, $data.Length - 2) -replace '\\(.)', '$1') + '"' }
        'DWord' {
            $n = [Convert]::ToUInt32($data.Substring(6), 16)
            $signed = [BitConverter]::ToInt32([BitConverter]::GetBytes($n), 0)
            if ($signed -lt 0) { "$signed (0x$($n.ToString('x8')))" } else { "$n (0x$($n.ToString('x')))" }
        }
        default {
            if (-not $type) { break }
            $hex = ($data -replace '^hex(\([0-9a-f]+\))?:', '') -replace '\\\r?\n\s*', ''
            $bytes = [byte[]]@($hex -split ',' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) })
            switch ($type) {
                'ExpandString' { '"' + [Text.Encoding]::Unicode.GetString($bytes).TrimEnd([char]0) + '"' }
                'MultiString' {
                    $items = @([Text.Encoding]::Unicode.GetString($bytes).Split([char]0) | Where-Object { $_ -ne '' })
                    if ($items) { ($items | ForEach-Object { '"' + $_ + '"' }) -join ' | ' } else { '(empty)' }
                }
                'QWord' { if ($bytes.Count -eq 8) { [BitConverter]::ToUInt64($bytes, 0).ToString() } else { $hex } }
                'Binary' {
                    $shown = @($bytes | Select-Object -First 16 | ForEach-Object { $_.ToString('x2') }) -join ','
                    if ($bytes.Count -gt 16) { "$shown,... ($($bytes.Count) bytes)" } elseif ($shown) { $shown } else { '(empty)' }
                }
            }
        }
    }
    if ($data -eq '-') { $type = 'Delete'; $display = '(will be deleted on Import)' }
    elseif (-not $type) { $type = '?'; $display = $data }
    [pscustomobject]@{ Type = $type; Display = $display }
}

# Lists offered when editing a matching value (see Pickers in the config).
$pickerSources = @{
    Printers    = {
        Get-CimInstance Win32_Printer | Sort-Object Name | ForEach-Object {
            [pscustomobject]@{ Value = $_.Name; Detail = $_.DriverName + $(if ($_.Default) { '  (default)' } else { '' }) }
        }
    }
    SerialPorts = {
        [IO.Ports.SerialPort]::GetPortNames() | Sort-Object -Unique | ForEach-Object {
            [pscustomobject]@{ Value = $_; Detail = '' }
        }
    }
}

function Test-ConfigList([string]$Source) {
    $null -ne $config.Lists -and $null -ne $config.Lists.PSObject.Properties[$Source]
}

function Get-PickerSource([string]$ValueName) {
    foreach ($p in $config.Pickers.PSObject.Properties) {
        if ($ValueName -notlike $p.Name) { continue }
        if ($pickerSources.ContainsKey($p.Value) -or (Test-ConfigList $p.Value)) { return $p.Value }
        $known = @($pickerSources.Keys) + @(if ($config.Lists) { $config.Lists.PSObject.Properties.Name })
        Write-Warning "Unknown picker '$($p.Value)' for '$($p.Name)' in the config. Known: $($known -join ', ')"
        return $null
    }
    $null
}

function Get-PickerItems([string]$Source) {
    if ($pickerSources.ContainsKey($Source)) { return @(& $pickerSources[$Source]) }
    @($config.Lists.$Source | Where-Object { $_ } | ForEach-Object {
        if ($_ -is [string]) { [pscustomobject]@{ Value = $_; Detail = '' } }
        else { [pscustomobject]@{ Value = [string]$_.Value; Detail = [string]$_.Detail } }
    })
}

$valueTypes = 'String', 'DWord', 'ExpandString', 'MultiString', 'QWord', 'Binary'

function Read-ValueType {
    for ($i = 0; $i -lt $valueTypes.Count; $i++) { Write-Host ('  {0}  {1}' -f ($i + 1), $valueTypes[$i]) }
    $answer = (Read-Host 'Type (Enter for String)').Trim()
    if ($answer -eq '') { return 'String' }
    if ($answer -match '^\d$' -and [int]$answer -ge 1 -and [int]$answer -le $valueTypes.Count) { return $valueTypes[[int]$answer - 1] }
    $match = $valueTypes | Where-Object { $_ -ieq $answer }
    if ($match) { return $match }
    throw "Unknown type '$answer'."
}

# Prompts for a value's new data. Returns the change description, or $null if nothing changed.
function Edit-Value($Sections, [string]$KeyPath, [string]$ValueName, [string]$ValueType) {
    $label = Get-ValueLabel $ValueName
    $source = Get-PickerSource $ValueName

    if ($source -and $ValueType -eq 'String') {
        $items = @(Get-PickerItems $source)
        if ($items.Count) {
            $width = ($items | ForEach-Object { $_.Value.Length } | Measure-Object -Maximum).Maximum
            Write-Host ''
            Write-Host "$source for ${label}:"
            for ($i = 0; $i -lt $items.Count; $i++) {
                Write-Host ('  {0,3}  {1}  {2}' -f ($i + 1), $items[$i].Value.PadRight($width), $items[$i].Detail)
            }
            Write-Host '    0  (clear)'
            $answer = Read-Host 'Pick a number or type a value (Enter keeps the current value)'
            if ($answer -eq '') { return $null }
            if ($answer -match '^\d+$' -and [long]$answer -le $items.Count) {
                $picked = if ([long]$answer -eq 0) { '' } else { $items[[int]$answer - 1].Value }
                return Set-RegValue $Sections $KeyPath $ValueName $ValueType @($picked)
            }
            return Set-RegValue $Sections $KeyPath $ValueName $ValueType @($answer)
        }
        if (Test-ConfigList $source) { Write-Host "The $source list is empty; add entries under Lists in $ConfigPath." }
        else { Write-Host "No $source found on this PC." }
    }

    $hint = switch ($ValueType) {
        { $_ -in 'DWord', 'QWord' } { 'a number: decimal, -1, or 0x hex' }
        'MultiString' { 'items separated by |, ~ to clear' }
        'Binary' { 'hex bytes like 01,ff,a0, ~ to clear' }
        default { 'text, ~ to clear' }
    }
    $answer = Read-Host "New value for $label ($hint; Enter keeps the current value)"
    if ($answer -eq '') { return $null }

    $data = if ($answer -eq '~') { if ($ValueType -eq 'MultiString') { @() } else { @('') } }
            elseif ($ValueType -eq 'MultiString') { @($answer -split '\|' | ForEach-Object { $_.Trim() }) }
            else { @($answer) }
    Set-RegValue $Sections $KeyPath $ValueName $ValueType $data
}

function Select-Key($Sections, [string]$Current) {
    $paths = @($Sections | Where-Object { -not $_.Delete } | ForEach-Object { $_.Path })
    Write-Host ''
    for ($i = 0; $i -lt $paths.Count; $i++) {
        $mark = if ($paths[$i] -ieq $Current) { '*' } else { ' ' }
        Write-Host ('  {0,3} {1} {2}' -f ($i + 1), $mark, $paths[$i])
    }
    $answer = (Read-Host 'Key number, or a new subkey path under the managed key (Enter keeps the current key)').Trim()
    if ($answer -eq '') { return $Current }
    if ($answer -match '^\d+$' -and [long]$answer -ge 1 -and [long]$answer -le $paths.Count) { return $paths[[int]$answer - 1] }
    Resolve-EditPath $answer
}

function Invoke-InteractiveEdit {
    $sections = Read-RegDocument
    $keyPath = Resolve-EditPath $Path
    $changes = New-Object System.Collections.Generic.List[string]

    while ($true) {
        $section = Find-ValueSection $sections $keyPath
        $entries = @(if ($section) { $section.Entries | Where-Object { $null -ne $_.Name } })

        Write-Host ''
        Write-Host "[$keyPath]" -ForegroundColor Cyan
        if (-not $entries) { Write-Host '  (no values)' }
        $width = ($entries | ForEach-Object { (Get-ValueLabel $_.Name).Length } | Measure-Object -Maximum).Maximum
        for ($i = 0; $i -lt $entries.Count; $i++) {
            $info = ConvertFrom-RegEntry $entries[$i].Text
            $line = '  {0,3}  {1}  {2,-12} {3}' -f ($i + 1), (Get-ValueLabel $entries[$i].Name).PadRight($width), $info.Type, $info.Display
            if ($info.Type -eq 'Delete') { Write-Host $line -ForegroundColor DarkYellow } else { Write-Host $line }
        }
        Write-Host ''
        Write-Host '  <number> edit   A add value   D <number> delete value   K change key   Q finish' -ForegroundColor DarkGray
        $choice = (Read-Host 'Choose').Trim()

        $change = $null
        try {
            if ($choice -match '^\d+$') {
                $n = [long]$choice
                if ($n -lt 1 -or $n -gt $entries.Count) { Write-Warning "There is no value $choice."; continue }
                $entry = $entries[$n - 1]
                $type = Get-EntryType $entry.Text
                if (-not $type) { Write-Host "$(Get-ValueLabel $entry.Name) has no type yet; pick one:"; $type = Read-ValueType }
                $change = Edit-Value $sections $keyPath $entry.Name $type
            }
            elseif ($choice -match '^a$') {
                $newName = Read-Host 'New value name (@ for the (Default) value)'
                if ($newName -eq '') { continue }
                if ($newName -eq '@') { $newName = '' }
                $change = Edit-Value $sections $keyPath $newName (Read-ValueType)
            }
            elseif ($choice -match '^d\s*(\d+)$') {
                $n = [long]$Matches[1]
                if ($n -lt 1 -or $n -gt $entries.Count) { Write-Warning "There is no value $n."; continue }
                $valueName = $entries[$n - 1].Name
                if ((Read-Host "Delete $(Get-ValueLabel $valueName)? [y/N]") -match '^y') {
                    $change = Remove-RegValue $sections $keyPath $valueName
                }
            }
            elseif ($choice -match '^k$') {
                $keyPath = Select-Key $sections $keyPath
                continue
            }
            elseif ($choice -match '^q$') {
                break
            }
            elseif ($choice -ne '') {
                Write-Warning "Unknown choice '$choice'."
            }
        }
        catch {
            Write-Warning $_.Exception.Message
            continue
        }

        if ($change) {
            Write-RegDocument $sections
            $changes.Add($change)
            Write-Host "Saved to file: $change" -ForegroundColor Green
        }
        elseif ($choice -match '^\d+$|^a$') {
            Write-Host 'Nothing changed.'
        }
    }

    if (-not $changes.Count) { Write-Host 'No changes made.'; return }
    Write-Host ''
    Write-Host "$($changes.Count) change(s) saved to $file"

    if ((Read-Host "Apply them to this PC's registry now (Import)? [y/N]") -match '^y') {
        try { Invoke-Import } catch { Write-Warning $_.Exception.Message }
    }

    if ($script:openedFrom) {
        Write-Host "This is a copy of $script:openedFrom. Use 8 on the main menu to save it to $regDir."
        return
    }

    $doCommit = $Commit -or ((Read-Host 'Commit the file to git? [y/N]') -match '^y')
    if ($doCommit) {
        if (-not $Push) { $script:Push = (Read-Host 'Push to GitHub as well? [y/N]') -match '^y' }
        $subject = if ($changes.Count -eq 1) { $changes[0] } else { "Edit $($changes.Count) registry values" }
        $body = if ($changes.Count -gt 1) { "`n`n" + (($changes | ForEach-Object { "- $_" }) -join "`n") } else { '' }
        Invoke-GitSync ($subject + $body)
    }
}

# ---------------------------------------------------------------- main menu

# Folder the menu lists .reg files from and saves new ones to.
$regDir = Split-Path -Parent $file

# Set while the working file is a temporary copy of a .reg file opened from another folder.
$script:openedFrom = $null

# Compares the working file with the live registry. Returns $true when they match.
function Show-Status {
    $saved = Read-RegFile $file
    if ($null -eq $saved) { Write-Host "No saved file at $file"; return $false }
    $missing = @($keys | Where-Object { -not (Test-Path -LiteralPath "Registry::$_") })
    if ($missing) {
        Write-Host "Not in this machine's registry: $($missing -join ', '). Import would create it from the file."
        return $false
    }
    $live = Get-RegSnapshot $keys
    if ($live -ceq $saved) { Write-Host 'Registry matches the saved file.'; return $true }

    $diff = Compare-Object ($saved -split "`r?`n") ($live -split "`r?`n") -CaseSensitive
    foreach ($d in $diff) {
        $label = if ($d.SideIndicator -eq '<=') { 'file only: ' } else { 'live only: ' }
        Write-Host ($label + $d.InputObject)
    }
    $false
}

# Top-level keys in a parsed file (keys whose parent isn't also in the file).
function Get-RootKeys($Sections) {
    $paths = @($Sections | ForEach-Object { $_.Path })
    @($paths | Where-Object {
        $p = $_
        -not ($paths | Where-Object { $_ -ine $p -and (Test-UnderPath $p $_) })
    } | Select-Object -Unique)
}

# Makes another .reg file the one Edit / Compare / Import work on (for this session).
function Set-WorkingFile([string]$NewFile) {
    $roots = @(Get-RootKeys (ConvertFrom-RegText (Read-RegFile $NewFile) $NewFile))
    if (-not $roots) { throw "$NewFile has no registry keys in it." }
    $script:file = $NewFile
    $script:keys = $roots
    $script:managedRoots = $roots
    $script:openedFrom = $null
    Write-Host "Working file is now $NewFile" -ForegroundColor Green
}

# Opens a .reg file from anywhere (or picks one from a folder) as the working file. Edits go to a
# temporary copy, so the original is never changed; Save-WorkingFileToRegDir keeps the result.
function Open-ExternalRegFile {
    $answer = (Read-Host 'Path of a .reg file, or a folder to list (you can drag it into this window)').Trim().Trim('"').Trim("'")
    if (-not $answer) { return }
    if (-not (Test-Path -LiteralPath $answer)) { throw "Not found: $answer" }

    $item = Get-Item -LiteralPath $answer
    if ($item.PSIsContainer) {
        $files = @(Get-ChildItem -LiteralPath $item.FullName -Filter *.reg -File | Sort-Object Name)
        if (-not $files) { Write-Host "No .reg files in $($item.FullName)"; return }
        Write-Host ''
        Write-Host ".reg files in $($item.FullName):" -ForegroundColor Cyan
        for ($i = 0; $i -lt $files.Count; $i++) {
            Write-Host ('  {0,3}  {1}  {2:yyyy-MM-dd HH:mm}' -f ($i + 1), $files[$i].Name, $files[$i].LastWriteTime)
        }
        $pick = (Read-Host 'Number to open (Enter to go back)').Trim()
        if (-not $pick) { return }
        if ($pick -notmatch '^\d+$' -or [long]$pick -lt 1 -or [long]$pick -gt $files.Count) { throw "There is no file $pick." }
        $item = $files[[int]$pick - 1]
    }
    $source = $item.FullName

    # Files already in the registry folder are edited in place, as with option 1.
    if (Test-UnderPath $source $regDir) { Set-WorkingFile $source; return }

    $text = Read-RegFile $source
    if ($text -notmatch '^Windows Registry Editor Version 5\.00') {
        throw "$source isn't a Windows Registry Editor 5.00 file. Export it again from regedit as a 'Registration Files (*.reg)' file."
    }
    $copy = Join-Path ([IO.Path]::GetTempPath()) "RegManager\$($item.Name)"
    Write-RegFile $copy $text
    Set-WorkingFile $copy
    $script:openedFrom = $source
    Write-Host "Opened a copy of $source; the original won't be changed."
    Write-Host 'Edit it with 4, apply it with 6, then save it to the registry folder with 8.'
}

# Asks for a file name in the registry folder. Returns the full path, or $null if the person
# declined to overwrite an existing file.
function Read-RegDirTarget([string]$Suggested) {
    $name = (Read-Host "File name in $regDir (Enter for $Suggested)").Trim().Trim('"')
    if (-not $name) { $name = $Suggested }
    if (-not $name.EndsWith('.reg', [StringComparison]::OrdinalIgnoreCase)) { $name += '.reg' }
    $target = Join-Path $regDir $name
    if ((Test-Path -LiteralPath $target) -and (Read-Host "$name already exists. Overwrite? [y/N]") -notmatch '^y') { return $null }
    $target
}

# Saves the working file (with any edits) to the registry folder and makes the saved file the
# working file. Also works as "save as" for a file that is already there.
function Save-WorkingFileToRegDir {
    $from = $script:openedFrom
    $target = Read-RegDirTarget (Split-Path -Leaf $(if ($from) { $from } else { $file }))
    if (-not $target) { return }
    if ($target -ieq $file) { Write-Host "That is the working file; it's already saved."; return }

    Write-RegFile $target (Read-RegFile $file)
    Write-Host "Saved to $target" -ForegroundColor Green
    Set-WorkingFile $target

    if ((Read-Host 'Commit it to git? [y/N]') -match '^y') {
        if (-not $Push) { $script:Push = (Read-Host 'Push to GitHub as well? [y/N]') -match '^y' }
        $leaf = Split-Path -Leaf $target
        Invoke-GitSync $(if ($from) { "Save $leaf (from $(Split-Path -Leaf $from))" } else { "Save $leaf" })
    }
}

function Show-RegFiles {
    $files = @(Get-ChildItem -LiteralPath $regDir -Filter *.reg -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object { $_.DirectoryName -ne $regDir }, Name)
    if (-not $files) { Write-Host "No .reg files in $regDir"; return }

    Write-Host ''
    Write-Host ".reg files in ${regDir}:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $files.Count; $i++) {
        $f = $files[$i]
        $mark = if ($f.FullName -ieq $file) { '*' } else { ' ' }
        $summary = try {
            $sections = ConvertFrom-RegText (Read-RegFile $f.FullName) $f.FullName
            $valueCount = @($sections | ForEach-Object { $_.Entries } | Where-Object { $null -ne $_.Name }).Count
            "$((Get-RootKeys $sections) -join ', ')  ($($sections.Count) keys, $valueCount values)"
        }
        catch { '(could not be read)' }
        $relative = $f.FullName.Substring($regDir.Length).TrimStart('\')
        Write-Host ('  {0,3} {1} {2}  {3:yyyy-MM-dd HH:mm}' -f ($i + 1), $mark, $relative, $f.LastWriteTime)
        Write-Host "          $summary" -ForegroundColor DarkGray
    }
    Write-Host '  (* = working file)' -ForegroundColor DarkGray

    $answer = (Read-Host 'Number to make it the working file (Enter to go back)').Trim()
    if ($answer -match '^\d+$' -and [long]$answer -ge 1 -and [long]$answer -le $files.Count) {
        Set-WorkingFile $files[[int]$answer - 1].FullName
    }
    elseif ($answer) { Write-Warning "There is no file $answer." }
}

function Show-Printers {
    $printers = @(Get-CimInstance Win32_Printer | Sort-Object Name | ForEach-Object {
        [pscustomobject]@{
            Computer = $env:COMPUTERNAME
            Name     = $_.Name
            Driver   = $_.DriverName
            Port     = $_.PortName
            Default  = if ($_.Default) { 'Yes' } else { '' }
            Shared   = if ($_.Shared) { $_.ShareName } else { '' }
        }
    })
    if (-not $printers) { Write-Host 'No printers are installed.'; return }

    Write-Host ''
    Write-Host 'Installed printers:' -ForegroundColor Cyan
    $rows = for ($i = 0; $i -lt $printers.Count; $i++) {
        $p = $printers[$i]
        [pscustomobject]@{
            '#'     = $i + 1
            Name    = $p.Name
            Driver  = $p.Driver
            Port    = if ($p.Port.Length -gt 40) { $p.Port.Substring(0, 37) + '...' } else { $p.Port }
            Default = $p.Default
            Shared  = $p.Shared
        }
    }
    $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host

    Write-Host '  A assign a printer to a registry value   S save to a file   Enter back' -ForegroundColor DarkGray
    switch -Regex ((Read-Host 'Choose').Trim()) {
        '^a$' { Set-PrinterValue $printers }
        '^s$' { Save-PrinterList $printers }
    }
}

# Value names that take a printer (they match a 'Printers' picker in the config).
function Test-PrinterValueName([string]$ValueName) {
    $ValueName -and (Get-PickerSource $ValueName) -eq 'Printers'
}

# Writes an installed printer into a value of a key you pick, and imports it straight away.
function Set-PrinterValue($Printers) {
    $answer = (Read-Host 'Printer number').Trim()
    if ($answer -notmatch '^\d+$' -or [long]$answer -lt 1 -or [long]$answer -gt $Printers.Count) {
        if ($answer) { Write-Warning "There is no printer $answer." }
        return
    }
    $printer = $Printers[[int]$answer - 1].Name

    $keyPath = Read-KeyChoice
    if (-not $keyPath) { return }
    $onPC = Test-Path -LiteralPath "Registry::$keyPath"

    # Printer values: from the live key, else from the working file's copy of it, else the
    # printer value names anywhere in the working file (the same program's other key).
    $sections = @(try { ConvertFrom-RegText (Read-RegFile $file) $file } catch { })
    $saved = @($sections | Where-Object { -not $_.Delete -and $_.Path -ieq $keyPath } |
        ForEach-Object { $_.Entries } | Where-Object { $null -ne $_.Name } | ForEach-Object { $_.Name })
    $live = @{}
    if ($onPC) {
        $k = Open-RegKey $keyPath
        try { foreach ($n in $k.GetValueNames()) { $live[$n] = "$($k.GetValue($n))" } } finally { $k.Dispose() }
    }
    $names = @(@($live.Keys) + $saved | Where-Object { Test-PrinterValueName $_ } | Sort-Object -Unique)
    if (-not $names) {
        $names = @($sections | ForEach-Object { $_.Entries } | Where-Object { Test-PrinterValueName $_.Name } |
            ForEach-Object { $_.Name } | Sort-Object -Unique)
    }

    Write-Host ''
    Write-Host "[$keyPath]" -ForegroundColor Cyan
    if (-not $onPC) { Write-Host "  Not on this PC yet; importing will create it." -ForegroundColor DarkYellow }
    $width = ($names | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
    for ($i = 0; $i -lt $names.Count; $i++) {
        $current = if ($live.ContainsKey($names[$i])) { '"' + $live[$names[$i]] + '"' } else { '' }
        Write-Host ('  {0,3}  {1}  {2}' -f ($i + 1), $names[$i].PadRight($width), $current)
    }
    Write-Host '    N  another value name'
    $pick = (Read-Host "Value to set to '$printer' (Enter to go back)").Trim()
    $valueName = if ($pick -match '^\d+$' -and [long]$pick -ge 1 -and [long]$pick -le $names.Count) { $names[[int]$pick - 1] }
                 elseif ($pick -match '^n$') { (Read-Host 'Value name').Trim() }
                 elseif ($pick) { Write-Warning "There is no value $pick."; $null }
    if (-not $valueName) { return }

    if ((Read-Host "Set $valueName to '$printer' in this PC's registry? [Y/n]") -match '^n') { return }

    # Import just this one value.
    $entry = Format-RegEntry $valueName 'String' @($printer)
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "RegManager-printer-$PID.reg"
    try {
        Write-RegFile $tmp ("Windows Registry Editor Version 5.00`r`n`r`n[$keyPath]`r`n$entry`r`n")
        Invoke-RegImport $tmp ($keyPath -match '^HKEY_LOCAL_MACHINE')
    }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
    $change = "Set $keyPath\$valueName (String) = $printer"
    Write-Host "Done: $change" -ForegroundColor Green

    # Keep the working file in step when it holds this key.
    if ($managedRoots | Where-Object { Test-UnderPath $keyPath $_ }) {
        $doc = Read-RegDocument
        [void](Set-RegValue $doc $keyPath $valueName 'String' @($printer))
        Write-RegDocument $doc
        Write-Host "Also saved to $(Split-Path -Leaf $file)."
        if (-not $script:openedFrom -and (Read-Host 'Commit the file to git? [y/N]') -match '^y') {
            if (-not $Push) { $script:Push = (Read-Host 'Push to GitHub as well? [y/N]') -match '^y' }
            Invoke-GitSync $change
        }
    }
}

$reportDir = Join-Path $scriptDir 'reports'

# Asks where to save a report (default: reports\<name>-<PC>-<time>.<ext>). Returns the path,
# or $null if the person declined to overwrite an existing file.
function Read-ReportPath([string]$BaseName, [string]$Extension) {
    $safe = $BaseName -replace '[\\/:*?"<>|]', '_'
    $suggested = Join-Path $reportDir ('{0}-{1}-{2}{3}' -f $safe, $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd-HHmm'), $Extension)
    $target = (Read-Host "Save to (Enter for $suggested)").Trim().Trim('"')
    if (-not $target) { $target = $suggested }
    if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path $reportDir $target }
    if (-not [IO.Path]::GetExtension($target)) { $target += $Extension }
    if ((Test-Path -LiteralPath $target) -and (Read-Host "$target already exists. Overwrite? [y/N]") -notmatch '^y') { return $null }

    $dir = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $target
}

# Writes rows as .csv (opens in Excel) or, for a .txt path, as a plain table.
function Write-Report($Rows, [string]$Target, [string]$GroupBy) {
    if ([IO.Path]::GetExtension($Target) -ieq '.txt') {
        $table = if ($GroupBy) {
            $Rows | Format-Table -GroupBy $GroupBy -AutoSize -Property ($Rows[0].PSObject.Properties.Name | Where-Object { $_ -ne $GroupBy })
        }
        else { $Rows | Format-Table -AutoSize }
        $table | Out-String -Width 400 | Set-Content -LiteralPath $Target -Encoding UTF8
    }
    else {
        $Rows | Export-Csv -LiteralPath $Target -NoTypeInformation -Encoding UTF8
    }
}

function Save-PrinterList($Printers) {
    $target = Read-ReportPath 'printers' '.csv'
    if (-not $target) { return }
    Write-Report $Printers $target
    Write-Host "Saved $($Printers.Count) printer(s) to $target" -ForegroundColor Green
}

# Accepts HKLM\..., HKEY_LOCAL_MACHINE\..., HKLM:\... or Registry::... forms.
function ConvertTo-RegKeyPath([string]$P) {
    $P = $P.Trim().Trim('"') -replace '^(Microsoft\.PowerShell\.Core\\)?Registry::', ''
    $P = $P -replace '^(HK[A-Z_]+):\\?', '$1\'
    ConvertTo-FullRegPath $P
}

function Format-LiveValue($Key, [string]$ValueName) {
    $kind = $Key.GetValueKind($ValueName)
    $v = $Key.GetValue($ValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    # Text: the data without display quoting, for reports.
    $text = switch ($kind.ToString()) {
        { $_ -in 'String', 'ExpandString' } { "$v" }
        'MultiString' { @($v) -join ' | ' }
        default { if ($v -is [byte[]]) { @($v | ForEach-Object { $_.ToString('x2') }) -join ',' } else { $null } }
    }
    $display = switch ($kind.ToString()) {
        { $_ -in 'String', 'ExpandString' } { '"' + $v + '"' }
        'DWord' {
            $u = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$v), 0)
            if ($v -lt 0) { "$v (0x$($u.ToString('x8')))" } else { "$v (0x$($u.ToString('x')))" }
        }
        'QWord' { "$v" }
        'MultiString' { if ($v) { ($v | ForEach-Object { '"' + $_ + '"' }) -join ' | ' } else { '(empty)' } }
        default {
            if ($v -is [byte[]]) {
                $shown = @($v | Select-Object -First 16 | ForEach-Object { $_.ToString('x2') }) -join ','
                if ($v.Count -gt 16) { "$shown,... ($($v.Count) bytes)" } elseif ($shown) { $shown } else { '(empty)' }
            }
            else { "$v" }
        }
    }
    if ($null -eq $text) { $text = $display }
    [pscustomobject]@{ Type = $kind.ToString(); Display = $display; Text = $text }
}

# One row per value for a live key and all its subkeys (keys without values get one empty row).
function Get-LiveKeyRows([string]$KeyPath) {
    $key = Open-RegKey $KeyPath
    try {
        $names = @($key.GetValueNames())
        foreach ($n in $names) {
            $info = Format-LiveValue $key $n
            [pscustomobject]@{ Computer = $env:COMPUTERNAME; Key = $KeyPath; Name = (Get-ValueLabel $n); Type = $info.Type; Value = $info.Text }
        }
        if (-not $names) { [pscustomobject]@{ Computer = $env:COMPUTERNAME; Key = $KeyPath; Name = ''; Type = ''; Value = '' } }
        $subkeys = @($key.GetSubKeyNames() | Sort-Object)
    }
    finally { $key.Dispose() }

    foreach ($s in $subkeys) {
        try { Get-LiveKeyRows "$KeyPath\$s" }
        catch { Write-Warning "Skipped $KeyPath\${s}: $($_.Exception.Message)" }
    }
}

function Save-KeyReport([string]$KeyPath, [string]$Extension) {
    $target = Read-ReportPath ($KeyPath -split '\\')[-1] $Extension
    if (-not $target) { return }
    $rows = @(Get-LiveKeyRows $KeyPath)
    Write-Report $rows $target 'Key'
    $keyCount = @($rows | Select-Object -ExpandProperty Key -Unique).Count
    Write-Host "Saved $KeyPath ($keyCount key(s), $(@($rows | Where-Object Name).Count) value(s)) to $target" -ForegroundColor Green
}

function Save-LiveKey([string]$KeyPath) {
    Write-Host '  1  .reg file   (can be edited and imported)'
    Write-Host '  2  CSV         (opens in Excel)'
    Write-Host '  3  Text'
    switch ((Read-Host 'Save as (Enter for 1)').Trim()) {
        { $_ -in '', '1' } { Save-KeyToFile $KeyPath }
        '2' { Save-KeyReport $KeyPath '.csv' }
        '3' { Save-KeyReport $KeyPath '.txt' }
        default { Write-Warning "Unknown choice '$_'." }
    }
}

# Saves a live key (with its subkeys) to a new .reg file in the registry folder.
function Save-KeyToFile([string]$KeyPath) {
    $target = Read-RegDirTarget ((($KeyPath -split '\\')[-1] -replace '[\\/:*?"<>|]', '_') + '.reg')
    if (-not $target) { return }

    Write-RegFile $target (Get-RegSnapshot @($KeyPath))
    Write-Host "Saved $KeyPath to $target" -ForegroundColor Green
    if ((Read-Host 'Make it the working file? [Y/n]') -notmatch '^n') { Set-WorkingFile $target }
}

# For a key missing from this PC: offers to show it (and its subkeys) as saved in the working file.
function Show-SavedKey([string]$KeyPath) {
    $sections = @(try { ConvertFrom-RegText (Read-RegFile $file) $file } catch { })
    $matching = @($sections | Where-Object { -not $_.Delete -and (Test-UnderPath $_.Path $KeyPath) })
    if (-not $matching) { return }
    if ((Read-Host "Show the copy saved in $(Split-Path -Leaf $file)? [Y/n]") -match '^n') { return }

    foreach ($s in $matching) {
        $entries = @($s.Entries | Where-Object { $null -ne $_.Name })
        Write-Host ''
        Write-Host "[$($s.Path)]  (from $(Split-Path -Leaf $file))" -ForegroundColor Cyan
        if (-not $entries) { Write-Host '  (no values)' }
        $width = ($entries | ForEach-Object { (Get-ValueLabel $_.Name).Length } | Measure-Object -Maximum).Maximum
        foreach ($e in $entries) {
            $info = ConvertFrom-RegEntry $e.Text
            Write-Host ('  {0}  {1,-12} {2}' -f (Get-ValueLabel $e.Name).PadRight($width), $info.Type, $info.Display)
        }
    }
    Write-Host ''
    Read-Host 'Enter to go back' | Out-Null
}

# Lists ViewKeys from the config, then the working file's keys, and asks for one by number (or
# a typed key). Returns the full key path, or $null for Enter.
function Read-KeyChoice {
    $choices = New-Object System.Collections.Generic.List[string]
    foreach ($k in @(@($config.ViewKeys) + @($keys) | Where-Object { $_ })) {
        $full = ConvertTo-RegKeyPath $k
        if ($full -and -not ($choices | Where-Object { $_ -ieq $full })) { $choices.Add($full) }
    }

    Write-Host ''
    Write-Host 'Registry keys:' -ForegroundColor Cyan
    for ($i = 0; $i -lt $choices.Count; $i++) {
        $note = if (Test-Path -LiteralPath "Registry::$($choices[$i])") { '' } else { '  (not on this PC)' }
        Write-Host ('  {0,3}  {1}' -f ($i + 1), $choices[$i]) -NoNewline
        Write-Host $note -ForegroundColor DarkYellow
    }
    $answer = (Read-Host 'Number, or type another key (Enter to go back)').Trim()
    if (-not $answer) { return $null }
    $keyPath = if ($answer -match '^\d+$' -and [long]$answer -ge 1 -and [long]$answer -le $choices.Count) {
        $choices[[int]$answer - 1]
    }
    else { ConvertTo-RegKeyPath $answer }
    if (-not $keyPath) { throw "'$answer' isn't a number in the list or a key starting with a hive such as HKLM, HKCU or HKEY_LOCAL_MACHINE." }
    $keyPath
}

# Reads a key from this PC's registry; lets you open subkeys and save the key to a .reg file.
function Show-LiveKey {
    $keyPath = Read-KeyChoice
    if (-not $keyPath) { return }

    while ($true) {
        if (-not (Test-Path -LiteralPath "Registry::$keyPath")) {
            Write-Host ''
            Write-Host "[$keyPath]" -ForegroundColor Cyan
            Write-Host "  This key isn't in this PC's registry ($env:COMPUTERNAME)." -ForegroundColor DarkYellow
            Show-SavedKey $keyPath
            return
        }
        try { $key = Open-RegKey $keyPath }
        catch { Write-Warning $_.Exception.Message; return }
        try {
            $valueNames = @($key.GetValueNames())
            $subkeys = @($key.GetSubKeyNames() | Sort-Object)

            Write-Host ''
            Write-Host "[$keyPath]" -ForegroundColor Cyan
            if (-not $valueNames) { Write-Host '  (no values)' }
            $width = ($valueNames | ForEach-Object { (Get-ValueLabel $_).Length } | Measure-Object -Maximum).Maximum
            foreach ($n in $valueNames) {
                $info = Format-LiveValue $key $n
                Write-Host ('  {0}  {1,-12} {2}' -f (Get-ValueLabel $n).PadRight($width), $info.Type, $info.Display)
            }
            if ($subkeys) {
                Write-Host ''
                Write-Host '  Subkeys:'
                for ($i = 0; $i -lt $subkeys.Count; $i++) { Write-Host ('  {0,3}  {1}' -f ($i + 1), $subkeys[$i]) }
            }
        }
        finally { $key.Dispose() }

        Write-Host ''
        Write-Host '  <number> open subkey   .. parent key   S save to a file (.reg, .csv, .txt)   Enter back' -ForegroundColor DarkGray
        $choice = (Read-Host 'Choose').Trim()
        if ($choice -eq '') { return }
        elseif ($choice -match '^\d+$' -and [long]$choice -ge 1 -and [long]$choice -le $subkeys.Count) {
            $keyPath = "$keyPath\$($subkeys[[int]$choice - 1])"
        }
        elseif ($choice -eq '..') {
            if ($keyPath.Contains('\')) { $keyPath = $keyPath.Substring(0, $keyPath.LastIndexOf('\')) }
        }
        elseif ($choice -match '^s$') { Save-LiveKey $keyPath }
        else { Write-Warning "Unknown choice '$choice'." }
    }
}

function Show-MainMenu {
    while ($true) {
        Write-Host ''
        Write-Host 'Reg-Manager' -ForegroundColor Cyan
        Write-Host "  Working file: $file" -ForegroundColor DarkGray
        Write-Host "  Key:          $($keys -join ', ')" -ForegroundColor DarkGray
        if ($script:openedFrom) {
            Write-Host "  Opened from:  $script:openedFrom (not saved to the registry folder yet)" -ForegroundColor DarkYellow
        }
        Write-Host ''
        Write-Host '  1  Show available .reg files'
        Write-Host '  2  Show installed printers'
        Write-Host '  3  Show current PC registry key'
        Write-Host '  4  Edit the working .reg file'
        Write-Host '  5  Compare the working file with the registry'
        Write-Host '  6  Apply the working file to the registry (Import)'
        Write-Host '  7  Open a .reg file from another folder'
        Write-Host '  8  Save the working file to the registry folder'
        Write-Host '  Q  Quit'
        $choice = (Read-Host 'Choose').Trim()
        try {
            switch -Regex ($choice) {
                '^1$' { Show-RegFiles }
                '^2$' { Show-Printers }
                '^3$' { Show-LiveKey }
                '^4$' { Invoke-InteractiveEdit }
                '^5$' { [void](Show-Status) }
                '^6$' {
                    if ((Read-Host "Write $(Split-Path -Leaf $file) into this PC's registry? [y/N]") -match '^y') { Invoke-Import }
                }
                '^7$' { Open-ExternalRegFile }
                '^8$' { Save-WorkingFileToRegDir }
                '^q$' {
                    if ($script:openedFrom -and
                        (Read-Host "$(Split-Path -Leaf $script:openedFrom) hasn't been saved to the registry folder. Save it now? [Y/n]") -notmatch '^n') {
                        Save-WorkingFileToRegDir
                    }
                    return
                }
                '^$' { }
                default { Write-Warning "Unknown choice '$choice'." }
            }
        }
        catch {
            Write-Warning $_.Exception.Message
        }
    }
}

# ---------------------------------------------------------------- actions

$nameGiven = $PSBoundParameters.ContainsKey('Name')

function Get-ValueNameParam {
    if (-not $nameGiven) { throw "-Name is required for $Action. Use -Name '' for the (Default) value." }
    if ($Name -eq '@' -or $Name -ieq '(Default)') { '' } else { $Name }
}

function Save-Edit($Sections, [string]$Description) {
    Write-RegDocument $Sections
    Write-Host "$Description (in $file; run Import to apply)"
    if ($Commit) { Invoke-GitSync $Description }
}

switch ($Action) {
    'Menu' {
        Show-MainMenu
    }

    'Edit' {
        Invoke-InteractiveEdit
    }

    'Export' {
        Update-Snapshot
    }

    'Watch' {
        Watch-Registry
    }

    'Status' {
        if (Show-Status) { exit 0 } else { exit 1 }
    }

    'Import' {
        Invoke-Import
    }

    'Show' {
        $target = Resolve-EditPath $Path
        $found = $false
        foreach ($s in (Read-RegDocument)) {
            if (-not (Test-UnderPath $s.Path $target)) { continue }
            $found = $true
            Write-Host ('[' + $(if ($s.Delete) { '-' } else { '' }) + $s.Path + ']')
            foreach ($e in $s.Entries) { Write-Host $e.Text }
            Write-Host ''
        }
        if (-not $found) { Write-Host "$target is not in $file" }
    }

    'Set' {
        $target = Resolve-EditPath $Path
        $valueName = Get-ValueNameParam
        if (-not $PSBoundParameters.ContainsKey('Value')) { throw '-Value is required for Set.' }
        $sections = Read-RegDocument
        Save-Edit $sections (Set-RegValue $sections $target $valueName $Type $Value)
    }

    'RemoveValue' {
        $target = Resolve-EditPath $Path
        $valueName = Get-ValueNameParam
        $sections = Read-RegDocument
        Save-Edit $sections (Remove-RegValue $sections $target $valueName)
    }

    'RemoveKey' {
        $target = Resolve-EditPath $Path
        $sections = Read-RegDocument
        Save-Edit $sections (Remove-RegKey $sections $target)
    }
}
