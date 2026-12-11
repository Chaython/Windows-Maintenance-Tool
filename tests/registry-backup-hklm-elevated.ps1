#requires -Version 5.1
<#
.SYNOPSIS
    Manual elevated HKLM backup/restore validation for WMT.

.DESCRIPTION
    Creates sacrificial keys under
    HKLM\SOFTWARE\WMT_BackupValidation_<guid>, snapshots them independently,
    runs the exact production cleanup worker in an isolated runspace, verifies
    the deletions, restores the generated backup with reg.exe, and compares the
    restored trees against the snapshots.

    This script only touches keys below WMT_BackupValidation_* and deletes them
    again after a successful verification. It must run elevated; when it is not,
    it relaunches itself through UAC.

.PARAMETER SourcePath
    WMT-GUI.ps1 to extract the production worker and helpers from.

.PARAMETER ResultPath
    JSON result file. The transcript log uses the same base name with .log.
#>
[CmdletBinding()]
param(
    [switch]$Elevated,
    [string]$SourcePath,
    [string]$ResultPath
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($SourcePath)) {
    $SourcePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'WMT-GUI.ps1'
}
$SourcePath = [System.IO.Path]::GetFullPath($SourcePath)
if ([string]::IsNullOrWhiteSpace($ResultPath)) {
    $ResultPath = Join-Path ([System.IO.Path]::GetTempPath()) 'opencode\hklm-backup-validation-result.json'
}
$ResultPath = [System.IO.Path]::GetFullPath($ResultPath)
$LogPath = [System.IO.Path]::ChangeExtension($ResultPath, '.log')

function Test-IsAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return [bool]$principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { return $false }
}

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $Message
    Write-Host $line
    try { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 } catch {}
}

function Invoke-RegImport {
    param([string]$Path)
    $oldErrorActionPreference = $ErrorActionPreference
    try {
        # reg.exe writes its success message to stderr; PowerShell 5.1 turns
        # that into NativeCommandError when ErrorActionPreference is Stop.
        $ErrorActionPreference = 'Continue'
        & reg.exe import $Path 1>$null 2>$null | Out-Null
        return [int]$LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $oldErrorActionPreference
    }
}

function Invoke-RegExport {
    param([string]$Path, [string]$File)
    $oldErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & reg.exe export $Path $File /y 1>$null 2>$null | Out-Null
        return [int]$LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $oldErrorActionPreference
    }
}

# ---------------------------------------------------------------------------
# Outer stage: relaunch elevated and relay the result.
# ---------------------------------------------------------------------------
if (-not (Test-IsAdmin)) {
    if ($Elevated) { throw 'Elevation was requested but the process is not elevated.' }

    $logDirectory = Split-Path -Parent $LogPath
    if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
        New-Item -Path $logDirectory -ItemType Directory -Force | Out-Null
    }

    Write-Host 'Requesting elevation (UAC prompt)...'
    $powerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argumentList = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Elevated -SourcePath "{1}" -ResultPath "{2}"' -f $PSCommandPath, $SourcePath, $ResultPath
    try {
        $process = Start-Process -FilePath $powerShellExe -Verb RunAs -ArgumentList $argumentList -Wait -PassThru -WindowStyle Hidden
    }
    catch {
        Write-Host "Elevation failed or was cancelled: $($_.Exception.Message)"
        exit 1
    }

    Write-Host "Elevated validation exit code: $($process.ExitCode)"
    if (Test-Path -LiteralPath $ResultPath -PathType Leaf) {
        Get-Content -LiteralPath $ResultPath -Raw
    }
    else {
        Write-Host 'The elevated process produced no result file.'
    }
    if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
        Write-Host ''
        Write-Host '--- Elevated log ---'
        Get-Content -LiteralPath $LogPath
    }
    exit $process.ExitCode
}

if (-not [Environment]::Is64BitProcess) {
    throw 'The elevated validation must run as 64-bit Windows PowerShell.'
}
if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
    throw "WMT source file was not found: $SourcePath"
}

$logDirectory = Split-Path -Parent $LogPath
if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
    New-Item -Path $logDirectory -ItemType Directory -Force | Out-Null
}
Set-Content -LiteralPath $LogPath -Value ("WMT HKLM backup validation started $(Get-Date -Format o)") -Encoding UTF8

