#Requires -Version 5.1
<#
.SYNOPSIS
    Installs the Windows Maintenance Tool MSIX for local testing.

.DESCRIPTION
    If the package is unsigned, this script creates (or reuses) a self-signed
    code-signing certificate whose subject matches the package publisher, signs
    the package, trusts the certificate for the current user, and installs it
    with Add-AppxPackage.

    This script is for local testing only. Microsoft Store submissions are
    signed by Microsoft; do not ship a self-signed package.

.PARAMETER PackagePath
    Path to the .msix. Defaults to the newest package in dist\msix.

.PARAMETER Uninstall
    Removes the installed package instead of installing it.

.PARAMETER SkipLaunch
    Installs without starting the app.

.EXAMPLE
    .\MSIX\Install-Msix.ps1

.EXAMPLE
    .\MSIX\Install-Msix.ps1 -PackagePath .\dist\msix\WindowsMaintenanceTool_1.0.0.0_x64.msix
#>
[CmdletBinding()]
param(
    [string]$PackagePath,
    [string]$Publisher,
    [string]$SigntoolPath,
    [string]$ToolsDirectory,
    [switch]$InstallBuildTools,
    [switch]$SkipLaunch,
    [switch]$Uninstall
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "MsixCommon.ps1")

$repoRoot = Get-WmtRepoRoot

if ([string]::IsNullOrWhiteSpace($PackagePath)) {
    $PackagePath = Get-ChildItem -LiteralPath (Join-Path $repoRoot "dist\msix") -Filter "*.msix" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1 -ExpandProperty FullName
}
if ([string]::IsNullOrWhiteSpace($PackagePath) -or -not (Test-Path -LiteralPath $PackagePath -PathType Leaf)) {
    throw "No MSIX package was found. Run MSIX\Build-Msix.ps1 first, or pass -PackagePath."
}
$PackagePath = (Resolve-Path -LiteralPath $PackagePath).Path

$identity = Get-WmtMsixPackageIdentity -PackagePath $PackagePath
if ([string]::IsNullOrWhiteSpace($Publisher)) { $Publisher = $identity.Publisher }
if ([string]::IsNullOrWhiteSpace($identity.ApplicationId)) { $identity.ApplicationId = "WMT" }

if ($Uninstall) {
    $installed = Get-AppxPackage -Name $identity.Name | Select-Object -First 1
    if (-not $installed) {
        Write-Host "Windows Maintenance Tool is not installed for this user."
        return
    }
    Remove-AppxPackage -Package $installed.PackageFullName
    Write-Host "Removed $($installed.PackageFullName)"
    return
}

function Add-WmtCertificateToStore {
    param(
        [Parameter(Mandatory = $true)]$Certificate,
        [ValidateSet("CurrentUser", "LocalMachine")][string]$Location = "CurrentUser"
    )

    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("TrustedPeople", $Location)
    $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    try {
        $existing = $store.Certificates | Where-Object { $_.Thumbprint -eq $Certificate.Thumbprint } | Select-Object -First 1
        if (-not $existing) { $store.Add($Certificate) }
    }
    finally {
        $store.Close()
    }
}

$signature = Get-AuthenticodeSignature -LiteralPath $PackagePath
$signerCertificate = $signature.SignerCertificate

