<#
.SYNOPSIS
    Builds RegManager.exe from RegManager.ps1 with the ps2exe module.

.DESCRIPTION
    One-time setup (PowerShell, no administrator needed):
        Install-Module ps2exe -Scope CurrentUser

    RegManager.exe reads regmanager.json and the registry folder from its own folder, so keep it
    in the Reg-Manager folder (or copy those with it).
#>
$ErrorActionPreference = 'Stop'

if (-not (Get-Module -ListAvailable ps2exe)) {
    throw 'The ps2exe module is not installed. Run: Install-Module ps2exe -Scope CurrentUser'
}
Import-Module ps2exe

$params = @{
    inputFile    = Join-Path $PSScriptRoot 'RegManager.ps1'
    outputFile   = Join-Path $PSScriptRoot 'RegManager.exe'
    title        = 'Reg-Manager'
    description  = 'Edit and apply County Recorder System registry settings'
    product      = 'Reg-Manager'
    version      = '1.0.0.0'
    noConfigFile = $true
}
Invoke-ps2exe @params
Write-Host "Built $($params.outputFile)"
