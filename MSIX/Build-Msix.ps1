#Requires -Version 5.1
<#
.SYNOPSIS
    Builds the Microsoft Store MSIX package for Windows Maintenance Tool.

.DESCRIPTION
    Compiles WMT-GUI.ps1 with PS2EXE *without* the administrator manifest,
    stages the executable, manifest, and image assets, then packs the result
    with MakeAppx.exe.

    The portable release workflow passes -RequireAdmin to PS2EXE. This script
    deliberately does not: a Store package must launch at medium integrity and
    must never request UAC elevation.

.PARAMETER InstallBuildTools
    Downloads Microsoft.Windows.SDK.BuildTools from nuget.org when MakeAppx
    cannot be found on the machine.

.PARAMETER SkipExeBuild
    Reuses dist\msix\payload\WindowsMaintenanceTool.exe (or the portable
    dist\WindowsMaintenanceTool.exe) instead of compiling. The executable is
    still checked for a requireAdministrator manifest.

.PARAMETER Sign
    Signs the finished .msix. Supply -CertificatePath/-CertificatePassword or
    -CertificateThumbprint.

.EXAMPLE
    .\MSIX\Build-Msix.ps1 -InstallBuildTools

.EXAMPLE
    .\MSIX\Build-Msix.ps1 -MakeAppxPath "C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\makeappx.exe" -Sign -CertificatePath .\wmt-test.pfx -CertificatePassword test
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [string]$PackageName,
    [string]$Publisher,
    [string]$PublisherDisplayName,
    [string]$Version,
    [string]$MakeAppxPath,
    [string]$ToolsDirectory,
    [switch]$InstallBuildTools,
    [switch]$SkipExeBuild,
    [switch]$InstallPS2EXE,
    [switch]$Sign,
    [string]$CertificatePath,
    [string]$CertificatePassword,
    [string]$CertificateThumbprint,
    [string]$TimestampUrl = ""
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "MsixCommon.ps1")

$repoRoot = Get-WmtRepoRoot
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $repoRoot "dist\msix"
}
$OutputDirectory = [System.IO.Path]::GetFullPath($OutputDirectory)

$manifestTemplate = Join-Path $PSScriptRoot "AppxManifest.xml"
if (-not (Test-Path -LiteralPath $manifestTemplate -PathType Leaf)) {
    throw "Manifest template not found: $manifestTemplate"
}

$templateIdentity = Get-WmtMsixIdentity -ManifestPath $manifestTemplate
if ([string]::IsNullOrWhiteSpace($PackageName)) { $PackageName = $templateIdentity.Name }
if ([string]::IsNullOrWhiteSpace($Publisher)) { $Publisher = $templateIdentity.Publisher }
if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = Get-WmtSourceVersion -Path (Join-Path $repoRoot "WMT-GUI.ps1")
}
$appxVersion = ConvertTo-WmtAppxVersion -Version $Version

if ($PackageName -notmatch '^[A-Za-z0-9.\-]{3,50}$') {
    throw "Invalid package name '$PackageName'. Use 3-50 letters, digits, periods, or hyphens."
}
if ($Publisher -notmatch '^CN=') {
    throw "Invalid publisher '$Publisher'. Use the exact CN= value from Partner Center, for example CN=12345678-ABCD-...."
}

if ($InstallBuildTools) {
    $ToolsDirectory = Install-WmtSdkBuildTools -Destination (Join-Path $OutputDirectory ".tools")
}

$makeappx = Find-WmtSdkTool -Name "makeappx.exe" -ExplicitPath $MakeAppxPath -ToolsDirectory $ToolsDirectory
if (-not $makeappx) {
    throw @"
MakeAppx.exe was not found. Install the Windows SDK or run this script with
-InstallBuildTools to download Microsoft.Windows.SDK.BuildTools from nuget.org.
You can also pass -MakeAppxPath with the full path to makeappx.exe.
"@
}

if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
}

$payloadDir = Join-Path $OutputDirectory "payload"
if (-not (Test-Path -LiteralPath $payloadDir -PathType Container)) {
    New-Item -ItemType Directory -Path $payloadDir -Force | Out-Null
}
$payloadExe = Join-Path $payloadDir "WindowsMaintenanceTool.exe"

if (-not $SkipExeBuild) {
    $buildExe = Join-Path $repoRoot "PS2EXE\Build-Exe.ps1"
    Write-Host "Building Store payload EXE without an administrator manifest..."
    & $buildExe -OutputFile $payloadExe -InstallPS2EXE:$InstallPS2EXE
}
elseif (-not (Test-Path -LiteralPath $payloadExe -PathType Leaf)) {
    $payloadExe = Join-Path $repoRoot "dist\WindowsMaintenanceTool.exe"
}