if ($signature.Status -ne "Valid") {
    Write-Host "Package signature status is '$($signature.Status)'. Creating or reusing a self-signed test certificate for '$Publisher'..."
    $signerCertificate = Get-ChildItem Cert:\CurrentUser\My |
        Where-Object {
            $_.Subject -eq $Publisher -and
            $_.HasPrivateKey -and
            $_.NotAfter -gt (Get-Date) -and
            @($_.EnhancedKeyUsageList | Where-Object { [string]$_.ObjectId -eq "1.3.6.1.5.5.7.3.3" }).Count -gt 0
        } |
        Sort-Object NotAfter -Descending |
        Select-Object -First 1

    if (-not $signerCertificate) {
        $signerCertificate = New-SelfSignedCertificate `
            -Type CodeSigningCert `
            -Subject $Publisher `
            -CertStoreLocation "Cert:\CurrentUser\My" `
            -KeyUsage DigitalSignature `
            -KeyAlgorithm RSA `
            -KeyLength 2048 `
            -HashAlgorithm SHA256 `
            -NotAfter (Get-Date).AddYears(5)
    }

    $signtool = Find-WmtSdkTool -Name "signtool.exe" -ExplicitPath $SigntoolPath -ToolsDirectory $ToolsDirectory
    if (-not $signtool -and $InstallBuildTools) {
        $ToolsDirectory = Install-WmtSdkBuildTools -Destination (Join-Path $repoRoot "dist\msix\.tools")
        $signtool = Find-WmtSdkTool -Name "signtool.exe" -ToolsDirectory $ToolsDirectory
    }
    if (-not $signtool) {
        throw "signtool.exe was not found. Install the Windows SDK, pass -SigntoolPath, or rerun with -InstallBuildTools."
    }

    Write-Host "Signing package with $($signerCertificate.Thumbprint)..."
    & $signtool sign /fd SHA256 /sha1 $signerCertificate.Thumbprint $PackagePath
    if ($LASTEXITCODE -ne 0) {
        throw "signtool failed with exit code $LASTEXITCODE."
    }

    $testCertificatePath = Join-Path (Split-Path -Parent $PackagePath) "wmt-test-signing.cer"
    Export-Certificate -Cert $signerCertificate -FilePath $testCertificatePath -Force | Out-Null
    Write-Host "Exported the public test certificate to: $testCertificatePath"
}
else {
    Write-Host "Package is signed by: $($signerCertificate.Subject)"
}

if ($signature.Status -ne "Valid") {
    Add-WmtCertificateToStore -Certificate $signerCertificate -Location "CurrentUser"
    Write-Host "Trusted the signing certificate for the current user."
}

$isElevated = $false
try {
    $windowsIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $windowsPrincipal = New-Object System.Security.Principal.WindowsPrincipal($windowsIdentity)
    $isElevated = $windowsPrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}
catch {}

if ($isElevated -and $signature.Status -ne "Valid") {
    # LocalMachine\TrustedPeople is the store Windows checks first during
    # package deployment. Only possible from an elevated shell.
    Add-WmtCertificateToStore -Certificate $signerCertificate -Location "LocalMachine"
    Write-Host "Trusted the signing certificate for all users."
}

$unlock = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock" -ErrorAction SilentlyContinue
if ($unlock -and $unlock.AllowAllTrustedApps -eq 0 -and $unlock.AllowDevelopmentWithoutDevLicense -ne 1) {
    Write-Warning "Sideloading appears to be disabled. Enable Settings > System > For developers > Sideload apps, or run this script from an elevated shell once."
}

Write-Host "Installing $PackagePath..."
try {
    $addPackageArguments = @{
        Path                      = $PackagePath
        ForceUpdateFromAnyVersion = $true
        ErrorAction               = "Stop"
    }
    Add-AppxPackage @addPackageArguments
}
catch {
    $message = $_.Exception.Message
    if ($message -match "0x800B0109|root certificate|not trusted|trust") {
        $certificateHint = if (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $PackagePath) "wmt-test-signing.cer")) {
            "  .\MSIX\Enable-LocalTest.ps1 -CertificatePath `"$(Join-Path (Split-Path -Parent $PackagePath) 'wmt-test-signing.cer')`""
        }
        else {
            "  Import-Certificate -FilePath <certificate.cer> -CertStoreLocation Cert:\LocalMachine\TrustedPeople"
        }
        throw @"
Windows rejected the package signing certificate.

$message

If this shell is not elevated, open an administrator PowerShell and run:
$certificateHint

Or rerun this script from an elevated PowerShell so it can trust the
certificate in LocalMachine\TrustedPeople automatically.
"@
    }
    throw
}

$installed = Get-AppxPackage -Name $identity.Name | Select-Object -First 1
if (-not $installed) {
    throw "Add-AppxPackage succeeded, but the package was not found for the current user."
}

Write-Host "Installed: $($installed.PackageFullName)"
Write-Host "Install location: $($installed.InstallLocation)"

if (-not $SkipLaunch) {
    $launchTarget = "shell:AppsFolder\$($installed.PackageFamilyName)!$($identity.ApplicationId)"
    Write-Host "Launching $launchTarget"
    Start-Process -FilePath "explorer.exe" -ArgumentList $launchTarget
}