$result = [ordered]@{
    Success          = $false
    StartedAt        = (Get-Date).ToString('o')
    Elevated         = $true
    Is64BitProcess   = [Environment]::Is64BitProcess
    PowerShell       = [string]$PSVersionTable.PSVersion
    SourcePath       = $SourcePath
    ResultPath       = $ResultPath
    LogPath          = $LogPath
    TestRoot         = $null
    BackupFile       = $null
    BackupCount      = $null
    Fixed            = $null
    Skipped          = $null
    WorkerError      = $null
    BackupChecks     = [ordered]@{}
    PreRestore       = [ordered]@{}
    Restore          = [ordered]@{}
    Comparisons      = [ordered]@{}
    Recovery         = [ordered]@{ Attempted = $false; Succeeded = $false; Detail = '' }
    Cleanup          = [ordered]@{ Removed = $false }
    Error            = $null
    StackTrace       = $null
}

$suffix = [guid]::NewGuid().ToString('N')
$rootSubPath = "SOFTWARE\WMT_BackupValidation_$suffix"
$alphaSubPath = "$rootSubPath\Alpha"
$betaSubPath = "$rootSubPath\Beta"
$alphaPath = "HKLM:\$alphaSubPath"
$betaPath = "HKLM:\$betaSubPath"
$rootPath = "HKLM:\$rootSubPath"
$evidenceDirectory = Join-Path ([System.IO.Path]::GetTempPath()) "WMT_HklmValidation_$suffix"
$backupDirectory = Join-Path $evidenceDirectory 'Backups'
$preflightAlpha = Join-Path $evidenceDirectory 'preflight_Alpha.reg'
$preflightBeta = Join-Path $evidenceDirectory 'preflight_Beta.reg'

$result.TestRoot = $rootPath
$result.EvidenceDirectory = $evidenceDirectory

function ConvertTo-Base64Text {
    param($Bytes)
    if ($null -eq $Bytes) { return '' }
    return [Convert]::ToBase64String([byte[]]$Bytes)
}

function Get-RegistryKeySnapshot {
    param([Microsoft.Win32.RegistryKey]$Key)

    $valueNames = @($Key.GetValueNames())
    [Array]::Sort($valueNames, [System.StringComparer]::OrdinalIgnoreCase)
    $values = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $valueNames) {
        $kind = $Key.GetValueKind($name)
        $raw = $Key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $data = $null
        switch ($kind) {
            ([Microsoft.Win32.RegistryValueKind]::String) { $data = [string]$raw }
            ([Microsoft.Win32.RegistryValueKind]::ExpandString) { $data = [string]$raw }
            ([Microsoft.Win32.RegistryValueKind]::DWord) {
                $data = '0x{0:x8}' -f [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$raw), 0)
            }
            ([Microsoft.Win32.RegistryValueKind]::QWord) {
                $data = '0x{0:x16}' -f [BitConverter]::ToUInt64([BitConverter]::GetBytes([int64]$raw), 0)
            }
            ([Microsoft.Win32.RegistryValueKind]::Binary) { $data = ConvertTo-Base64Text -Bytes $raw }
            ([Microsoft.Win32.RegistryValueKind]::None) { $data = ConvertTo-Base64Text -Bytes $raw }
            ([Microsoft.Win32.RegistryValueKind]::MultiString) { $data = @([string[]]$raw) }
            default { throw "Unexpected registry value kind '$kind' for value '$name'." }
        }
        [void]$values.Add([ordered]@{
                Name = $name
                Kind = [string]$kind
                Data = $data
            })
    }

    $subKeyNames = @($Key.GetSubKeyNames())
    [Array]::Sort($subKeyNames, [System.StringComparer]::OrdinalIgnoreCase)
    $subKeys = [System.Collections.Generic.List[object]]::new()
    foreach ($subKeyName in $subKeyNames) {
        $child = $Key.OpenSubKey($subKeyName)
        try {
            [void]$subKeys.Add((Get-RegistryKeySnapshot -Key $child))
        }
        finally {
            $child.Dispose()
        }
    }

    return [ordered]@{
        Path    = $Key.Name
        Values  = @($values)
        SubKeys = @($subKeys)
    }
}

function Get-RegistrySnapshot {
    param([string]$SubPath)
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($SubPath, $false)
    if (-not $key) { return $null }
    try { return Get-RegistryKeySnapshot -Key $key }
    finally { $key.Dispose() }
}

