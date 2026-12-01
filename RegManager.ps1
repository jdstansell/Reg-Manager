<#
.SYNOPSIS
    Snapshot a registry area to a .reg file, keep the file in sync with live changes, and push it back.

.DESCRIPTION
    Export  - Read the configured key(s) and write them to the .reg file.
    Watch   - Export once, then rewrite the .reg file every time the key(s) change (Ctrl+C to stop).
    Status  - Compare the live registry with the saved .reg file and show the differences.
    Import  - Apply the saved .reg file to the registry (the current state is backed up first).

    Settings come from regmanager.json; -Key / -OutFile override it.

.EXAMPLE
    .\RegManager.ps1 Export
.EXAMPLE
    .\RegManager.ps1 Watch -Commit -Push
.EXAMPLE
    .\RegManager.ps1 Import -OutFile .\registry\other.reg
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('Export', 'Watch', 'Status', 'Import')]
    [string]$Action,

    # Registry key(s) to manage, e.g. 'HKCU\Software\MyApp'.
    [string[]]$Key,

    # The .reg file to read/write.
    [string]$OutFile,

    # Defaults to regmanager.json next to this script.
    [string]$ConfigPath,

    # Git-commit the .reg file after it changes (Export / Watch).
    [switch]$Commit,

    # Git-push after committing (implies -Commit).
    [switch]$Push,

    # Quiet period to wait after a change before re-exporting (Watch).
    [int]$DebounceMs
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- configuration

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $scriptDir 'regmanager.json' }

$config = [pscustomobject]@{ Keys = @(); OutputFile = 'registry\snapshot.reg'; DebounceMs = 1000 }
$configDir = $scriptDir
if (Test-Path -LiteralPath $ConfigPath) {
    $loaded = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    foreach ($p in $loaded.PSObject.Properties) { $config.($p.Name) = $p.Value }
    $configDir = Split-Path -Parent (Resolve-Path -LiteralPath $ConfigPath)
}

$keys = @(if ($Key) { $Key } else { $config.Keys }) | Where-Object { $_ }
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

# ---------------------------------------------------------------- helpers

$hives = @{
    'HKLM' = 'LocalMachine'; 'HKEY_LOCAL_MACHINE' = 'LocalMachine'
    'HKCU' = 'CurrentUser';  'HKEY_CURRENT_USER'  = 'CurrentUser'
    'HKCR' = 'ClassesRoot';  'HKEY_CLASSES_ROOT'  = 'ClassesRoot'
    'HKU'  = 'Users';        'HKEY_USERS'         = 'Users'
    'HKCC' = 'CurrentConfig'; 'HKEY_CURRENT_CONFIG' = 'CurrentConfig'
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

# Exports the keys and rewrites the file only if the content changed. Returns $true on change.
function Save-Snapshot {
    $text = Get-RegSnapshot $keys
    if ($text -ceq (Read-RegFile $file)) { return $false }
    Write-RegFile $file $text
    $true
}

function Invoke-GitSync {
    $dir = Split-Path -Parent $file
    $root = git -C $dir rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Warning "$file is not inside a git repository; skipping commit."; return }

    git -C $root add -- $file
    git -C $root diff --cached --quiet -- $file
    if ($LASTEXITCODE -eq 0) { return }

    git -C $root commit --quiet -m "Registry snapshot $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -- $file
    if ($LASTEXITCODE -ne 0) { Write-Warning 'git commit failed.'; return }
    Write-Host 'Committed snapshot.'

    if ($Push) {
        git -C $root push --quiet
        if ($LASTEXITCODE -ne 0) { Write-Warning 'git push failed.' } else { Write-Host 'Pushed.' }
    }
}

function Update-Snapshot {
    if (Save-Snapshot) {
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Saved $file"
        if ($Commit) { Invoke-GitSync }
    }
    else {
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] No changes."
    }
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
        Update-Snapshot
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

            Update-Snapshot
        }
    }
    finally {
        foreach ($w in $watchers) { $w.Key.Dispose(); $w.Event.Dispose() }
    }
}

# ---------------------------------------------------------------- actions

switch ($Action) {
    'Export' {
        Update-Snapshot
    }

    'Watch' {
        Watch-Registry
    }

    'Status' {
        $saved = Read-RegFile $file
        if ($null -eq $saved) { Write-Host "No saved file at $file"; exit 1 }
        $live = Get-RegSnapshot $keys
        if ($live -ceq $saved) { Write-Host 'Registry matches the saved file.'; exit 0 }

        $diff = Compare-Object ($saved -split "`r?`n") ($live -split "`r?`n") -CaseSensitive
        foreach ($d in $diff) {
            $label = if ($d.SideIndicator -eq '<=') { 'file only: ' } else { 'live only: ' }
            Write-Host ($label + $d.InputObject)
        }
        exit 1
    }

    'Import' {
        if (-not (Test-Path -LiteralPath $file)) { throw "File not found: $file" }

        $backupDir = Join-Path (Split-Path -Parent $file) 'backups'
        $backup = Join-Path $backupDir ('{0}.{1}.reg' -f [IO.Path]::GetFileNameWithoutExtension($file), (Get-Date -Format 'yyyyMMdd-HHmmss'))
        try {
            Write-RegFile $backup (Get-RegSnapshot $keys)
            Write-Host "Backed up current registry to $backup"
        }
        catch {
            Write-Warning "Could not back up current state: $_"
        }

        $r = Invoke-Reg import $file
        if ($r.ExitCode -ne 0) { throw "reg import failed: $($r.Output)" }
        Write-Host "Imported $file"
    }
}
