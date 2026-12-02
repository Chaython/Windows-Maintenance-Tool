#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Prepares a development machine to sideload the locally built WMT MSIX.

.DESCRIPTION
    Enables trusted-app sideloading and imports the self-signed test
    certificate into LocalMachine\TrustedPeople. Run this once from an
    elevated PowerShell when Windows reports 0x80073CFF or 0x800B0109 during
    local testing.

    This is a development convenience only. It is not part of the Store build
    and must not be required for Store-installed packages.
#>
[CmdletBinding()]
param(
    [string]$CertificatePath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($CertificatePath)) {
    $distDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) "dist\msix"
    $CertificatePath = Get-ChildItem -LiteralPath $distDirectory -Filter "*.cer" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1 -ExpandProperty FullName
}

if ([string]::IsNullOrWhiteSpace($CertificatePath) -or -not (Test-Path -LiteralPath $CertificatePath -PathType Leaf)) {
    throw "No test certificate was found. Run MSIX\Install-Msix.ps1 once to create and export wmt-test-signing.cer, then rerun this script."
}

$unlockKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock"
if (-not (Test-Path -LiteralPath $unlockKey)) {
    New-Item -Path $unlockKey -Force | Out-Null
}
New-ItemProperty -Path $unlockKey -Name "AllowAllTrustedApps" -PropertyType DWord -Value 1 -Force | Out-Null
Write-Host "Enabled trusted-app sideloading."

$imported = Import-Certificate -FilePath (Resolve-Path -LiteralPath $CertificatePath).Path -CertStoreLocation "Cert:\LocalMachine\TrustedPeople"
Write-Host "Imported signing certificate into LocalMachine\TrustedPeople: $($imported.Thumbprint)"