function Get-SnapshotText {
    param($Snapshot)
    if ($null -eq $Snapshot) { return '<missing>' }
    return ($Snapshot | ConvertTo-Json -Depth 20 -Compress)
}

function New-ValidationTree {
    param([string]$UnicodeText)
    $alpha = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($alphaSubPath)
    try {
        $alpha.SetValue('', 'default alpha value', [Microsoft.Win32.RegistryValueKind]::String)
        $alpha.SetValue('Text', 'plain text', [Microsoft.Win32.RegistryValueKind]::String)
        $alpha.SetValue('TextUnicode', $UnicodeText, [Microsoft.Win32.RegistryValueKind]::String)
        $alpha.SetValue('TextNewline', "line1`r`nline2`ttab", [Microsoft.Win32.RegistryValueKind]::String)
        $alpha.SetValue('EmptyString', '', [Microsoft.Win32.RegistryValueKind]::String)
        $alpha.SetValue('Quote"Name\Slash', 'escaped name value', [Microsoft.Win32.RegistryValueKind]::String)
        $alpha.SetValue('Expand', '%SystemRoot%\System32\cmd.exe', [Microsoft.Win32.RegistryValueKind]::ExpandString)
        $alpha.SetValue('Dword', [int]-559038737, [Microsoft.Win32.RegistryValueKind]::DWord)
        $alpha.SetValue('Qword', [long]1234605616436508552, [Microsoft.Win32.RegistryValueKind]::QWord)
        $alpha.SetValue('Binary', [byte[]](0..255), [Microsoft.Win32.RegistryValueKind]::Binary)
        $alpha.SetValue('Multi', [string[]]@('first', 'second', 'third'), [Microsoft.Win32.RegistryValueKind]::MultiString)
        $alpha.SetValue('NoneValue', [byte[]](0, 255, 16), [Microsoft.Win32.RegistryValueKind]::None)

        $sub = $alpha.CreateSubKey('Sub')
        try {
            $sub.SetValue('', 'default sub value', [Microsoft.Win32.RegistryValueKind]::String)
            $sub.SetValue('Nested', 'nested value', [Microsoft.Win32.RegistryValueKind]::String)
            $deeper = $sub.CreateSubKey('Deeper')
            try {
                $deeper.SetValue('Depth', [int]7, [Microsoft.Win32.RegistryValueKind]::DWord)
            }
            finally { $deeper.Dispose() }
        }
        finally { $sub.Dispose() }

        $empty = $alpha.CreateSubKey('EmptySub')
        $empty.Dispose()
    }
    finally { $alpha.Dispose() }

    $beta = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($betaSubPath)
    try {
        $beta.SetValue('KeepMe', 'keep me', [Microsoft.Win32.RegistryValueKind]::String)
        $beta.SetValue('DeleteMe', "delete me`r`nsecond line", [Microsoft.Win32.RegistryValueKind]::String)
        $beta.SetValue('AlsoKeep', [int]42, [Microsoft.Win32.RegistryValueKind]::DWord)
    }
    finally { $beta.Dispose() }
}

function Invoke-ProductionWorker {
    param(
        [object[]]$Items,
        [string]$BackupDirectory,
        [string[]]$HelperNames,
        [string]$WorkerText
    )

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in $HelperNames) {
        $command = Get-Command -Name $name -CommandType Function -ErrorAction Stop
        [void]$iss.Commands.Add(
            [System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, $command.Definition)
        )
    }

    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $runspace.ApartmentState = 'STA'
    $runspace.ThreadOptions = 'ReuseThread'
    $runspace.Open()

    $sync = [hashtable]::Synchronized(@{
            Logs        = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
            Status      = 'Starting registry cleanup...'
            Progress    = 0
            IsCompleted = $false
            Error       = $null
            Result      = $null
        })

    $ps = $null
    try {
        $runspace.SessionStateProxy.SetVariable('CleanupSync', $sync)
        $runspace.SessionStateProxy.SetVariable('CleanupItems', @($Items))
        $runspace.SessionStateProxy.SetVariable('CleanupBackupDirectory', $BackupDirectory)
        $runspace.SessionStateProxy.SetVariable('CleanupRestorePoint', $false)

        $ps = [PowerShell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript($WorkerText)
        [void]$ps.Invoke()
    }
    finally {
        if ($ps) { $ps.Dispose() }
        try { $runspace.Close() } catch {}
        try { $runspace.Dispose() } catch {}
    }

    return [pscustomobject]@{
        Sync    = $sync
        Result  = $sync.Result
        LogText = (@($sync.Logs) -join [Environment]::NewLine)
    }
}