if (-not (Test-Path -LiteralPath $payloadExe -PathType Leaf)) {
    throw "The payload executable was not found. Run without -SkipExeBuild or build dist\WindowsMaintenanceTool.exe first."
}
Assert-WmtExeNotElevated -Path $payloadExe

$stage = Join-Path $OutputDirectory "stage"
if (Test-Path -LiteralPath $stage) {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
New-Item -ItemType Directory -Path $stage -Force | Out-Null

Copy-Item -LiteralPath $payloadExe -Destination (Join-Path $stage "WindowsMaintenanceTool.exe")
$payloadConfig = "$payloadExe.config"
if (Test-Path -LiteralPath $payloadConfig -PathType Leaf) {
    Copy-Item -LiteralPath $payloadConfig -Destination (Join-Path $stage "WindowsMaintenanceTool.exe.config")
}

Copy-Item -LiteralPath (Join-Path $PSScriptRoot "Assets") -Destination (Join-Path $stage "Assets") -Recurse

foreach ($extra in @("LICENSE", "PRIVACY.md")) {
    $extraPath = Join-Path $repoRoot $extra
    if (Test-Path -LiteralPath $extraPath -PathType Leaf) {
        Copy-Item -LiteralPath $extraPath -Destination (Join-Path $stage $extra)
    }
}

[xml]$manifest = Get-Content -LiteralPath $manifestTemplate -Raw
$identityNode = $manifest.Package.Identity
$identityNode.SetAttribute("Name", $PackageName)
$identityNode.SetAttribute("Publisher", $Publisher)
$identityNode.SetAttribute("Version", $appxVersion)
if (-not [string]::IsNullOrWhiteSpace($PublisherDisplayName)) {
    $publisherNode = $manifest.Package.Properties.PublisherDisplayName
    if ($publisherNode) { $publisherNode.InnerText = $PublisherDisplayName }
}
$manifest.Save((Join-Path $stage "AppxManifest.xml"))

$msixPath = Join-Path $OutputDirectory ("WindowsMaintenanceTool_{0}_x64.msix" -f $appxVersion)
if (Test-Path -LiteralPath $msixPath) {
    Remove-Item -LiteralPath $msixPath -Force
}

Write-Host ""
Write-Host "Packing MSIX..."
Write-Host "  MakeAppx: $makeappx"
Write-Host "  Identity: $PackageName"
Write-Host "  Publisher: $Publisher"
Write-Host "  Version:  $appxVersion"
Write-Host "  Output:   $msixPath"
Write-Host ""

& $makeappx pack /d $stage /p $msixPath /o
if ($LASTEXITCODE -ne 0) {
    throw "MakeAppx failed with exit code $LASTEXITCODE."
}
if (-not (Test-Path -LiteralPath $msixPath -PathType Leaf)) {
    throw "MakeAppx reported success, but the package was not created: $msixPath"
}

if ($Sign) {
    $signtool = Find-WmtSdkTool -Name "signtool.exe" -ToolsDirectory $ToolsDirectory
    if (-not $signtool) {
        throw "Sign was requested, but signtool.exe was not found. Install the Windows SDK or pass -ToolsDirectory."
    }

    $signArguments = @("sign", "/fd", "SHA256")
    if (-not [string]::IsNullOrWhiteSpace($CertificatePath)) {
        if (-not (Test-Path -LiteralPath $CertificatePath -PathType Leaf)) {
            throw "Certificate file not found: $CertificatePath"
        }
        $signArguments += @("/f", (Resolve-Path -LiteralPath $CertificatePath).Path)
        if (-not [string]::IsNullOrWhiteSpace($CertificatePassword)) {
            $signArguments += @("/p", $CertificatePassword)
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($CertificateThumbprint)) {
        $signArguments += @("/sha1", $CertificateThumbprint)
    }
    else {
        throw "-Sign requires -CertificatePath (with -CertificatePassword if protected) or -CertificateThumbprint."
    }

    if (-not [string]::IsNullOrWhiteSpace($TimestampUrl)) {
        $signArguments += @("/tr", $TimestampUrl, "/td", "SHA256")
    }
    $signArguments += $msixPath

    Write-Host "Signing MSIX..."
    & $signtool @signArguments
    if ($LASTEXITCODE -ne 0) {
        throw "signtool failed with exit code $LASTEXITCODE."
    }
}

$hash = (Get-FileHash -LiteralPath $msixPath -Algorithm SHA256).Hash.ToLowerInvariant()
$sizeMb = [math]::Round((Get-Item -LiteralPath $msixPath).Length / 1MB, 2)

Write-Host ""
Write-Host "Built: $msixPath"
Write-Host "Size:  $sizeMb MB"
Write-Host "SHA256: $hash"
if (-not $Sign) {
    Write-Host ""
    Write-Host "The package is unsigned. Use MSIX\Install-Msix.ps1 for local testing, or sign it with a trusted certificate before distribution."
}
