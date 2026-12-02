# Shared helpers for the MSIX build and local-install scripts.
# Dot-source this file; it defines functions only and has no side effects.

function Get-WmtRepoRoot {
    param([string]$StartPath = $PSScriptRoot)

    return [System.IO.Path]::GetFullPath((Join-Path $StartPath ".."))
}

function Get-WmtSourceVersion {
    param([Parameter(Mandatory = $true)][string]$Path)

    $content = Get-Content -LiteralPath $Path -Raw
    $match = [regex]::Match(
        $content,
        '(?im)^\s*(?:\$(?:script:|global:|private:)?AppVersion)\s*=\s*(["'']?)(v?\d+(?:\.\d+){0,3})\1\s*(?:$|[;#])'
    )

    if (-not $match.Success) {
        throw "AppVersion was not found in source file: $Path"
    }

    return $match.Groups[2].Value.TrimStart("v")
}

function ConvertTo-WmtAppxVersion {
    param([Parameter(Mandatory = $true)][string]$Version)

    $match = [regex]::Match(([string]$Version).Trim(), '^v?(\d+(?:\.\d+){0,3})$')
    if (-not $match.Success) {
        throw "Invalid version '$Version'. MSIX versions use up to four numeric parts, for example 1.2.3.0."
    }

    $parts = @($match.Groups[1].Value.Split("."))
    while ($parts.Count -lt 4) { $parts += "0" }

    foreach ($part in $parts) {
        $value = 0
        if (-not [int]::TryParse($part, [ref]$value) -or $value -lt 0 -or $value -gt 65535) {
            throw "Invalid MSIX version '$Version': each part must be between 0 and 65535."
        }
    }

    return ($parts[0..3] -join ".")
}

function Find-WmtSdkTool {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$ExplicitPath,
        [string]$ToolsDirectory
    )

    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (-not (Test-Path -LiteralPath $ExplicitPath -PathType Leaf)) {
            throw "$Name was not found at the explicit path: $ExplicitPath"
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }

    if (-not [string]::IsNullOrWhiteSpace($ToolsDirectory)) {
        $candidate = Join-Path $ToolsDirectory $Name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }

    $command = Get-Command $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command -and $command.Source) { return $command.Source }

    $searchRoots = @(
        (Join-Path $env:ProgramFiles "Windows Kits\10\bin"),
        (Join-Path ${env:ProgramFiles(x86)} "Windows Kits\10\bin"),
        (Join-Path $env:USERPROFILE ".nuget\packages\microsoft.windows.sdk.buildtools"),
        (Join-Path (Get-WmtRepoRoot) "dist\msix\.tools")
    )

    foreach ($root in $searchRoots) {
        if ([string]::IsNullOrWhiteSpace($root) -or -not (Test-Path -LiteralPath $root -PathType Container)) { continue }

        $found = Get-ChildItem -LiteralPath $root -Filter $Name -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\' } |
            Sort-Object FullName -Descending |
            Select-Object -First 1

        if ($found) { return $found.FullName }
    }

    return $null
}

function Install-WmtSdkBuildTools {
    param(
        [Parameter(Mandatory = $true)][string]$Destination,
        [string]$Version = "10.0.28000.3231"
    )

    $extracted = Join-Path $Destination "extracted"
    $existing = Get-ChildItem -LiteralPath $extracted -Filter "makeappx.exe" -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\' } |
        Select-Object -First 1
    if ($existing) { return (Split-Path -Parent $existing.FullName) }

    if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
        New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    }

    $zipPath = Join-Path $Destination "Microsoft.Windows.SDK.BuildTools.$Version.zip"
    $url = "https://www.nuget.org/api/v2/package/Microsoft.Windows.SDK.BuildTools/$Version"
    Write-Host "Downloading Microsoft.Windows.SDK.BuildTools $Version from nuget.org..."
    Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing

    try {
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extracted -Force
    }
    finally {
        Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
    }

    $makeappx = Get-ChildItem -LiteralPath $extracted -Filter "makeappx.exe" -File -Recurse |
        Where-Object { $_.FullName -match '\\x64\\' } |
        Sort-Object FullName -Descending |
        Select-Object -First 1

    if (-not $makeappx) {
        throw "The BuildTools package was extracted, but makeappx.exe was not found under $extracted."
    }

    return (Split-Path -Parent $makeappx.FullName)
}

function Assert-WmtExeNotElevated {
    param([Parameter(Mandatory = $true)][string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $text = [System.Text.Encoding]::ASCII.GetString($bytes)

    if ($text -match 'requireAdministrator' -or $text -match 'highestAvailable') {
        throw "The executable embeds an elevation-requesting manifest and cannot be used in a Store MSIX. Rebuild it without PS2EXE's -RequireAdmin switch."
    }
    if ($text -match 'requestedExecutionLevel' -and $text -notmatch 'asInvoker') {
        throw "The executable manifest requests a non-asInvoker execution level. Rebuild it without PS2EXE's -RequireAdmin switch."
    }
    # PS2EXE emits no application manifest at all unless RequireAdmin is used.
    # Windows treats a missing requestedExecutionLevel as asInvoker, which is
    # exactly what the Store requires, so this is a pass rather than a warning.
    Write-Host "Confirmed no administrator execution level in $Path."
}

function Get-WmtMsixIdentity {
    param([Parameter(Mandatory = $true)][string]$ManifestPath)

    [xml]$manifest = Get-Content -LiteralPath $ManifestPath -Raw
    $identity = $manifest.Package.Identity
    if (-not $identity) { throw "The manifest does not contain a Package/Identity element: $ManifestPath" }

    return [pscustomobject]@{
        Name                  = [string]$identity.Name
        Publisher             = [string]$identity.Publisher
        Version               = [string]$identity.Version
        ProcessorArchitecture = [string]$identity.ProcessorArchitecture
        ApplicationId         = [string]$manifest.Package.Applications.Application.Id
    }
}

function Get-WmtMsixPackageIdentity {
    param([Parameter(Mandatory = $true)][string]$PackagePath)

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    $zip = [System.IO.Compression.ZipFile]::OpenRead($PackagePath)
    try {
        $entry = $zip.Entries | Where-Object { $_.FullName -eq "AppxManifest.xml" } | Select-Object -First 1
        if (-not $entry) { throw "AppxManifest.xml was not found inside $PackagePath" }

        $stream = $entry.Open()
        $reader = New-Object System.IO.StreamReader -ArgumentList $stream
        try { [xml]$manifest = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
    }
    finally {
        $zip.Dispose()
    }

    $identity = $manifest.Package.Identity
    if (-not $identity) { throw "The package manifest does not contain a Package/Identity element." }

    return [pscustomobject]@{
        Name                  = [string]$identity.Name
        Publisher             = [string]$identity.Publisher
        Version               = [string]$identity.Version
        ProcessorArchitecture = [string]$identity.ProcessorArchitecture
        ApplicationId         = [string]$manifest.Package.Applications.Application.Id
    }
}
