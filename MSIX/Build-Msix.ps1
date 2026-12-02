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

function New-WmtStorePayloadSource {
    <#
    .SYNOPSIS
        Creates the Store-only source copy used to compile the MSIX payload.

    .DESCRIPTION
        The portable build keeps the full feature set. The Store payload must
        not contain activation-bypass or driver-signature-bypass code at all,
        even behind a hidden button or a runtime guard, because Store policy
        review can inspect the package contents. This function removes those
        code paths and fails the build if any identifying string survives.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    $text = [System.IO.File]::ReadAllText($SourcePath)

    # Use the PowerShell parser to remove whole functions, assignments, and
    # switch clauses. Regex deletion is unsafe here because the activation
    # helper contains nested braces at column zero.
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw "The source file did not parse before Store sanitization: $($parseErrors[0].Message)"
    }

    $removals = New-Object System.Collections.Generic.List[object]
    foreach ($node in $ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MASActivation'
            }, $true)) {
        $removals.Add([pscustomobject]@{ Start = $node.Extent.StartOffset; End = $node.Extent.EndOffset })
    }
    foreach ($node in $ast.FindAll({
                param($n)
                if ($n -is [System.Management.Automation.Language.AssignmentStatementAst]) {
                    $left = $n.Left
                    return ($left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                        @('btnUtilMas', 'btnPowerUserSigDriver') -contains $left.VariablePath.UserPath)
                }
                if ($n -is [System.Management.Automation.Language.IfStatementAst]) {
                    $conditionText = ([string]$n.Clauses[0].Item1.Extent.Text).Trim()
                    return ($conditionText -eq '$btnUtilMas' -or $conditionText -eq '$btnPowerUserSigDriver')
                }
                return $false
            }, $true)) {
        $removals.Add([pscustomobject]@{ Start = $node.Extent.StartOffset; End = $node.Extent.EndOffset })
    }
    foreach ($switchNode in $ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.SwitchStatementAst]
            }, $true)) {
        foreach ($clause in $switchNode.Clauses) {
            $condition = if ($clause.PSObject.Properties['Condition']) { $clause.Condition } else { $clause.Item1 }
            $body = if ($clause.PSObject.Properties['Body']) { $clause.Body } else { $clause.Item2 }
            if ($condition -and (([string]$condition.Extent.Text).Trim('"', "'") -eq 'btnPowerUserSigDriver')) {
                $removals.Add([pscustomobject]@{ Start = $condition.Extent.StartOffset; End = $body.Extent.EndOffset })
            }
        }
    }

    # Apply removals from the end of the file so earlier offsets stay valid.
    # Consume the trailing newline so the sanitized source keeps clean spacing.
    foreach ($removal in @($removals | Sort-Object -Property Start -Descending)) {
        $start = [int]$removal.Start
        $end = [int]$removal.End
        while ($end -lt $text.Length -and ($text[$end] -eq "`r" -or $text[$end] -eq "`n")) { $end++ }
        $text = $text.Remove($start, $end - $start)
    }

    $linePatterns = @(
        '^[ \t]*<Button Name="btnUtilMas".*?\r?\n',
        '^[ \t]*<Button Name="btnPowerUserSigDriver".*?\r?\n',
        '^[ \t]*Set-ButtonIcon "btnUtilMas".*?\r?\n',
        '^[ \t]*\$btnUtilMas = Get-Ctrl "btnUtilMas".*?\r?\n',
        '^[ \t]*if \(\$btnUtilMas\).*?\r?\n',
        '^[ \t]*if \(-not \$script:WmtIsPackaged\) \{ Add-SearchIndexEntry "btnUtilMas".*?\r?\n',
        '^[ \t]*Add-SearchIndexEntry "btnPowerUserSigDriver".*?\r?\n',
        '^[ \t]*btnUtilMas = ".*?".*?\r?\n',
        '^[ \t]*"btnPowerUserSigDriver"\s*=\s*@\{.*?\r?\n',
        '^[ \t]*\$tmBtn = Get-Ctrl "btnPowerUserSigDriver".*?\r?\n[ \t]*if \(\$tmBtn\).*?\r?\n'
    )
    foreach ($pattern in $linePatterns) {
        $text = [regex]::Replace($text, '(?m)' + $pattern, '')
    }

    $text = $text.Replace("'btnPowerUserSigDriver', ", "")
    $text = $text.Replace(", 'btnPowerUserSigDriver'", "")
    $text = [regex]::Replace($text, '@\("btnUtilMas",\s*"btnPowerUserSigDriver"\)', '@()')

    # Scoop's installer only needs -RunAsAdmin when WMT itself is elevated.
    # The Store payload runs at medium integrity, so drop the flag.
    $text = $text.Replace(' -RunAsAdmin', '')

    $forbidden = @(
        'massgrave',
        'get.activated.win',
        'AllowNonSignedDrivers',
        'Invoke-MASActivation',
        'btnUtilMas',
        'btnPowerUserSigDriver',
        '-RunAsAdmin'
    )
    $survivors = @($forbidden | Where-Object { $text.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($survivors.Count -gt 0) {
        throw "Store sanitization left forbidden payload strings: $($survivors -join ', '). Update New-WmtStorePayloadSource in MSIX\Build-Msix.ps1."
    }

    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors) | Out-Null
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        $messages = $parseErrors | ForEach-Object {
            "{0}:{1}: {2}" -f $_.Extent.StartLineNumber, $_.Extent.StartColumnNumber, $_.Message
        }
        throw "The Store payload source did not parse after sanitization:`r`n$($messages -join "`r`n")"
    }

    [System.IO.File]::WriteAllText($DestinationPath, $text, [System.Text.UTF8Encoding]::new($true))
    Write-Host "Store payload source sanitized: $DestinationPath"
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
    $storeSource = Join-Path $OutputDirectory "WMT-GUI.store.ps1"
    New-WmtStorePayloadSource -SourcePath (Join-Path $repoRoot "WMT-GUI.ps1") -DestinationPath $storeSource
    Write-Host "Building Store payload EXE without an administrator manifest..."
    & $buildExe -InputFile $storeSource -OutputFile $payloadExe -InstallPS2EXE:$InstallPS2EXE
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