function Test-ValuePresent {
    param([string]$Path, [string]$Name)
    $item = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
    return ($null -ne $item)
}

$validationPassed = $false
$backupFile = $null
$beforeAlpha = $null
$beforeBeta = $null

try {
    Write-Log "Test root: $rootPath"
    Write-Log "Evidence directory: $evidenceDirectory"

    # Load the production worker and its exact helper list into this scope so
    # both the worker runspace and the harness can use the same definitions.
    Write-Log 'Loading production worker and helper list...'
    $sourceText = [System.IO.File]::ReadAllText($SourcePath)
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($sourceText, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw ("WMT-GUI.ps1 could not be parsed: " + (($parseErrors | ForEach-Object { $_.Message }) -join '; '))
    }

    $helperMatch = [regex]::Match(
        $sourceText,
        '\$functionNames\s*=\s*@\((?<Body>.*?)\)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    if (-not $helperMatch.Success) { throw 'The production cleanup helper list could not be located.' }
    $helperNames = @(
        [regex]::Matches($helperMatch.Groups['Body'].Value, '"([^"]+)"') |
        ForEach-Object { $_.Groups[1].Value }
    )
    if ($helperNames.Count -eq 0) { throw 'The production cleanup helper list was empty.' }

    foreach ($name in $helperNames) {
        $fnAst = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true) | Select-Object -First 1
        if (-not $fnAst) { throw "Missing production helper: $name" }
        Invoke-Expression $fnAst.Extent.Text
    }

    $workerNode = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and
            $node.Extent.Text -match 'Registry cleanup started in background\. Selected items:'
        }, $true)
    if (-not $workerNode) { throw 'The production cleanup worker scriptblock could not be located.' }
    $workerText = $workerNode.Extent.Text.Trim()
    if (-not $workerText.StartsWith('{') -or -not $workerText.EndsWith('}')) {
        throw 'The production cleanup worker scriptblock was not a braced block.'
    }
    $workerText = $workerText.Substring(1, $workerText.Length - 2)
    $result.HelperCount = $helperNames.Count
    $result.WorkerTextBytes = $workerText.Length

    $expectedUnicodeText = 'cafe' + [char]0x00E9 + ' ' + [char]0x2615 + ' ' + [char]0x65E5 + [char]0x672C + [char]0x8A9E + ' ' + [char]0xD83D + [char]0xDE00

    if (Test-Path -LiteralPath $rootPath) {
        throw "The generated test root already exists: $rootPath"
    }
    New-Item -Path $evidenceDirectory -ItemType Directory -Force | Out-Null
    New-Item -Path $backupDirectory -ItemType Directory -Force | Out-Null

    New-ValidationTree -UnicodeText $expectedUnicodeText
    Write-Log 'Sacrificial HKLM tree created.'

    $beforeAlpha = Get-RegistrySnapshot -SubPath $alphaSubPath
    $beforeBeta = Get-RegistrySnapshot -SubPath $betaSubPath
    if ($null -eq $beforeAlpha -or $null -eq $beforeBeta) { throw 'The sacrificial tree could not be snapshotted.' }
    $result.SnapshotBytes = [ordered]@{
        Alpha = (Get-SnapshotText $beforeAlpha).Length
        Beta  = (Get-SnapshotText $beforeBeta).Length
    }

    # Independent safety net, exported before any deletion.
    $preflightAlphaExit = Invoke-RegExport -Path ('HKEY_LOCAL_MACHINE\' + $alphaSubPath) -File $preflightAlpha
    $preflightBetaExit = Invoke-RegExport -Path ('HKEY_LOCAL_MACHINE\' + $betaSubPath) -File $preflightBeta
    $result.PreflightExports = [ordered]@{
        AlphaExit = $preflightAlphaExit
        BetaExit  = $preflightBetaExit
        AlphaFile = $preflightAlpha
        BetaFile  = $preflightBeta
    }
    if ($preflightAlphaExit -ne 0 -or $preflightBetaExit -ne 0) {
        throw 'The independent preflight export failed; refusing to delete anything.'
    }

    $items = @(
        [pscustomobject]@{
            Problem    = 'Sacrificial HKLM full-key validation'
            Action     = 'Delete key'
            Type       = 'Key'
            DisplayKey = $alphaPath
            RegPath    = $alphaPath
            ValueName  = ''
            Data       = ''
            WhyFlagged = 'Manual elevated backup/restore validation'
        },
        [pscustomobject]@{
            Problem    = 'Sacrificial HKLM value validation'
            Action     = 'Delete value'
            Type       = 'Value'
            DisplayKey = "$betaPath\DeleteMe"
            RegPath    = $betaPath
            ValueName  = 'DeleteMe'
            Data       = ''
            WhyFlagged = 'Manual elevated backup/restore validation'
        }
    )

    Write-Log 'Running the production cleanup worker elevated...'
    $workerOutcome = Invoke-ProductionWorker -Items $items -BackupDirectory $backupDirectory -HelperNames $helperNames -WorkerText $workerText
    $result.Fixed = [int]$workerOutcome.Result.Fixed
    $result.Skipped = [int]$workerOutcome.Result.Skipped
    $result.BackupCount = [int]$workerOutcome.Result.BackupCount
    $result.BackupFile = [string]$workerOutcome.Result.BackupFile
    $result.WorkerError = [string]$workerOutcome.Sync.Error
    $result.WorkerLog = $workerOutcome.LogText
    $backupFile = [string]$workerOutcome.Result.BackupFile

    if ($result.WorkerError) { throw "The production cleanup worker failed: $($result.WorkerError)" }
    if ($result.Fixed -ne 2 -or $result.Skipped -ne 0 -or $result.BackupCount -ne 2) {
        throw "Unexpected worker outcome: fixed=$($result.Fixed) skipped=$($result.Skipped) backups=$($result.BackupCount)."
    }
    if ([string]::IsNullOrWhiteSpace($backupFile) -or -not (Test-Path -LiteralPath $backupFile -PathType Leaf)) {
        throw 'The production worker did not produce a backup file.'
    }

    Write-Log "Production backup: $backupFile ($((Get-Item -LiteralPath $backupFile).Length) bytes)"

    $backupText = Get-Content -LiteralPath $backupFile -Raw -Encoding Unicode
    $alphaSection = '[' + (Convert-WmtRegistryPathToRegExePath -Path $alphaPath) + ']'
    $betaSection = '[' + (Convert-WmtRegistryPathToRegExePath -Path $betaPath) + ']'
    $textUnicodeLine = [regex]::Match($backupText, '(?m)^"TextUnicode"="([^"]*)"').Groups[1].Value
    $result.BackupChecks = [ordered]@{
        HeaderCount            = ([regex]::Matches($backupText, [regex]::Escape('Windows Registry Editor Version 5.00'))).Count
        SectionCount           = ([regex]::Matches($backupText, '(?m)^\[HKEY_')).Count
        AlphaSection           = $backupText.IndexOf($alphaSection, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        AlphaSubSection        = $backupText.IndexOf($alphaSection.TrimEnd(']') + '\Sub]', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        AlphaDeeperSection     = $backupText.IndexOf($alphaSection.TrimEnd(']') + '\Sub\Deeper]', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        AlphaEmptySection      = $backupText.IndexOf($alphaSection.TrimEnd(']') + '\EmptySub]', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        BetaSection            = $backupText.IndexOf($betaSection, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        BetaDeleteValue        = $backupText.IndexOf('"DeleteMe"=', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        BetaKeepValueExcluded  = $backupText.IndexOf('"KeepMe"=', [System.StringComparison]::OrdinalIgnoreCase) -lt 0
        NewlineValueHexEncoded = $backupText.IndexOf('"TextNewline"=hex(1):', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        DeleteValueHexEncoded  = $backupText.IndexOf('"DeleteMe"=hex(1):', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        TextUnicodeExact       = ($textUnicodeLine -ceq $expectedUnicodeText)
        DwordValuePresent      = $backupText.IndexOf('"Dword"=dword:', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        QwordValuePresent      = $backupText.IndexOf('"Qword"=hex(b):', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        MultiValuePresent      = $backupText.IndexOf('"Multi"=hex(7):', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        NoneValuePresent       = $backupText.IndexOf('"NoneValue"=hex(0):', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        DefaultAlphaValue      = $backupText.IndexOf('@="default alpha value"', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        EscapedValueName       = $backupText.IndexOf('"Quote\"Name\\Slash"=', [System.StringComparison]::OrdinalIgnoreCase) -ge 0
    }
    $failedBackupChecks = [System.Collections.Generic.List[string]]::new()
    foreach ($checkName in @($result.BackupChecks.Keys)) {
        if ($checkName -in @('HeaderCount', 'SectionCount')) { continue }
        if (-not $result.BackupChecks[$checkName]) { [void]$failedBackupChecks.Add([string]$checkName) }
    }
    if ($result.BackupChecks.HeaderCount -ne 1) { [void]$failedBackupChecks.Add('HeaderCount') }
    if ($result.BackupChecks.SectionCount -ne 5) { [void]$failedBackupChecks.Add('SectionCount') }
    if ($failedBackupChecks.Count -gt 0) {
        throw "Backup content checks failed: $($failedBackupChecks -join ', ')."
    }

    $result.PreRestore = [ordered]@{
        AlphaGone       = -not (Test-Path -LiteralPath $alphaPath)
        BetaKeyPresent  = Test-Path -LiteralPath $betaPath
        DeleteMeGone    = -not (Test-ValuePresent -Path $betaPath -Name 'DeleteMe')
        KeepMeIntact    = ((Get-ItemProperty -LiteralPath $betaPath -Name 'KeepMe' -ErrorAction SilentlyContinue).KeepMe -eq 'keep me')
        AlsoKeepIntact  = ((Get-ItemProperty -LiteralPath $betaPath -Name 'AlsoKeep' -ErrorAction SilentlyContinue).AlsoKeep -eq 42)
    }
    if (-not $result.PreRestore.AlphaGone) { throw 'The production worker did not delete the sacrificial Alpha key.' }
    if (-not $result.PreRestore.BetaKeyPresent) { throw 'The production worker deleted the whole Beta key instead of only the selected value.' }
    if (-not $result.PreRestore.DeleteMeGone) { throw 'The production worker did not delete Beta\DeleteMe.' }
    if (-not $result.PreRestore.KeepMeIntact -or -not $result.PreRestore.AlsoKeepIntact) {
        throw 'The production worker changed unselected Beta values.'
    }

    Write-Log 'Restoring the production backup with reg.exe import...'
    $restoreExit = Invoke-RegImport -Path $backupFile
    $result.Restore = [ordered]@{
        ExitCode = $restoreExit
        AlphaKeyPresent = Test-Path -LiteralPath $alphaPath
        BetaKeyPresent  = Test-Path -LiteralPath $betaPath
        DeleteMePresent = Test-ValuePresent -Path $betaPath -Name 'DeleteMe'
    }
    if ($restoreExit -ne 0) { throw "reg.exe import failed with exit code $restoreExit." }
    if (-not $result.Restore.AlphaKeyPresent -or -not $result.Restore.DeleteMePresent) {
        throw 'reg.exe import did not recreate the deleted registry data.'
    }

    $afterAlpha = Get-RegistrySnapshot -SubPath $alphaSubPath
    $afterBeta = Get-RegistrySnapshot -SubPath $betaSubPath
    $alphaBeforeText = Get-SnapshotText $beforeAlpha
    $alphaAfterText = Get-SnapshotText $afterAlpha
    $betaBeforeText = Get-SnapshotText $beforeBeta
    $betaAfterText = Get-SnapshotText $afterBeta
    $result.Comparisons = [ordered]@{
        AlphaMatch = ($alphaBeforeText -ceq $alphaAfterText)
        BetaMatch  = ($betaBeforeText -ceq $betaAfterText)
        AlphaBeforeBytes = $alphaBeforeText.Length
        AlphaAfterBytes  = $alphaAfterText.Length
        BetaBeforeBytes  = $betaBeforeText.Length
        BetaAfterBytes   = $betaAfterText.Length
    }
    if (-not $result.Comparisons.AlphaMatch) {
        $result.Comparisons.AlphaBefore = $alphaBeforeText
        $result.Comparisons.AlphaAfter = $alphaAfterText
        throw 'The restored Alpha tree does not exactly match the pre-cleanup snapshot.'
    }
    if (-not $result.Comparisons.BetaMatch) {
        $result.Comparisons.BetaBefore = $betaBeforeText
        $result.Comparisons.BetaAfter = $betaAfterText
        throw 'The restored Beta tree does not exactly match the pre-cleanup snapshot.'
    }

    Write-Log 'Exact snapshot comparison passed for both trees.'
    $validationPassed = $true
}
catch {
    $result.Error = $_.Exception.Message
    $result.StackTrace = $_.ScriptStackTrace
    Write-Log "VALIDATION FAILED: $($result.Error)"
}
finally {
    if (-not $validationPassed) {
        # Put the sacrificial data back if the worker or restore path failed.
        try {
            $alphaMissing = -not (Test-Path -LiteralPath $alphaPath)
            $betaMissing = -not (Test-Path -LiteralPath $betaPath)
            $deleteMissing = $false
            if (-not $betaMissing) {
                $deleteMissing = -not (Test-ValuePresent -Path $betaPath -Name 'DeleteMe')
            }
            if ($alphaMissing -or $betaMissing -or $deleteMissing) {
                $result.Recovery.Attempted = $true
                Write-Log 'Attempting recovery of the sacrificial tree...'
                if ($backupFile -and (Test-Path -LiteralPath $backupFile -PathType Leaf)) {
                    $result.Recovery.BackupImportExit = Invoke-RegImport -Path $backupFile
                }
                if (-not (Test-Path -LiteralPath $alphaPath) -and (Test-Path -LiteralPath $preflightAlpha -PathType Leaf)) {
                    $result.Recovery.AlphaPreflightExit = Invoke-RegImport -Path $preflightAlpha
                }
                if ((-not (Test-Path -LiteralPath $betaPath) -or -not (Test-ValuePresent -Path $betaPath -Name 'DeleteMe')) -and (Test-Path -LiteralPath $preflightBeta -PathType Leaf)) {
                    $result.Recovery.BetaPreflightExit = Invoke-RegImport -Path $preflightBeta
                }

                $recoveredAlpha = Get-RegistrySnapshot -SubPath $alphaSubPath
                $recoveredBeta = Get-RegistrySnapshot -SubPath $betaSubPath
                $result.Recovery.AlphaMatch = ($null -ne $beforeAlpha) -and ((Get-SnapshotText $beforeAlpha) -ceq (Get-SnapshotText $recoveredAlpha))
                $result.Recovery.BetaMatch = ($null -ne $beforeBeta) -and ((Get-SnapshotText $beforeBeta) -ceq (Get-SnapshotText $recoveredBeta))
                $result.Recovery.Succeeded = [bool]($result.Recovery.AlphaMatch -and $result.Recovery.BetaMatch)
                $result.Recovery.Detail = if ($result.Recovery.Succeeded) { 'Sacrificial tree restored exactly after the failure.' } else { 'Recovery did not match the original snapshots; test keys were left in place.' }
            }
            else {
                $result.Recovery.Detail = 'Targets were intact; no recovery import was needed.'
                $result.Recovery.Succeeded = $true
            }
        }
        catch {
            $result.Recovery.Detail = "Recovery failed: $($_.Exception.Message)"
        }
    }

    if ($validationPassed -or $result.Recovery.Succeeded) {
        try {
            if (Test-Path -LiteralPath $rootPath) {
                Remove-Item -LiteralPath $rootPath -Recurse -Force
            }
            $result.Cleanup.Removed = -not (Test-Path -LiteralPath $rootPath)
            Write-Log ("Sacrificial test root removed: " + $result.Cleanup.Removed)
        }
        catch {
            $result.Cleanup.Error = $_.Exception.Message
            Write-Log "Could not remove the sacrificial test root: $($_.Exception.Message)"
        }
    }
    else {
        Write-Log "Leaving the sacrificial test root in place at $rootPath because recovery was not verified."
    }

    $result.Success = [bool]($validationPassed -and $result.Cleanup.Removed)
    $result.FinishedAt = (Get-Date).ToString('o')
    try {
        $result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $ResultPath -Encoding UTF8
        Write-Log "Result written to $ResultPath"
    }
    catch {
        Write-Log "Could not write the result file: $($_.Exception.Message)"
    }
    Write-Log ("Validation success: " + $result.Success)
}

if ($result.Success) { exit 0 }
exit 1
